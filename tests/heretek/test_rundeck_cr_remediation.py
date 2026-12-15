#!/usr/bin/env python3
"""CodeRabbit remediation regressions for the Rundeck LXC installer (#847).

- Port parsing: quoted RDECK_HTTP_PORT values ("5555" / '5556') must be
  honoured by BOTH parsers (ct update path and guest installer), and a
  missing /etc/default/rundeckd must fall back to 4440 instead of
  tripping the ERR trap inside the command substitution.
- Guest bootstrap: installer keeps the COMMUNITY_SCRIPTS_URL default
  before loading FUNCTIONS_FILE_PATH.
- Security: the packaged public admin/admin (and user/user) accounts
  are replaced/removed in /etc/rundeck/realm.properties BEFORE rundeckd
  first starts; the generated secret is shown once and saved to
  ~/rundeck.creds; the catalogue no longer publishes admin/admin.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "rundeck.sh"
INSTALL_PATH = REPO_ROOT / "install" / "rundeck-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "rundeck.json"

HERETEK_URL = (
    'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
    "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
    '"'
)

# Mirrors the awk body asserted verbatim in both shipped parsers (see
# test_both_parsers_strip_quotes_and_guard_missing_file), against a
# path argument instead of /etc/default/rundeckd.
PARSER = r"""
_port="$(awk '
    /^[[:space:]]*RDECK_HTTP_PORT[[:space:]]*=/ {
      line=$0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      sub(/^[^0-9]*/, "", line)
      sub(/[^0-9].*/, "", line)
      print line
      exit
    }' "$1" 2>/dev/null || true)"
if [[ "$_port" =~ ^[0-9]+$ ]] && ((_port >= 1 && _port <= 65535)); then
  printf '%s' "$_port"
else
  printf '4440'
fi
"""


class RundeckPortParserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_both_parsers_strip_quotes_and_guard_missing_file(self):
        for text, name in ((self.ct, "ct"), (self.install, "install")):
            self.assertIn('sub(/^[^0-9]*/, "", line)', text, name)
            self.assertIn("/etc/default/rundeckd 2>/dev/null || true)", text, name)

    def test_parser_behaviour(self):
        cases = [
            ('RDECK_HTTP_PORT="5555"\n', "5555"),
            ("RDECK_HTTP_PORT='5556'\n", "5556"),
            ("RDECK_HTTP_PORT=5557\n", "5557"),
            ("RDECK_HTTP_PORT = 5558\n", "5558"),
            ("# nothing here\n", "4440"),
        ]
        with tempfile.NamedTemporaryFile(
            "w", suffix=".sh", delete=False, encoding="utf-8"
        ) as fh:
            fh.write("#!/usr/bin/env bash\n" + PARSER)
            script_path = fh.name
        try:
            for content, expected in cases:
                with tempfile.NamedTemporaryFile(
                    "w", delete=False, encoding="utf-8"
                ) as fh:
                    fh.write(content)
                    cfg = fh.name
                out = subprocess.run(
                    ["bash", script_path, cfg],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(out.returncode, 0, out.stderr or content)
                self.assertEqual(out.stdout, expected, content)
            out = subprocess.run(
                ["bash", script_path, "/nonexistent/rundeckd"],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(out.stdout, "4440")
        finally:
            Path(script_path).unlink(missing_ok=True)


class RundeckInstallerSecurityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_guest_bootstrap_default_before_contract_load(self):
        self.assertLess(
            self.install.index(HERETEK_URL),
            self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_default_accounts_rotated_before_first_start(self):
        rotate = self.install.index(
            'sed -i -E "s/^admin:admin,/admin:${rundeck_admin_pass},/"'
        )
        remove_user = self.install.index('sed -i -E "/^user:user(,|$)/d"')
        start = self.install.index("systemctl enable --now rundeckd")
        self.assertLess(rotate, start)
        self.assertLess(remove_user, start)
        # Fail closed: no public default may survive, and the generated
        # password must actually be present in realm.properties.
        self.assertIn("grep -Eq '^(admin:admin|user:user)(,|$)'", self.install)
        self.assertIn('grep -q "^admin:${rundeck_admin_pass},"', self.install)
        self.assertIn(
            "refusing to start with the public default passwords", self.install
        )

    def test_generated_secret_shown_once_and_saved(self):
        self.assertIn("openssl rand -base64 24", self.install)
        self.assertIn(
            'echo "Rundeck admin password (also saved to ~/rundeck.creds',
            self.install,
        )
        self.assertIn(">~/rundeck.creds", self.install)
        self.assertIn("unset rundeck_admin_pass", self.install)
        deps = self.install.split("$STD apt-get install -y", 1)[1].split("msg_ok", 1)[0]
        self.assertIn("openssl", deps)

    def test_catalogue_no_longer_publishes_default_password(self):
        creds = self.data["default_credentials"]
        self.assertEqual(creds["username"], "admin")
        self.assertNotEqual(creds["password"], "admin")
        self.assertIn("rundeck.creds", creds["password"])
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("rundeck.creds", notes)
        self.assertIn("pct exec", notes)
        self.assertIn("replaces the packaged public default passwords", notes)

    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()

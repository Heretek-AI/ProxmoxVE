#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #839 (SOGo).

Threads covered:
- Remove unsupported ``sogo-tool init-user`` guidance; document the SQL
  INSERT with all required columns and a sha512-crypt password hash.
- Guest installer keeps the ``COMMUNITY_SCRIPTS_URL`` default before
  loading the functions file.
- Package upgrades via the updater must preserve operator-edited
  ``sogo.conf`` values (mail servers); only managed values (DB password
  in postgresql:// URLs, SOGoPasswordChangeEnabled) are refreshed.
- ``SOGoPasswordChangeEnabled = YES`` in the installer template so the
  preferences UI exposes password change (catalog tells users to change
  the admin password after first login).
- Apache ``x-webobjects-server-url``/port must support an external
  HTTPS origin (configurable scheme/port, direct-HTTP defaults kept).
- Apache must be restarted after site/module changes (``enable --now``
  does not reload a running unit).
- The packaged unit is ``sogo.service``, not ``sogod.service``.
"""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "sogo-install.sh"
CT = REPO_ROOT / "ct" / "sogo.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "sogo.json"


def updater_segment(install: str) -> str:
    start = install.index(">/usr/local/bin/sogo-update")
    start = install.index("\n", start) + 1
    end = install.index("\nEOF\n", start)
    return install[start:end]


def extract_function(segment: str, name: str) -> str:
    start = segment.index(f"{name}() {{")
    end = segment.index("\n}\n", start) + len("\n}\n")
    return segment[start:end]


class SogoCr839Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.updater = updater_segment(cls.install)
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        cls.notes = "\n".join(n["text"] for n in cls.catalog["notes"])

    def test_community_scripts_url_default_before_functions_load(self) -> None:
        default_at = self.install.index(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
        )
        source_at = self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, source_at)

    def test_no_init_user_and_complete_sql_example(self) -> None:
        self.assertNotIn("init-user", self.notes)
        self.assertIn(
            "INSERT INTO sogo_view (c_uid, c_name, c_password, c_cn, mail)", self.notes
        )
        self.assertIn("openssl passwd -6", self.notes)

    def test_updater_does_not_rewrite_whole_config(self) -> None:
        self.assertNotIn("write_sogo_conf", self.updater)
        self.assertNotIn('SOGoIMAPServer = "imaps://localhost', self.updater)
        self.assertIn("refresh_sogo_conf_managed_values", self.updater)
        # Package-change path refreshes managed values only.
        changed = self.updater.index("package changed")
        refresh_call = self.updater.index("refresh_sogo_conf_managed_values", changed)
        self.assertLess(changed, refresh_call)

    def test_refresh_preserves_operator_config_behaviorally(self) -> None:
        func = extract_function(self.updater, "refresh_sogo_conf_managed_values")
        with tempfile.TemporaryDirectory() as td:
            conf = Path(td) / "sogo.conf"
            conf.write_text(
                "{\n"
                '    OCSAdminURL = "postgresql://sogo:oldpass@127.0.0.1:5432/sogo/sogo_admin";\n'
                '    SOGoIMAPServer = "imaps://mail.example.com:993/?tls=YES";\n'
                "    SOGoSMTPServer = mail.example.com;\n"
                "    SOGoSuperUsernames = (sogo-admin);\n"
                "}\n",
                encoding="utf-8",
            )
            script = (
                func
                + f'SOGO_CONF="{conf}"\nSOGO_DB_USER="sogo"\ndb_pass_url="newpass"\n'
                + "refresh_sogo_conf_managed_values\n"
            )
            result = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            out = conf.read_text(encoding="utf-8")
            # Operator mail configuration preserved verbatim.
            self.assertIn(
                'SOGoIMAPServer = "imaps://mail.example.com:993/?tls=YES";', out
            )
            self.assertIn("SOGoSMTPServer = mail.example.com;", out)
            # Managed values refreshed.
            self.assertIn(
                "postgresql://sogo:newpass@127.0.0.1:5432/sogo/sogo_admin", out
            )
            self.assertNotIn("oldpass", out)
            self.assertIn("SOGoPasswordChangeEnabled = YES;", out)

    def test_password_change_enabled_in_installer_template(self) -> None:
        main = (
            self.install[: self.install.index(">/usr/local/bin/sogo-update")]
            + self.install[
                self.install.index(
                    "\nEOF\n", self.install.index(">/usr/local/bin/sogo-update")
                ) :
            ]
        )
        self.assertIn("SOGoPasswordChangeEnabled = YES;", main)

    def test_external_scheme_and_port_configurable(self) -> None:
        self.assertIn(
            'SOGO_EXTERNAL_SCHEME="${var_sogo_external_scheme:-http}"', self.install
        )
        self.assertIn(
            'SOGO_EXTERNAL_PORT="${var_sogo_external_port:-80}"', self.install
        )
        self.assertIn(
            'RequestHeader set "x-webobjects-server-port" "${SOGO_EXTERNAL_PORT}"',
            self.install,
        )
        self.assertIn(
            'RequestHeader set "x-webobjects-server-url" "${SOGO_EXTERNAL_SCHEME}://%{HTTP_HOST}e"',
            self.install,
        )
        # Apache's own ${APACHE_LOG_DIR} must remain a literal for Apache.
        self.assertIn(r"\${APACHE_LOG_DIR}", self.install)

    def test_apache_restarted_after_configtest(self) -> None:
        cfg = self.install.index("apache2ctl configtest")
        restart = self.install.index("systemctl restart apache2", cfg)
        ok = self.install.index("Configured Apache Proxy for SOGo", cfg)
        self.assertLess(cfg, restart)
        self.assertLess(restart, ok)

    def test_packaged_sogo_service_unit_used(self) -> None:
        for text in (self.install, self.ct, self.notes):
            self.assertIsNone(re.search(r"systemctl[^\n]*\bsogod\b", text), text[:200])
        self.assertIn("enable -q --now memcached apache2 sogo", self.install)
        self.assertIn("systemctl is-active --quiet sogo", self.install)
        self.assertIn("systemctl restart sogo.service", self.notes)

    def test_scripts_syntax_and_json(self) -> None:
        for script in (INSTALL, CT):
            result = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")
        result = subprocess.run(
            ["bash", "-n"],
            input=self.updater,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, f"updater heredoc: {result.stderr}")


if __name__ == "__main__":
    unittest.main()

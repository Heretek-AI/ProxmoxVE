"""Regression tests for Mira CodeRabbit remediation (PR #784).

Covers ct/mira.sh: failure exit status, bounded release lookups,
update lock, active-state tracking, staging src+venv, and the pending
marker; and install/mira-install.sh: COMMUNITY_SCRIPTS_URL default,
temp-file env publishing with restrictive permissions, and
EnvironmentFile serialization of credentials.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "mira.sh"
INSTALL_SCRIPT = ROOT / "install" / "mira-install.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "mira.json"


class MiraCr784CtTests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")

    def test_missing_install_exits_nonzero(self):
        guard = self.ct.index("if [[ ! -x /opt/mira/venv/bin/mira ]]")
        self.assertIn("exit 1", self.ct[guard : guard + 200])

    def test_release_lookups_bounded(self):
        for endpoint in (
            "https://api.github.com/repos/miracodeai/mira/releases/latest",
            "https://github.com/miracodeai/mira/releases/latest",
        ):
            idx = self.ct.index(endpoint)
            window = self.ct[max(0, idx - 300) : idx]
            self.assertIn("--connect-timeout", window, endpoint)
            self.assertIn("--max-time", window, endpoint)

    def test_update_lock_serializes(self):
        self.assertIn('exec 9>"${LOCK_FILE}"', self.ct)
        self.assertIn("flock -n 9", self.ct)
        # Lock is taken before the version read.
        self.assertLess(self.ct.index("flock -n 9"), self.ct.index("CURRENT="))

    def test_active_state_tracked(self):
        self.assertIn("WAS_ACTIVE", self.ct)
        self.assertIn("SHOULD_RUN", self.ct)
        self.assertIn("systemctl is-active --quiet mira", self.ct)

    def test_staging_src_and_venv(self):
        self.assertIn("/opt/mira/src.new", self.ct)
        self.assertIn("/opt/mira/venv.new", self.ct)
        self.assertIn("venv.prev", self.ct)

    def test_moved_venv_scripts_regenerated(self):
        # A venv is not relocatable: console scripts embed the
        # creation path (venv.new) in their shebangs, so after
        # `mv venv.new venv` the entry point must be regenerated
        # at the final path and proven to run before completion.
        swap = self.ct.index("mv /opt/mira/venv.new /opt/mira/venv")
        regen = self.ct.index("--force-reinstall --no-deps")
        self.assertLess(swap, regen)
        self.assertIn("/opt/mira/venv/bin/python -m pip install", self.ct)
        self.assertIn("/opt/mira/venv/bin/mira --version", self.ct)

    def test_pending_marker_defers_completion(self):
        self.assertIn(".update-pending", self.ct)
        self.assertLess(
            self.ct.index('echo "${LATEST#v}" >/opt/mira/VERSION'),
            self.ct.index("rm -f /opt/mira/.update-pending"),
        )
        # The same-tag fast path requires the pending marker to be gone.
        self.assertIn("! -f /opt/mira/.update-pending", self.ct)


class MiraCr784InstallTests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_community_scripts_url_default(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)

    def test_env_published_from_restrictive_temp(self):
        self.assertIn('ENV_TMP="$(mktemp "${ENV_DIR}/.mira.env.XXXXXX")"', self.install)
        self.assertIn('mv "$ENV_TMP" "$ENV_FILE"', self.install)
        self.assertNotIn("cat <<'EOF' >\"$ENV_FILE\"", self.install)

    def test_credentials_serialized_for_environmentfile(self):
        self.assertIn("envfile_write()", self.install)
        for key in (
            "OPENROUTER_API_KEY",
            "MIRA_WEBHOOK_SECRET",
            "ADMIN_PASSWORD",
            "MIRA_GITHUB_PRIVATE_KEY",
        ):
            self.assertIn(f'"{key}"', self.install)
        # Numeric app ID keeps plain numeric validation/writing.
        self.assertIn("printf 'MIRA_GITHUB_APP_ID=%s\\n'", self.install)

    def test_envfile_writer_preserves_tricky_values(self):
        # Functional: extract envfile_write() and run it under bash.
        # Backslashes (incl. trailing), single/double quotes, $ and
        # backticks must be escaped so systemd's EnvironmentFile
        # reader returns the original value and a trailing backslash
        # cannot swallow the next assignment.
        import re
        import subprocess
        import tempfile

        match = re.search(r"envfile_write\(\) \{.*?\n\}", self.install, re.S)
        self.assertIsNotNone(match)
        with tempfile.TemporaryDirectory() as tmp:
            env_tmp = Path(tmp) / "mira.env"
            value_file = Path(tmp) / "value"
            # a\b'c$d`e"f\  (trailing backslash; no newline)
            value_file.write_text("a\\b'c$d`e\"f\\", encoding="utf-8")
            script = (
                'msg_error() { echo "ERR: $*" >&2; exit 1; }\n'
                f'ENV_TMP="{env_tmp}"\n'
                + match.group(0)
                + f'\nvalue="$(cat "{value_file}")"\n'
                + 'envfile_write "ADMIN_PASSWORD" "$value"\n'
                + 'envfile_write "NEXT" "2"\n'
            )
            proc = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = env_tmp.read_text(encoding="utf-8").splitlines()
            self.assertEqual(lines[0], 'ADMIN_PASSWORD="a\\\\b\'c\\$d\\`e\\"f\\\\"')
            self.assertEqual(lines[1], 'NEXT="2"')

    def test_key_file_restrictive_before_write(self):
        self.assertIn(
            'KEY_TMP="$(mktemp "${ENV_DIR}/.github-private-key.XXXXXX")"', self.install
        )
        self.assertIn('chmod 0600 "$KEY_TMP"', self.install)


class MiraCr784CatalogTests(unittest.TestCase):
    def test_openai_only_claim_removed(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        text = "\n".join(note["text"] for note in catalog["notes"])
        self.assertNotIn("(or OPENAI_API_KEY)", text)
        self.assertIn("OPENROUTER_API_KEY plus one platform", text)
        self.assertIn("llm.api_key_env", text)


if __name__ == "__main__":
    unittest.main()

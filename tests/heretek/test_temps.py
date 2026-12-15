#!/usr/bin/env python3
"""Regression tests for the Temps LXC installer.

Covers the CodeRabbit threads on PR #733:

- ct update must exit 1 (not bare ``exit``) when the installation
  executables are missing, so automation sees the rejected update.
- Installer bootstrap header carries the Heretek ``COMMUNITY_SCRIPTS_URL``
  default while retaining the guest ``FUNCTIONS_FILE_PATH`` contract
  (ct-style ``core/build.func`` loads must not be copied into the guest:
  they dispatch host-side container creation).
- ``TEMPS_IP`` must fall back to the framework-detected ``LOCAL_IP`` (not
  loopback) and abort when no address is available.
- Rewriting ``/etc/temps/temps.env`` must preserve unrelated operator
  settings (e.g. ``TEMPS_TELEMETRY=0``) and update only
  ``TEMPS_DATABASE_URL``.
- Setup completion must not be inferred from any user row: pinned
  upstream creates the password-less system user ``id=0`` before the
  administrator. Completion is recorded only after ``temps setup``
  succeeds, with a legacy fallback that verifies an active human
  administrator (admin role, not deleted, password hash present).
- Generated credentials must be persisted (mode 0600) before the first
  setup attempt and reused on retries, never overwritten on a healthy
  reinstall.
- Readiness polls ``/readyz`` (the deployment healthcheck signal), not
  ``/health``.
- Catalog notes must not claim native HTTPS from a domain alone (a TLS
  listener address is required) nor checksum verification on every
  ``/usr/bin/update`` (only downloaded replacements are verified).
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "temps.json"
INSTALL_PATH = REPO_ROOT / "install" / "temps-install.sh"
CT_PATH = REPO_ROOT / "ct" / "temps.sh"


def run_bash(body: str, env_extra: dict | None = None, stdin_text: str = ""):
    with tempfile.TemporaryDirectory() as tmp:
        script = Path(tmp) / "block.sh"
        script.write_text(
            "#!/usr/bin/env bash\nset -uo pipefail\n" + body, encoding="utf-8"
        )
        env = dict(os.environ)
        env.pop("IP", None)
        env.pop("LOCAL_IP", None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(script)],
            input=stdin_text,
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )


def extract_between(text: str, start: str, end: str) -> str:
    s = text.index(start)
    e = text.index(end, s)
    return text[s:e]


class TempsStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))

    def test_ct_missing_installation_exits_failure(self):
        block = extract_between(
            self.ct, "if [[ ! -x /opt/temps/bin/temps", 'msg_info "Updating'
        )
        self.assertIn("exit 1", block)
        self.assertNotRegex(block, r"(?m)^\s*exit\s*$")

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)
        # The guest-only FUNCTIONS_FILE_PATH load is the documented
        # installer exception to the host-side ct bootstrap rule, not an
        # oversight: build functions must not be sourced in the guest.
        self.assertIn("Installer exception to the ct bootstrap rule", header)
        self.assertIn("must not be sourced", header)

    def test_readyz_used_for_readiness(self):
        self.assertIn(
            'TEMPS_HEALTH_URL="${TEMPS_SCHEME}://127.0.0.1:${TEMPS_CONSOLE_PORT}/readyz"',
            self.install,
        )
        self.assertNotIn('/health"', self.install)

    def test_completion_marker_and_active_admin_query(self):
        self.assertIn(".temps-setup-complete", self.install)
        # Completion marker written only after the setup run succeeds.
        setup_at = self.install.index("runuser -u temps -- env HOME=/var/lib/temps")
        marker_write_at = self.install.index(
            "printf 'setup complete\\n' >\"$TEMPS_SETUP_MARKER\""
        )
        self.assertLess(setup_at, marker_write_at)
        # Legacy fallback verifies an active human administrator, not any row.
        self.assertIn("user_roles", self.install)
        self.assertIn("r.name = 'admin'", self.install)
        self.assertIn("u.deleted_at IS NULL", self.install)
        self.assertIn("u.password_hash IS NOT NULL", self.install)
        self.assertNotIn("SELECT count(*) FROM users'", self.install)

    def test_creds_persisted_before_setup(self):
        creds_write_at = self.install.index('if [[ ! -f "$TEMPS_CREDS_FILE" ]]')
        setup_at = self.install.index("runuser -u temps -- env HOME=/var/lib/temps")
        self.assertLess(creds_write_at, setup_at)
        # An existing file without a usable password must be repaired.
        self.assertIn("grep -q '^admin_password=.'", self.install)
        block = extract_between(
            self.install,
            'if [[ ! -f "$TEMPS_CREDS_FILE" ]]',
            "fi\n\nTEMPS_DATA_DIR",
        )
        self.assertIn("chmod 600", block)

    def test_notes_require_tls_listener(self):
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertIn("TEMPS_TLS_ADDRESS", notes)
        self.assertIn("--tls-address", notes)
        self.assertNotIn("attach your own domain in the console afterwards", notes)
        self.assertNotIn("add your domain in the console so Temps provisions", notes)

    def test_notes_limit_checksum_claim(self):
        notes = " ".join(n.get("text", "") for n in self.data.get("notes", []))
        self.assertNotIn("on every /usr/bin/update", notes)
        self.assertIn("each downloaded replacement", notes)


class TempsIpBlockTests(unittest.TestCase):
    """Run the TEMPS_IP selection block against fake framework env."""

    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.block = extract_between(
            cls.install,
            'TEMPS_IP="${IP:-${LOCAL_IP:-}}"',
            'msg_info "Creating User"',
        )

    def test_uses_local_ip_when_ip_unset(self):
        result = run_bash(
            'msg_error() { echo "ERROR $*" >&2; }\n'
            + self.block
            + "\nprintf 'IP=%s\\n' \"$TEMPS_IP\"\n",
            env_extra={"LOCAL_IP": "192.0.2.10"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("IP=192.0.2.10", result.stdout)

    def test_ip_wins_over_local_ip(self):
        result = run_bash(
            'msg_error() { echo "ERROR $*" >&2; }\n'
            + self.block
            + "\nprintf 'IP=%s\\n' \"$TEMPS_IP\"\n",
            env_extra={"IP": "192.0.2.20", "LOCAL_IP": "192.0.2.10"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("IP=192.0.2.20", result.stdout)

    def test_aborts_without_any_address(self):
        result = run_bash(
            'msg_error() { echo "ERROR $*" >&2; }\n'
            + self.block
            + "\nprintf 'IP=%s\\n' \"$TEMPS_IP\"\n",
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Could not determine the container IP address.", result.stderr)
        self.assertNotIn("IP=127.0.0.1", result.stdout)


class TempsCredsPersistBlockTests(unittest.TestCase):
    """Run the creds-persist block: write missing, keep healthy, repair empty."""

    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.block = extract_between(
            cls.install,
            'if [[ ! -f "$TEMPS_CREDS_FILE" ]]',
            "fi\n\nTEMPS_DATA_DIR",
        )

    def _run(self, existing: str | None):
        with tempfile.TemporaryDirectory() as tmp:
            creds = Path(tmp) / "temps.creds"
            if existing is not None:
                creds.write_text(existing, encoding="utf-8")
            body = (
                f'TEMPS_CREDS_FILE="{creds}"\n'
                'TEMPS_ADMIN_EMAIL="admin@192.0.2.10"\n'
                'TEMPS_ADMIN_PASSWORD="generated-password"\n'
                + self.block
                + "fi\n"
                + f"cat {creds}\n"
            )
            return run_bash(body)

    def test_missing_file_is_written(self):
        result = self._run(None)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("admin_password=generated-password", result.stdout)

    def test_healthy_file_is_not_overwritten(self):
        result = self._run("admin_email=a@b.c\nadmin_password=original\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("admin_password=original", result.stdout)
        self.assertNotIn("generated-password", result.stdout)

    def test_empty_password_file_is_repaired(self):
        # Pre-fix code only wrote when the file was absent, so a file
        # with an empty password lost every generated password again.
        result = self._run("admin_email=a@b.c\nadmin_password=\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("admin_password=generated-password", result.stdout)


class TempsEnvFileBlockTests(unittest.TestCase):
    """Run the temps.env rewrite block against a temp env-file path."""

    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.block = extract_between(
            cls.install,
            'TEMPS_ENV_FILE="/etc/temps/temps.env"',
            'msg_ok "Wrote Service Environment"',
        )

    def _run(self, existing: str | None):
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "temps.env"
            if existing is not None:
                env_file.write_text(existing, encoding="utf-8")
            body = (
                "msg_ok() { :; }\n"
                f'TEMPS_DB_URL="postgresql://temps:secret@127.0.0.1:5432/temps?sslmode=disable"\n'
                + self.block.replace("/etc/temps/temps.env", str(env_file))
                + f"\ncat {env_file}\n"
            )
            return run_bash(body)

    def test_preserves_telemetry_on_rewrite(self):
        result = self._run(
            '# operator edits\nTEMPS_TELEMETRY=0\nTEMPS_DATABASE_URL="postgresql://old"\n'
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("TEMPS_TELEMETRY=0", result.stdout)
        self.assertIn("temps:secret@", result.stdout)
        self.assertNotIn("postgresql://old", result.stdout)

    def test_fresh_install_writes_database_url(self):
        result = self._run(None)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("temps:secret@", result.stdout)

    def test_appends_when_database_url_missing(self):
        result = self._run("TEMPS_TELEMETRY=0\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("TEMPS_TELEMETRY=0", result.stdout)
        self.assertIn("temps:secret@", result.stdout)


if __name__ == "__main__":
    unittest.main()

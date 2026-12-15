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
- The temps.env rewrite must insert the database URL literally (sed
  replacement metacharacters escaped), separate an appended assignment
  from a final line without a newline, and create a fresh env file with
  mode 0600 before writing the secret.
- Retry credential consistency: once an administrator is committed, the
  saved email/password pair is what setup receives (prompt/var
  overrides are only accepted before any administrator exists), and
  the persisted file always matches the setup arguments.
- Interrupted setup must not be classified complete: a committed
  administrator without persisted setup settings (setup_complete /
  non-default preview_domain in the settings row) re-runs setup.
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
        # Loopback probe stays plain HTTP (no TLS listener is configured
        # on the console port), independent of the external scheme knob.
        self.assertIn(
            'TEMPS_HEALTH_URL="http://127.0.0.1:${TEMPS_CONSOLE_PORT}/readyz"',
            self.install,
        )
        self.assertNotIn('/health"', self.install)

    def test_sonar_s5332_external_scheme_is_validated_knob(self):
        # Sonar shell:S5332 flagged the setup --external-url sink: the
        # scheme is now the validated TEMPS_SCHEME knob (default http
        # for the plain-HTTP LAN console), not a hard-coded literal.
        self.assertIn('TEMPS_SCHEME="${TEMPS_SCHEME:-http}"', self.install)
        self.assertIn(
            'TEMPS_EXTERNAL_URL="${TEMPS_SCHEME}://${TEMPS_IP}"', self.install
        )
        self.assertNotIn('TEMPS_SCHEME="http"', self.install)
        self.assertNotIn("NOSONAR", self.install)
        # Sonar shell:S6506: every remote fetch pins HTTPS redirects.
        self.assertIn("--proto '=https' --proto-redir '=https' --tlsv1.2", self.ct)
        self.assertIn("--proto '=https' --proto-redir '=https' --tlsv1.2", self.install)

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
            "fi\n\n# Completed setup evidence",
        )
        self.assertIn("chmod 600", block)
        # The saved pair is read before any resolution/persist.
        saved_at = self.install.index("TEMPS_SAVED_ADMIN_PASSWORD=")
        self.assertLess(saved_at, creds_write_at)

    def test_retry_uses_saved_pair_once_admin_committed(self):
        # Once an administrator is committed (encryption key present +
        # active admin), prompt/var overrides must not change the
        # setup arguments away from the saved pair, or temps.creds
        # would describe different credentials than setup used.
        resolve = extract_between(
            self.install,
            'TEMPS_ADMIN_EMAIL="${var_temps_admin_email:-admin@${TEMPS_IP}}"',
            "# Completed setup evidence",
        )
        self.assertIn("TEMPS_EXISTING_ADMIN_COUNT", resolve)
        self.assertIn('TEMPS_ADMIN_EMAIL="$TEMPS_SAVED_ADMIN_EMAIL"', resolve)
        self.assertIn('TEMPS_ADMIN_PASSWORD="$TEMPS_SAVED_ADMIN_PASSWORD"', resolve)
        # The prompt lives only in the no-administrator branch.
        self.assertLess(
            resolve.index("TEMPS_EXISTING_ADMIN_COUNT"),
            resolve.index("read -rp"),
        )

    def test_legacy_fallback_requires_persisted_settings(self):
        # A committed administrator alone must not classify an
        # interrupted setup as complete: the legacy shortcut also
        # requires persisted setup settings (setup_complete or a
        # non-default preview_domain, upstream default localho.st).
        self.assertIn("db_setup_settings_complete()", self.install)
        self.assertIn("data->>'setup_complete' = 'true'", self.install)
        self.assertIn("'localho.st'", self.install)
        legacy = extract_between(
            self.install,
            'elif [[ -f "${TEMPS_DATA_DIR}/encryption_key" ]]; then',
            'if [[ -z "$SETUP_DONE" ]]; then',
        )
        self.assertIn("db_setup_settings_complete", legacy)
        # The shortcut is gated on the settings check, not on the
        # administrator count alone.
        self.assertIn('&& "$(db_setup_settings_complete)" == "yes"', legacy)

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

    def test_external_url_defaults_to_plain_http_scheme(self):
        result = run_bash(
            'msg_error() { echo "ERROR $*" >&2; }\n'
            + self.block
            + "\nprintf 'URL=%s\\n' \"$TEMPS_EXTERNAL_URL\"\n",
            env_extra={"IP": "192.0.2.20"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("URL=http://192.0.2.20", result.stdout)

    def test_external_url_honours_https_scheme_knob(self):
        result = run_bash(
            'msg_error() { echo "ERROR $*" >&2; }\n'
            + self.block
            + "\nprintf 'URL=%s\\n' \"$TEMPS_EXTERNAL_URL\"\n",
            env_extra={"IP": "192.0.2.20", "TEMPS_SCHEME": "https"},
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("URL=https://192.0.2.20", result.stdout)

    def test_invalid_scheme_knob_aborts(self):
        result = run_bash(
            'msg_error() { echo "ERROR $*" >&2; }\n'
            + self.block
            + "\nprintf 'URL=%s\\n' \"$TEMPS_EXTERNAL_URL\"\n",
            env_extra={"IP": "192.0.2.20", "TEMPS_SCHEME": "gopher"},
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Invalid TEMPS_SCHEME", result.stderr)


class TempsCredsPersistBlockTests(unittest.TestCase):
    """Run the creds-persist block: write missing, keep healthy, repair empty."""

    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.block = extract_between(
            cls.install,
            'if [[ ! -f "$TEMPS_CREDS_FILE" ]]',
            "fi\n\n# Completed setup evidence",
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

    def _run(self, existing: str | None, db_url: str | None = None):
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "temps.env"
            if existing is not None:
                env_file.write_text(existing, encoding="utf-8")
            url = db_url or (
                "postgresql://temps:secret@127.0.0.1:5432/temps?sslmode=disable"
            )
            body = (
                "msg_ok() { :; }\n"
                # The extracted block queries the DB for credential
                # resolution; stub it (no administrator committed).
                "db_admin_count() { printf '0'; }\n"
                f'TEMPS_DB_URL="{url}"\n'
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

    def test_replacement_inserts_metacharacters_literally(self):
        # A recovered password with sed replacement metacharacters
        # (&, backslash, the | delimiter) must land literally; an
        # unescaped & would expand to the whole matched assignment.
        result = self._run(
            'TEMPS_DATABASE_URL="postgresql://old"\n',
            db_url="postgresql://temps:abc&def\\ghi|jkl@127.0.0.1:5432/temps?sslmode=disable",
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            'TEMPS_DATABASE_URL="postgresql://temps:abc&def\\ghi|jkl@127.0.0.1:5432/temps?sslmode=disable"',
            result.stdout,
        )

    def test_append_separates_from_final_line_without_newline(self):
        # Pre-fix code glued TEMPS_DATABASE_URL onto the unterminated
        # final line, corrupting both assignments.
        result = self._run("TEMPS_TELEMETRY=0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("TEMPS_TELEMETRY=0\nTEMPS_DATABASE_URL=", result.stdout)
        self.assertNotIn("TEMPS_TELEMETRY=0TEMPS_DATABASE_URL", result.stdout)

    def test_fresh_env_file_created_mode_0600_under_umask_022(self):
        # Create-with-0600 must not depend on the process umask: run
        # the fresh-create path under umask 022 and check the mode.
        # The mode is checked immediately BEFORE the heredoc writes the
        # secret (BEFORE=), not only after the block's later `chmod 600`:
        # without `install -m 600` the redirection would create the
        # secret-bearing file 0644 under umask 022 and a final-only
        # check would still pass.
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "temps.env"
            block = self.block.replace("/etc/temps/temps.env", str(env_file))
            heredoc_at = block.index('cat >"$TEMPS_ENV_FILE" <<EOF')
            before_write = f"\nprintf 'BEFORE=%s\\n' \"$(stat -c %a {env_file})\"\n"
            body = (
                "umask 022\n"
                "db_admin_count() { printf '0'; }\n"
                'TEMPS_DB_URL="postgresql://temps:secret@127.0.0.1:5432/temps?sslmode=disable"\n'
                + block[:heredoc_at]
                + before_write
                + block[heredoc_at:]
                + f"\nstat -c %a {env_file}\n"
            )
            result = run_bash(body)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("BEFORE=600", result.stdout)
            self.assertIn("\n600", "\n" + result.stdout)


if __name__ == "__main__":
    unittest.main()

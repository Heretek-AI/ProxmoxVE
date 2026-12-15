#!/usr/bin/env python3
"""Static contract tests for the Fredy LXC installer (issue #593) and
the CodeRabbit remediation round on PR #851.

Pin without a Proxmox host, root, network, or a running Fredy:

- Guest installer keeps the COMMUNITY_SCRIPTS_URL default before the
  FUNCTIONS_FILE_PATH load.
- The update path installs a scoped EXIT wrapper (chaining core's
  on_exit) before stopping the service, so signal and unexpected
  exits restart Fredy; the guard is disarmed by abort_update and after
  successful activation, and unguarded cleanup removals abort_update.
- The known admin/admin bootstrap password is replaced headlessly
  (upstream storage init, no HTTP listener) before enable --now, only
  when it still verifies as the default; failures refuse to enable.
  The generated password travels in the environment, never argv, and
  is saved mode 600 only when actually applied.
- Frontend JSON carries no default password.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
FREDY_CT = REPO_ROOT / "ct" / "fredy.sh"
FREDY_INSTALL = REPO_ROOT / "install" / "fredy-install.sh"
FREDY_JSON = REPO_ROOT / "frontend" / "public" / "json" / "fredy.json"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class TestFredyCr851(unittest.TestCase):
    def setUp(self) -> None:
        self.ct = read(FREDY_CT)
        self.inst = read(FREDY_INSTALL)

    def test_bash_syntax(self) -> None:
        for path in (FREDY_CT, FREDY_INSTALL):
            proc = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(proc.returncode, 0, f"{path}: {proc.stderr}")

    def test_guest_url_default_before_functions_load(self) -> None:
        default_at = self.inst.index('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-')
        load_at = self.inst.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, load_at)

    def test_exit_wrapper_installed_before_stop(self) -> None:
        trap_at = self.ct.index("trap 'fredy_update_exit_handler' EXIT")
        flag_at = self.ct.index("_fredy_stopped=1", trap_at)
        stop_at = self.ct.index("systemctl stop fredy", flag_at)
        self.assertLess(trap_at, stop_at)
        self.assertLess(flag_at, stop_at)

    def test_exit_wrapper_chains_core_on_exit(self) -> None:
        self.assertIn("fredy_restart_on_exit", self.ct)
        self.assertIn('(exit "$ec")', self.ct)
        self.assertIn("on_exit", self.ct)

    def test_guard_disarmed_on_abort_and_success(self) -> None:
        abort_at = self.ct.index("abort_update() {")
        self.assertIn("_fredy_stopped=0", self.ct[abort_at : abort_at + 200])
        start_at = self.ct.index("systemctl start fredy || abort_update")
        self.assertIn("_fredy_stopped=0", self.ct[start_at : start_at + 120])

    def test_unguarded_cleanup_removals_abort_update(self) -> None:
        self.assertEqual(self.ct.count('rm -rf "${backup_dir}" || abort_update'), 2)

    def test_bootstrap_replaces_default_before_enable(self) -> None:
        boot_at = self.inst.index("FREDY_BOOTSTRAP_APPLIED")
        enable_at = self.inst.index("systemctl enable --now fredy")
        self.assertLess(boot_at, enable_at)

    def test_bootstrap_uses_upstream_storage_headlessly(self) -> None:
        for needle in (
            "SqliteConnection.init()",
            "runMigrations()",
            "ensureAdminUserExists()",
            "updatePasswordHash",
            "hasher.verify(userStorage.DEFAULT_ADMIN_PASSWORD",
            "FREDY_BOOTSTRAP_PRESERVED",
        ):
            self.assertIn(needle, self.inst)

    def test_bootstrap_refuses_enable_on_failure(self) -> None:
        self.assertIn(
            "refusing to enable fredy with the known default administrator password",
            self.inst,
        )

    def test_bootstrap_password_via_environment_not_argv(self) -> None:
        self.assertIn("export FREDY_BOOTSTRAP_PASSWORD=", self.inst)
        runuser_line = next(
            line for line in self.inst.splitlines() if "runuser -u fredy" in line
        )
        self.assertNotIn("FREDY_BOOTSTRAP_PASSWORD=", runuser_line)

    def test_generated_credentials_saved_mode_600_only_when_applied(self) -> None:
        self.assertIn('FREDY_CREDS_FILE="/root/.fredy-credentials"', self.inst)
        applied_at = self.inst.index("FREDY_BOOTSTRAP_APPLIED")
        write_at = self.inst.index('} >"${FREDY_CREDS_FILE}"', applied_at)
        self.assertLess(applied_at, write_at)
        self.assertIn('chmod 600 "${FREDY_CREDS_FILE}"', self.inst)

    def test_no_known_default_password_advertised(self) -> None:
        self.assertNotIn("admin / admin", self.ct)
        self.assertNotIn("Sign in with admin", self.ct)

    def test_sonar_s5332_no_cleartext_scheme_in_banner(self) -> None:
        # S5332: the access banner is scheme-less host:port, no http://.
        self.assertNotIn("http://", self.ct)
        self.assertIn("${IP}:9998", self.ct)

    def test_sonar_s7684_version_env_is_all_caps(self) -> None:
        # S7684: the exported version env var reaching the installer is
        # ALL_CAPS in both the ct script and the install script.
        self.assertNotIn("var_fredy_version", self.ct)
        self.assertNotIn("var_fredy_version", self.inst)
        self.assertIn("VAR_FREDY_VERSION", self.ct)
        self.assertIn("VAR_FREDY_VERSION", self.inst)


class TestFredyFrontendJsonCr851(unittest.TestCase):
    def test_no_default_password_and_generated_credential_note(self) -> None:
        data = json.loads(read(FREDY_JSON))
        self.assertIsNone(data["default_credentials"]["password"])
        text = " ".join(n["text"] for n in data["notes"])
        self.assertIn("/root/.fredy-credentials", text)
        self.assertNotIn("First sign-in: admin / admin.", text)


if __name__ == "__main__":
    unittest.main()

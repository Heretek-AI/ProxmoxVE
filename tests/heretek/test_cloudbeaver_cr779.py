"""Regression tests for CloudBeaver CodeRabbit remediation (PR #779).

Covers: the new deployment's ``systemctl start`` being guarded so a
failure restores the previous pin (instead of exiting through
``catch_errors``/errexit with the new pin recorded and the service
stopped), and the workspace being snapshotted while stopped and
restored before the older pin restarts (upstream does not support
downgrades against a migrated workspace).
"""

from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = ROOT / "ct" / "cloudbeaver.sh"


class CloudBeaverCr779Tests(unittest.TestCase):
    def setUp(self):
        self.ct = CT_SCRIPT.read_text(encoding="utf-8")

    def test_new_service_start_is_guarded_into_rollback(self):
        # Every bare start of the new deployment must route through
        # recovery; a bare `systemctl start cloudbeaver` after the
        # pin write would abort via errexit before rollback ran.
        self.assertIn("systemctl start cloudbeaver || rollback", self.ct)
        rollback_def = self.ct.index("rollback() {")
        self.assertLess(
            rollback_def,
            self.ct.index("systemctl start cloudbeaver || rollback"),
        )

    def test_rollback_restores_pin_then_workspace_then_restarts(self):
        rollback = self.ct[
            self.ct.index("rollback() {") : self.ct.index('msg_info "Updating')
        ]
        self.assertIn(".env.pre-update", rollback)
        self.assertIn("workspace.pre-update", rollback)
        self.assertIn("workspace.restore", rollback)
        # Stop first, restore pin + workspace, only then recreate/start.
        self.assertLess(
            rollback.index("systemctl stop"), rollback.index(".env.pre-update")
        )
        self.assertLess(
            rollback.index("workspace.restore"),
            rollback.index("systemctl start cloudbeaver"),
        )

    def test_workspace_snapshot_taken_while_stopped_before_pin_write(self):
        stop = self.ct.index('msg_info "Stopping ${APP} Service"')
        snapshot = self.ct.index(
            "cp -a /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.pre-update"
        )
        pin_write = self.ct.index(
            "printf 'CLOUDBEAVER_VERSION=%s\\n' \"$latest_version\""
        )
        self.assertLess(stop, snapshot)
        self.assertLess(snapshot, pin_write)

    def test_snapshot_failure_aborts_before_updating(self):
        self.assertIn(
            "if ! cp -a /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.pre-update; then",
            self.ct,
        )

    def test_no_bare_start_remains_after_pin_write(self):
        pin_write = self.ct.index(
            "printf 'CLOUDBEAVER_VERSION=%s\\n' \"$latest_version\""
        )
        after = self.ct[pin_write:]
        for line in after.splitlines():
            stripped = line.strip()
            if stripped.startswith("systemctl start cloudbeaver"):
                self.assertTrue(
                    "|| rollback" in stripped or "|| true" in stripped,
                    f"unguarded start after pin write: {stripped!r}",
                )

    def test_pull_failure_routes_through_rollback(self):
        pull = self.ct.index(
            "docker compose --project-directory /opt/cloudbeaver -f /opt/cloudbeaver/docker-compose.yml pull"
        )
        self.assertIn("rollback", self.ct[pull : pull + 400])

    def test_snapshot_cleared_only_after_readiness(self):
        ready_check = self.ct.index("curl -fsS --connect-timeout 2")
        cleanup = self.ct.index(
            "rm -rf /opt/cloudbeaver/workspace.pre-update /opt/cloudbeaver/workspace.restore /opt/cloudbeaver/workspace.failed"
        )
        self.assertLess(ready_check, cleanup)

    def test_rollback_requires_successful_copy_before_activation(self):
        rollback = self.ct[
            self.ct.index("rollback() {") : self.ct.index('msg_info "Updating')
        ]
        # cp -a must succeed (not || msg_error) before the restore
        # copy is activated; a partial copy is never activated.
        self.assertIn(
            "elif ! cp -a /opt/cloudbeaver/workspace.pre-update/. /opt/cloudbeaver/workspace.restore/; then",
            rollback,
        )
        self.assertNotIn(
            "cp -a /opt/cloudbeaver/workspace.pre-update/. /opt/cloudbeaver/workspace.restore/ ||",
            rollback,
        )
        cp_idx = rollback.index(
            "cp -a /opt/cloudbeaver/workspace.pre-update/. /opt/cloudbeaver/workspace.restore/"
        )
        conf_idx = rollback.index(
            "[[ ! -d /opt/cloudbeaver/workspace.restore/conf ]]"
        )
        activate_idx = rollback.index(
            "mv /opt/cloudbeaver/workspace.restore /opt/cloudbeaver/workspace"
        )
        self.assertLess(cp_idx, conf_idx)
        self.assertLess(conf_idx, activate_idx)
        # Any prerequisite failure keeps snapshots, leaves the service
        # stopped, and exits before the restart tail.
        failed_gate = rollback.index('if [[ "$rollback_failed" -ne 0 ]]; then')
        restart = rollback.index("docker compose --project-directory")
        self.assertLess(failed_gate, restart)
        self.assertIn("left stopped", rollback[failed_gate:restart])

    def test_rollback_guards_stop_pin_and_moves(self):
        rollback = self.ct[
            self.ct.index("rollback() {") : self.ct.index('msg_info "Updating')
        ]
        self.assertIn("if ! systemctl stop cloudbeaver", rollback)
        self.assertIn(
            "elif ! cp /opt/cloudbeaver/.env.pre-update /opt/cloudbeaver/.env",
            rollback,
        )
        self.assertNotIn(
            "cp /opt/cloudbeaver/.env.pre-update /opt/cloudbeaver/.env 2>/dev/null || true",
            rollback,
        )
        self.assertIn(
            "if ! mv /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.failed",
            rollback,
        )
        self.assertIn(
            "elif ! mv /opt/cloudbeaver/workspace.restore /opt/cloudbeaver/workspace",
            rollback,
        )
        self.assertNotIn(
            "mv /opt/cloudbeaver/workspace.restore /opt/cloudbeaver/workspace ||",
            rollback,
        )

    def test_unresolved_snapshot_blocks_new_update(self):
        guard = self.ct.index("-e /opt/cloudbeaver/workspace.pre-update")
        snapshot_rm = self.ct.index(
            "rm -rf /opt/cloudbeaver/workspace.pre-update\n  if ! cp -a"
        )
        self.assertLess(guard, snapshot_rm)
        self.assertIn("Refusing to update until recovery is resolved", self.ct)
        # The guard must not start the service against a possibly
        # migrated workspace.
        guard_block = self.ct[guard : self.ct.index("fi", guard)]
        self.assertNotIn("systemctl start", guard_block)

    def test_successful_rollback_consumes_snapshot_failed_keeps_it(self):
        rollback = self.ct[
            self.ct.index("rollback() {") : self.ct.index('msg_info "Updating')
        ]
        restart = rollback.index("docker compose --project-directory")
        consume = rollback.index(
            "rm -rf /opt/cloudbeaver/workspace.pre-update", restart
        )
        self.assertLess(restart, consume)
        # The failed-rollback exit precedes the consume step.
        self.assertLess(rollback.index('did not complete'), consume)


if __name__ == "__main__":
    unittest.main()

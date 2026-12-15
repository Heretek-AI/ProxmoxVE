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

    def test_sonar_shell_backticks_and_cleartext_footer(self):
        # Sonar shell:S7689: no backticks anywhere in the shell script
        # (the two hits were backtick-quoted words in comments).
        # Sonar shell:S5332: CloudBeaver serves plain HTTP, so the
        # completion address is printed scheme-less; the loopback
        # /status probes keep their exempt http://127.0.0.1 form.
        self.assertNotIn("`", self.ct)
        self.assertNotIn("http://${IP}:8978", self.ct)
        self.assertIn("${IP}:8978", self.ct)
        self.assertIn("http://127.0.0.1:8978/status", self.ct)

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
        # Scope to the UPDATE readiness poll: the rollback poll is the
        # first matching curl in the file, so an unscoped lookup would
        # still pass if the update poll were removed entirely.
        starting = self.ct.index('msg_info "Starting ${APP} Service"')
        ready_check = self.ct.index("curl -fsS --connect-timeout 2", starting)
        cleanup = self.ct.index(
            "rm -rf /opt/cloudbeaver/workspace.pre-update /opt/cloudbeaver/workspace.restore /opt/cloudbeaver/workspace.failed",
            starting,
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
        conf_idx = rollback.index("[[ ! -d /opt/cloudbeaver/workspace.restore/conf ]]")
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
        self.assertIn("Refusing to update until recovery is resolved", self.ct)
        # The guard must not start the service against a possibly
        # migrated workspace, and must precede every mutation of the
        # new update: stopping, the .env backup cp (which would
        # overwrite the retained pin backup) and the workspace
        # snapshot (whose rm must never delete a retained copy).
        # End the slice at the guard's closing `fi` as a complete
        # line (the first bare "fi" substring sits inside
        # "verified" in the error message and would skip the tail).
        guard_end = self.ct.index("\n  fi\n", guard) + len("\n  fi\n")
        guard_block = self.ct[guard:guard_end]
        self.assertNotIn("systemctl start", guard_block)
        stop = self.ct.index('msg_info "Stopping ${APP} Service"')
        env_backup = self.ct.index(
            "cp /opt/cloudbeaver/.env /opt/cloudbeaver/.env.pre-update || {"
        )
        snapshot = self.ct.index(
            "cp -a /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.pre-update"
        )
        self.assertLess(guard, stop)
        self.assertLess(guard, env_backup)
        self.assertLess(guard, snapshot)
        self.assertIn(
            "-f /opt/cloudbeaver/.env.pre-update", self.ct[guard : guard + 300]
        )
        # No rm of the retained snapshot before the snapshot cp; the
        # only pre-update rm on the update path is the partial-copy
        # cleanup inside the snapshot-failure branch.
        update_path = self.ct[self.ct.index('msg_info "Updating') :]
        rel_snapshot = update_path.index(
            "cp -a /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.pre-update"
        )
        snapshot_failure_cleanup = update_path.index(
            "rm -rf /opt/cloudbeaver/workspace.pre-update", rel_snapshot
        )
        self.assertGreater(snapshot_failure_cleanup, rel_snapshot)

    def test_successful_rollback_consumes_env_backup_after_restart(self):
        rollback = self.ct[
            self.ct.index("rollback() {") : self.ct.index('msg_info "Updating')
        ]
        restart = rollback.index("docker compose --project-directory")
        consume_ws = rollback.index(
            "rm -rf /opt/cloudbeaver/workspace.pre-update", restart
        )
        consume_env = rollback.index(
            "rm -f /opt/cloudbeaver/.env.pre-update", consume_ws
        )
        self.assertLess(consume_ws, consume_env)
        # Failed-rollback exits precede the consume step.
        self.assertLess(rollback.index("did not complete"), consume_ws)

    def test_rollback_consumes_snapshot_only_after_status_ready(self):
        rollback = self.ct[
            self.ct.index("rollback() {") : self.ct.index('msg_info "Updating')
        ]
        restart = rollback.index("docker compose --project-directory")
        tail = rollback[restart:]
        # The oneshot unit's successful start proves little: the
        # restored service must answer /status (bounded poll)
        # before the recovery files are consumed.
        status_poll = tail.index("127.0.0.1:8978/status")
        consume = tail.index("rm -rf /opt/cloudbeaver/workspace.pre-update")
        self.assertLess(status_poll, consume)
        self.assertIn("restore_deadline", tail)
        # A never-ready restore keeps both snapshots and exits
        # before the consume step. Require the actual timeout guard
        # (not just its error text): disabling the guard would let
        # execution fall through to the consume step below.
        guard = tail.index('if [[ "$restored" != "1" ]]; then')
        self.assertLess(guard, tail.index("did not become ready"))
        never_ready_exit = tail.index("exit 1", guard)
        self.assertLess(tail.index("did not become ready"), never_ready_exit)
        self.assertLess(never_ready_exit, consume)

    def test_preparation_failures_remove_pin_backup(self):
        # Pre-activation failures leave the installed pin and live
        # workspace unchanged, so the newly created .env.pre-update
        # must be removed: leaving it would trip the recovery guard
        # on every retry. Both the pin-backup copy (partial file)
        # and the workspace snapshot copy must clean it up before
        # the unchanged service is restarted.
        backup = self.ct.index(
            "cp /opt/cloudbeaver/.env /opt/cloudbeaver/.env.pre-update || {"
        )
        backup_block = self.ct[
            backup : self.ct.index("systemctl start cloudbeaver || true", backup)
        ]
        self.assertIn("rm -f /opt/cloudbeaver/.env.pre-update", backup_block)

        snapshot = self.ct.index(
            "if ! cp -a /opt/cloudbeaver/workspace /opt/cloudbeaver/workspace.pre-update; then"
        )
        snapshot_block = self.ct[snapshot : self.ct.index("exit 1", snapshot)]
        self.assertIn("rm -rf /opt/cloudbeaver/workspace.pre-update", snapshot_block)
        self.assertIn("rm -f /opt/cloudbeaver/.env.pre-update", snapshot_block)
        self.assertLess(
            snapshot_block.index("rm -f /opt/cloudbeaver/.env.pre-update"),
            snapshot_block.index("systemctl start cloudbeaver || true"),
        )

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
        self.assertLess(rollback.index("did not complete"), consume)


if __name__ == "__main__":
    unittest.main()

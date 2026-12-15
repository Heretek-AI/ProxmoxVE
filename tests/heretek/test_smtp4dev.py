#!/usr/bin/env python3
"""Regression tests for the smtp4dev CodeRabbit remediation (#752).

Contracts:

* Old version marker is read before the service is stopped, and written
  atomically (tempfile + rename) so a failed write cannot truncate it.
* Post-stop recovery moves/cleanups are guarded so a bookkeeping failure
  cannot bypass the restart via the ERR trap. Every ``rm`` at/after the
  successful stop (including multi-argument ``rm -rf`` forms) must carry
  ``|| true``/handler or sit in an ``if`` condition.
* Application readiness (HTTP probe) gates deletion of the previous
  tree on both the update and rollback paths.
* The installer fails when the service stopped during the readiness
  window instead of warn-only completion.
* Rollback marker restoration is checked independently of service
  recovery (retried after the failed tree is removed, else the stale
  marker is invalidated), and restore moves after an ignored removal
  use ``mv -T`` so a leftover tree cannot be nested silently.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "smtp4dev.sh"
INSTALL_PATH = REPO_ROOT / "install" / "smtp4dev-install.sh"


class Smtp4devRemediationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_marker_read_before_service_stop(self) -> None:
        read_at = self.ct.index('old_version="$(cat "$HOME/.smtp4dev")"')
        stop_at = self.ct.index("systemctl stop smtp4dev")
        self.assertLess(read_at, stop_at)

    def test_marker_write_is_atomic_not_truncating(self) -> None:
        self.assertIn('mktemp "$HOME/.smtp4dev.XXXXXX"', self.ct)
        self.assertNotIn('printf \'%s\\n\' "${release#v}" >"$HOME/.smtp4dev"', self.ct)
        self.assertNotIn('printf \'%s\\n\' "$old_version" >"$HOME/.smtp4dev"', self.ct)

    def test_recovery_moves_are_guarded(self) -> None:
        for line in self.ct.splitlines():
            stripped = line.strip()
            self.assertFalse(
                stripped.startswith('mv "${prevdir}/tree"'),
                f"unguarded recovery mv: {line.strip()}",
            )

        # Every rm cleanup executed after the service has successfully
        # stopped must carry a failure guard (|| true/handler, or an
        # if/elif condition): under set -E a bare rm failure aborts via
        # the ERR trap before `systemctl start` can run. Checking only
        # the exact single-arg 'rm -rf "${prevdir}"' missed multi-arg
        # forms such as the stage-failure cleanup below. Pre-stop
        # cleanups (download/stage/stop-failure branches, above
        # "Stopped Service") are exempt: the service is still up there,
        # so aborting on failure is the intended outcome.
        stop_at = self.ct.index("systemctl stop smtp4dev")
        stopped_at = self.ct.index('msg_ok "Stopped Service"')
        self.assertLess(stop_at, stopped_at)
        post_stop = [
            line
            for line in self.ct[stopped_at:].splitlines()
            if re.search(r"\brm\s+-\w+", line)
        ]
        # 13 `rm -rf ... || true` + 3 `if rm -f ...` at HEAD; the floor
        # keeps the sweep non-vacuous if the anchor or slice breaks.
        self.assertGreaterEqual(len(post_stop), 16)
        for line in post_stop:
            stripped = line.strip()
            rm_at = re.search(r"\brm\s+-\w+", stripped)
            self.assertIsNotNone(rm_at, f"post-stop rm not matched: {stripped}")
            assert rm_at is not None  # for type checkers; proven above
            guarded = stripped.startswith(("if ", "elif ", "while ")) or (
                "||" in stripped[rm_at.start() :]
            )
            self.assertTrue(
                guarded,
                f"unguarded post-stop rm can bypass restart: {stripped}",
            )
        # The multi-argument cleanup explicitly: dropping its guard must
        # fail here even though no single-arg form changed.
        multi = [
            line.strip()
            for line in post_stop
            if 'rm -rf "${tmpdir}" "${stage}" "${prevdir}"' in line
        ]
        self.assertTrue(multi, "expected multi-arg post-stop cleanup not found")
        for stripped in multi:
            self.assertIn("|| true", stripped)

    def test_readiness_gates_prevdir_deletion(self) -> None:
        self.assertIn("http://127.0.0.1:5000/", self.ct)
        self.assertIn("systemctl start smtp4dev && smtp4dev_wait_ready", self.ct)
        gate_at = self.ct.index(
            "if ! systemctl start smtp4dev || ! smtp4dev_wait_ready"
        )
        last_delete = self.ct.rindex('rm -rf "${prevdir}"')
        self.assertLess(gate_at, last_delete)

    def test_installer_fails_if_service_stopped_during_readiness(self) -> None:
        stopped_at = self.install.index("smtp4dev stopped during startup")
        warn_at = self.install.index("smtp4dev did not answer")
        self.assertLess(stopped_at, warn_at)
        branch = self.install[
            self.install.rindex("if ! systemctl", 0, stopped_at) : warn_at
        ]
        self.assertIn("exit 1", branch)
        self.assertIn("systemctl is-active --quiet smtp4dev", branch)

    def test_restore_moves_after_ignored_removal_use_mv_T(self) -> None:
        # A leftover ${install_dir} after `rm -rf ... || true` would nest
        # the previous tree at ${install_dir}/tree under a plain mv; mv -T
        # fails instead, keeping the backup and reporting its location.
        self.assertEqual(self.ct.count('mv -T "${prevdir}/tree" "${install_dir}"'), 3)
        # The stage-failure restore (line ~172) may stay plain: the failed
        # mv into place already moved ${install_dir} away before it.
        self.assertEqual(self.ct.count('mv "${prevdir}/tree" "${install_dir}"'), 1)

    def test_rollback_marker_failure_is_checked_retried_and_reported(self) -> None:
        self.assertNotIn('smtp4dev_write_marker "$old_version" || true', self.ct)
        rollback = self.ct[self.ct.index("failed to start after update") :]
        self.assertIn('if ! smtp4dev_write_marker "$old_version"', rollback)
        self.assertIn("will retry after removing the failed release", rollback)
        # Stale marker is invalidated when the retry also fails, and the
        # "restored and restarted" claim is gated on the marker outcome.
        self.assertIn('if ! rm -f "$HOME/.smtp4dev"', rollback)
        self.assertIn('if [[ "$marker_ok" == "1" ]]', rollback)
        self.assertIn("could not be restored", rollback)
        # Retry happens after the failed release is removed (frees space).
        first_write = rollback.index('smtp4dev_write_marker "$old_version"')
        removal = rollback.index('rm -rf "${install_dir}"')
        retry = rollback.index('smtp4dev_write_marker "$old_version"', first_write + 1)
        self.assertLess(first_write, removal)
        self.assertLess(removal, retry)
        # Removal (no-prior-marker case) is retried after the failed tree
        # is removed too, and its outcome gates the success report.
        self.assertIn('elif [[ "$marker_ok" != "1" ]]', rollback)
        self.assertIn("retry removing the stale new-release marker", rollback)
        self.assertIn("marker_ok=1", rollback)
        # Atomic marker write replaces, never nests into a directory/leftover.
        self.assertIn('mv -T "$marker_tmp" "$HOME/.smtp4dev"', self.ct)

    def test_completion_banner_scheme_less_no_repeated_empty_literal(self) -> None:
        # Sonar shell:S5332: smtp4dev serves plaintext HTTP, so the footer
        # address is printed scheme-less (the readiness probes use the
        # exempt loopback host). Sonar shell:S1192: the footer is built
        # with printf -v and CL_RESET hoisted, no empty literal repeats,
        # and no backtick command substitution (shell:S7689) remains.
        self.assertNotIn("http://${IP}:5000", self.ct)
        self.assertIn("'%s%s%s%s:5000%s'", self.ct)
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertEqual(self.ct.count("${CL}"), 1)
        self.assertNotIn('""', self.ct)
        self.assertNotIn("`", self.ct)
        self.assertNotIn("NOSONAR", self.ct)

    def test_no_direct_marker_truncation_in_updater(self) -> None:
        # The installer's first-time marker write is out of scope here: on a
        # fresh install there is no previous marker to preserve. The updater
        # must never truncate an existing marker (see atomic-write test).
        for line in self.ct.splitlines():
            if ".smtp4dev.XXXXXX" in line:
                continue
            self.assertIsNone(
                re.search(r'>\s*"?\$HOME/\.smtp4dev["\']?\s*$', line),
                f"direct marker truncation remains: {line.strip()}",
            )


if __name__ == "__main__":
    unittest.main()

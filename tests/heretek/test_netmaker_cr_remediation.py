#!/usr/bin/env python3
"""Regression tests for Netmaker CodeRabbit remediation (#763).

Contracts:

* The generated updater disarms rollback (``recovery_armed=0``) after
  the replacement passes its API health check and *before* deleting
  the pre-update backups. While armed, a cleanup failure would make
  the EXIT handler roll the healthy replacement back onto an
  incomplete snapshot (rollback deletes live data before restoring).
* The catalogue TLS/enrollment notes set ``SERVER_HTTP_HOST`` to the
  TLS proxy host (``api.<domain>``) and instruct generating new
  enrollment tokens after changing it: enrollment tokens carry
  ``SERVER_HTTP_HOST``, so leaving it at ``var_server_host`` sends
  netclient registration to the wrong host.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "netmaker-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "netmaker.json"


def updater_body(install: str) -> str:
    """Return the generated netmaker-update script body (MAIN heredoc)."""
    pos = 0
    while True:
        start = install.index("cat <<'MAIN'", pos)
        end = install.index("\nMAIN\n", start)
        body = install[start:end]
        if "recovery_armed" in body:
            return body
        pos = end


class NetmakerCrRemediationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.updater = updater_body(cls.install)
        cls.notes = "\n".join(
            n["text"]
            for n in json.loads(JSON_PATH.read_text(encoding="utf-8"))["notes"]
        )

    def test_rollback_disarmed_before_backup_cleanup(self) -> None:
        # Ordering on active (non-comment) code only: the disarm after
        # the readiness check must precede the cleanup deletions, and
        # recovery must stay armed through replacement/readiness.
        active = "\n".join(
            line
            for line in self.updater.splitlines()
            if not line.lstrip().startswith("#")
        )
        ready_at = active.index('if [[ "$ready" != "1" ]]')
        # The cleanup disarm is the recovery_armed=0 after the ready
        # block closes (the in-block disarm before `exit 1` does not count).
        ready_block_end = active.index("\nfi\n", ready_at)
        disarm_at = active.index("recovery_armed=0", ready_block_end)
        data_rm_at = active.index("rm -rf /opt/netmaker/data.pre-update", ready_at)
        bin_rm_at = active.index("rm -f /opt/netmaker/netmaker.pre-update", ready_at)
        self.assertLess(disarm_at, data_rm_at)
        self.assertLess(disarm_at, bin_rm_at)
        armed_at = active.index("recovery_armed=1")
        self.assertLess(armed_at, ready_at)

    def test_cleanup_failure_leaves_healthy_replacement_intact(self) -> None:
        lines = self.updater.splitlines(keepends=True)
        # Handler definition + trap (production code).
        handler_start = next(
            i for i, l in enumerate(lines) if l.startswith("update_exit_handler()")
        )
        handler_end = next(
            i
            for i in range(handler_start, len(lines))
            if lines[i].startswith("trap update_exit_handler EXIT")
        )
        handler_block = "".join(lines[handler_start : handler_end + 1])
        # Production tail from the readiness failure block onward.
        tail_start = next(
            i
            for i, l in enumerate(lines)
            if l.strip() == 'if [[ "$ready" != "1" ]]; then'
        )
        tail = "".join(lines[tail_start:])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            opt = root / "opt" / "netmaker"
            (opt / "data").mkdir(parents=True)
            (opt / "data" / "marker").write_text("live\n", encoding="utf-8")
            (opt / "data.pre-update").mkdir()
            (opt / "data.pre-update" / "marker").write_text(
                "backup\n", encoding="utf-8"
            )
            (opt / "netmaker").write_text("new\n", encoding="utf-8")
            (opt / "netmaker.pre-update").write_text("old\n", encoding="utf-8")
            staged = root / "staged"
            staged.mkdir()

            def retarget(text: str) -> str:
                return text.replace("/opt/netmaker", str(opt))

            harness = (
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f"STAGED_DIR={staged}\n"
                "VERSION=9.9.9\nCURRENT=1.8.0\nready=1\n"
                "recovery_armed=1\nbackups_complete=1\nreplacement_done=1\n"
                # Rollback stub mirrors the production destructive restore
                # (delete live data, move the backup into its place).
                + f'rollback_update() {{ echo ROLLBACK_CALLED; command rm -rf "{opt}/data"; command mv "{opt}/data.pre-update" "{opt}/data"; }}\n'
                + handler_block.replace(
                    'rm -rf "${STAGED_DIR}"', f'command rm -rf "{staged}"'
                )
                + "\n"
                # rm stub: backup cleanup fails, everything else delegates.
                + 'rm() { case " $* " in *data.pre-update*) return 1;; esac; command rm "$@"; }\n'
                + retarget(tail)
            )
            script = root / "update-tail.sh"
            script.write_text(harness, encoding="utf-8")
            r = subprocess.run(
                ["bash", str(script)],
                capture_output=True,
                text=True,
                timeout=30,
                env=dict(os.environ),
            )
            # Cleanup failed, so the run exits nonzero - but rollback
            # must NOT have run and the live data must be intact.
            self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertNotIn("ROLLBACK_CALLED", r.stdout + r.stderr)
            self.assertEqual(
                (opt / "data" / "marker").read_text(encoding="utf-8"), "live\n"
            )
            self.assertEqual((opt / "netmaker").read_text(encoding="utf-8"), "new\n")

    def test_enrollment_host_is_tls_proxy(self) -> None:
        self.assertIn("SERVER_HTTP_HOST=api.<domain>", self.notes)
        self.assertIn("Generate new enrollment tokens after changing", self.notes)
        self.assertIn("generate new enrollment tokens after changing", self.notes)
        # The TLS note must say SERVER_HTTP_HOST is not var_server_host.
        self.assertIn("not var_server_host", self.notes)

    def test_syntax_and_json(self) -> None:
        r = subprocess.run(
            ["bash", "-n", str(INSTALL_PATH)], capture_output=True, text=True
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        json.loads(JSON_PATH.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()

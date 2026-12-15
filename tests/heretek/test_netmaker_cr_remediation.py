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
import shlex
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "netmaker-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "netmaker.json"
CT_PATH = REPO_ROOT / "ct" / "netmaker.sh"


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
        # Recovery must stay armed through replacement AND the
        # health-check loop. The only disarms before the cleanup
        # disarm are the failure-path ones, each immediately after an
        # explicit rollback_update (start failure, readiness failure);
        # any other intervening disarm would silently disable
        # rollback for a failed health check.
        active_lines = active.splitlines()
        armed_line = active[:armed_at].count("\n")
        disarm_line = active[:disarm_at].count("\n")
        for idx in range(armed_line + 1, disarm_line):
            if active_lines[idx].strip() == "recovery_armed=0":
                prev = next(
                    active_lines[j].strip()
                    for j in range(idx - 1, -1, -1)
                    if active_lines[j].strip()
                )
                self.assertEqual(
                    prev,
                    "rollback_update",
                    f"intervening disarm at updater line {idx} not after rollback",
                )
        readyzero_at = active.index("ready=0", armed_at)
        self.assertLess(armed_at, readyzero_at)
        self.assertLess(readyzero_at, ready_at)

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
                # Shell-quote the replacement so a temp root containing
                # spaces stays a single operand in the cleanup lines.
                return text.replace("/opt/netmaker", shlex.quote(str(opt)))

            sentinel = root / "cleanup-failed.sentinel"
            harness = (
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                f"STAGED_DIR={shlex.quote(str(staged))}\n"
                "VERSION=9.9.9\nCURRENT=1.8.0\nready=1\n"
                "recovery_armed=1\nbackups_complete=1\nreplacement_done=1\n"
                # Rollback stub mirrors the production destructive restore
                # (delete live data, move the backup into its place).
                + f"rollback_update() {{ echo ROLLBACK_CALLED; command rm -rf {shlex.quote(str(opt / 'data'))}; command mv {shlex.quote(str(opt / 'data.pre-update'))} {shlex.quote(str(opt / 'data'))}; }}\n"
                + handler_block.replace(
                    'rm -rf "${STAGED_DIR}"',
                    f"command rm -rf {shlex.quote(str(staged))}",
                )
                + "\n"
                # rm stub: backup cleanup fails (leaving a sentinel so
                # the test proves THIS failure happened), else delegates.
                + f'rm() {{ case " $* " in *data.pre-update*) echo CLEANUP_RM_FAILED; : > {shlex.quote(str(sentinel))}; return 1;; esac; command rm "$@"; }}\n'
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
            # The injected cleanup failure really happened (sentinel +
            # marker), the run exits nonzero - but rollback must NOT
            # have run and the live data must be intact.
            self.assertTrue(sentinel.exists(), r.stdout + r.stderr)
            self.assertIn("CLEANUP_RM_FAILED", r.stdout + r.stderr)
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

    def test_caller_message_does_not_claim_restoration(self) -> None:
        # A late cleanup failure leaves the healthy replacement
        # installed, so the caller must not claim the previous
        # version was restored.
        ct = CT_PATH.read_text(encoding="utf-8")
        self.assertNotIn("previous version restored if a backup existed", ct)
        self.assertIn("healthy replacement remains installed", ct)

    def test_ct_footer_scheme_less_and_no_repeated_empty_literal(self) -> None:
        # Sonar shell:S5332: the API serves plain HTTP (TLS via a
        # reverse proxy per the catalogue notes), so the footer
        # address is printed scheme-less; the installer loopback
        # health probes stay exempt and unchanged. Sonar shell:S1192:
        # the footer is built as one printf -v string with CL_RESET
        # hoisted, so no empty string literal is repeated per line.
        ct = CT_PATH.read_text(encoding="utf-8")
        self.assertNotIn("http://${IP}:8081", ct)
        self.assertIn('readonly CL_RESET="${CL}"', ct)
        self.assertIn("printf -v _cs_footer", ct)
        self.assertIn("%s%s%s%s:8081%s", ct)
        self.assertIn("http://127.0.0.1:8081/api/server/health", self.install)
        self.assertNotIn("NOSONAR", ct)

    def test_syntax_and_json(self) -> None:
        for path in (INSTALL_PATH, CT_PATH):
            r = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(r.returncode, 0, r.stderr)
        json.loads(JSON_PATH.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()

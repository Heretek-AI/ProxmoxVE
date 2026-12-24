#!/usr/bin/env python3
"""run-ct-test.sh KEEP_ON_FAIL / artifact contract.

The E2E harness gained a debug mode for factory use: on failure,
KEEP_ON_FAIL=1 keeps the created CT alive and captures in-CT diagnostics
into ARTIFACT_DIR instead of destroying the CT in the EXIT trap. Default
behaviour (unset/0) must remain: always destroy, always exit with the
original failure code. The harness script's stdout/stderr is always
tee'd to $ARTIFACT_DIR/run-ct-test.log.

These tests drive the real harness with a fake `pct` stub on PATH, so
the keep/destroy decision, the exit code, the captured artifacts, and
the run log are all proven functionally, not just by text matching.
Stdlib only, like the rest of tests/heretek.
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "heretek" / "tests" / "e2e" / "run-ct-test.sh"

FAKE_PCT = """#!/usr/bin/env bash
# Fake pct: state = lines "<id> <status> <name>" in $FAKE_PCT_STATE.
echo "$*" >> "$FAKE_PCT_LOG"
cmd="${1:-}"
case "$cmd" in
  list)
    echo "VMID        Status     Lock         Name"
    cat "$FAKE_PCT_STATE" 2>/dev/null
    ;;
  status)
    echo "status: running"
    ;;
  exec)
    shift 2  # drop "exec" and the CTID; remaining args start at "--"
    args="$*"
    case "$args" in
      *"test -x /usr/bin/update"*)
        exit "${FAKE_UPDATE_CHECK_RC:-0}"
        ;;
      *journalctl*)
        echo "fake journal output"
        ;;
      *)
        echo "fake exec: $args"
        ;;
    esac
    ;;
  destroy)
    id="$2"
    grep -v "^$id " "$FAKE_PCT_STATE" > "$FAKE_PCT_STATE.tmp" || true
    mv "$FAKE_PCT_STATE.tmp" "$FAKE_PCT_STATE"
    ;;
  shutdown|stop)
    ;;
  *)
    echo "fake pct: $*" >&2
    exit 1
    ;;
esac
exit 0
"""

FAKE_CT = """#!/usr/bin/env bash
echo "fake-ct-created-output"
echo "100 running fakeapp" >> "$FAKE_PCT_STATE"
"""


class TestKeepOnFailStaticContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = HARNESS.read_text(encoding="utf-8")

    def test_env_knobs_documented(self):
        self.assertIn("KEEP_ON_FAIL", self.text)
        self.assertIn("ARTIFACT_DIR", self.text)
        self.assertIn("run-ct-test.log", self.text)

    def test_cleanup_keeps_failed_ct_before_destroy(self):
        keep_pos = self.text.index('KEEP_ON_FAIL:-0}" == "1"')
        destroy_pos = self.text.index('pct destroy "$CREATED_CTID"')
        self.assertLess(keep_pos, destroy_pos)
        self.assertIn("capture_artifacts", self.text)

    def test_capture_includes_journal_and_status(self):
        self.assertIn("journalctl -n 500", self.text)
        self.assertIn("in-ct-status.txt", self.text)
        self.assertIn("pct.txt", self.text)

    def test_ct_script_output_teeed_to_run_log(self):
        self.assertIn('bash "$CT_SCRIPT" </dev/null 2>&1 | tee -a "$RUN_LOG"', self.text)

    def test_openhands_setup_script_present(self):
        setup = REPO_ROOT / ".openhands" / "setup.sh"
        self.assertTrue(setup.is_file(), ".openhands/setup.sh missing")
        text = setup.read_text(encoding="utf-8")
        self.assertIn("run-ct-test.sh", text)
        self.assertIn("test_run_ct_test_keep_on_fail.py", text)


class TestKeepOnFailFunctional(unittest.TestCase):
    def run_harness(self, keep_on_fail: bool, update_check_rc: int, artifact_dir=None, keep_tmp=False):
        tmp = Path(tempfile.mkdtemp(prefix="run-ct-test-keep-"))
        bindir = tmp / "bin"
        bindir.mkdir()
        pct = bindir / "pct"
        pct.write_text(FAKE_PCT, encoding="utf-8")
        pct.chmod(0o755)
        state = tmp / "pct-state"
        state.write_text("", encoding="utf-8")
        log = tmp / "pct-calls.log"
        log.write_text("", encoding="utf-8")
        fake_ct = tmp / "fakeapp.sh"
        fake_ct.write_text(FAKE_CT, encoding="utf-8")
        artifacts = artifact_dir if artifact_dir is not None else tmp / "artifacts"

        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        env["BOOTSTRAP"] = "0"
        env["FAKE_PCT_STATE"] = str(state)
        env["FAKE_PCT_LOG"] = str(log)
        env["FAKE_UPDATE_CHECK_RC"] = str(update_check_rc)
        env["ARTIFACT_DIR"] = str(artifacts)
        env["APP_NAME"] = "fakeapp"
        env.pop("KEEP_ON_FAIL", None)
        if keep_on_fail:
            env["KEEP_ON_FAIL"] = "1"

        proc = subprocess.run(
            ["bash", str(HARNESS), str(fake_ct)],
            cwd=str(tmp), env=env, capture_output=True, text=True, timeout=120,
        )
        return proc, state.read_text(encoding="utf-8"), log.read_text(encoding="utf-8"), artifacts

    def test_keep_on_fail_keeps_ct_and_captures_artifacts(self):
        # /usr/bin/update missing inside CT -> harness fails at update check.
        proc, state, calls, artifacts = self.run_harness(True, update_check_rc=1)
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("100 running fakeapp", state)  # CT kept alive
        self.assertNotIn("destroy", calls)  # no teardown destroy
        self.assertIn("KEEP_ON_FAIL=1: keeping failed CT 100", proc.stdout)
        # Artifacts captured.
        self.assertTrue((artifacts / "pct.txt").is_file())
        self.assertTrue((artifacts / "in-ct-status.txt").is_file())
        journal = (artifacts / "journal.txt").read_text(encoding="utf-8")
        self.assertIn("fake journal output", journal)
        # Run log always tee'd.
        run_log = (artifacts / "run-ct-test.log").read_text(encoding="utf-8")
        self.assertIn("fake-ct-created-output", run_log)

    def test_default_failure_destroys_created_ct(self):
        proc, state, calls, artifacts = self.run_harness(False, update_check_rc=1)
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertNotIn("100 running fakeapp", state)  # CT destroyed
        self.assertIn("destroy 100", calls)
        self.assertNotIn("keeping failed CT", proc.stdout)
        # Run log still captured even though the CT is gone.
        run_log = (artifacts / "run-ct-test.log").read_text(encoding="utf-8")
        self.assertIn("fake-ct-created-output", run_log)

    def test_success_destroys_ct_even_with_keep_on_fail(self):
        proc, state, calls, artifacts = self.run_harness(True, update_check_rc=0)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("PASS: fakeapp", proc.stdout)
        self.assertNotIn("100 running fakeapp", state)
        self.assertIn("destroy 100", calls)

    def test_invalid_artifact_dir_fails_before_running_the_ct_script(self):
        # ARTIFACT_DIR pointing at an existing regular file cannot be
        # created; the harness must fail closed before creating a CT or
        # running the ct script (which would otherwise fail at tee).
        tmp = Path(tempfile.mkdtemp(prefix="run-ct-test-keep-bad-"))
        blocker = tmp / "not-a-dir"
        blocker.write_text("x", encoding="utf-8")
        proc, state, calls, _ = self.run_harness(
            True, update_check_rc=0, artifact_dir=blocker
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("cannot create artifact directory", proc.stderr)
        self.assertEqual(state.strip(), "", "no CT should have been created")
        self.assertNotIn("fake-ct-created-output", proc.stdout + proc.stderr)
        self.assertNotIn("exec", calls)


if __name__ == "__main__":
    unittest.main()

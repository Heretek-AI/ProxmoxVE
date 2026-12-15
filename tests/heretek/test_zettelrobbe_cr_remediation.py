#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #858 (Zettelrobbe).

1. update_script read the new version back from the ~/.zettelrobbe
   marker, but core's check_for_gh_release() only sets
   CHECK_UPDATE_RELEASE and never overwrites the marker (verified in
   core lib/forge.func check_for_release). The helper therefore
   reinstalled the old tag forever. Use CHECK_UPDATE_RELEASE.
2. Concurrent /usr/bin/update runs could overlap: one run's stale
   snapshot could be restored over writes accepted after the other
   run committed. The whole transaction needs an exclusive flock.
3. abort_update ignored `systemctl stop` failure and restored over
   files the still-running process held open. A failed stop must
   retain the snapshot and leave live files untouched.
4. abort_update discarded restore_checked_backup's failure and
   restarted against missing/partial data. A failed restore must
   keep the service stopped and report the retained snapshot.
5. The snapshot covered only data/, but the helper replaces the
   checkout and node_modules in place (npm ci removes existing
   modules first), so rollback could not restore a runnable
   service. Snapshot the previous application too and retire it
   only after readiness passes.
6. create_backup skips mount-point paths and still returns success
   with an empty manifest entry (core lib/system.func), so the
   manifest must be checked for the data path before proceeding.
7. The guest installer lacked the COMMUNITY_SCRIPTS_URL default
   before loading FUNCTIONS_FILE_PATH (AGENTS.md guest contract).
"""

from __future__ import annotations

import fcntl
import glob
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "zettelrobbe.sh"
INSTALL_PATH = REPO_ROOT / "install" / "zettelrobbe-install.sh"

OLD_VERSION = "v1.0.0"
NEW_VERSION = "v9.9.9"

HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
export ROOT="__ROOT__"
export APP_DIR="__APP_DIR__"
APP="Zettelrobbe"
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO: $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
check_for_gh_release() {
  echo "check_for_gh_release $*" >>"$CALL_LOG"
  if [[ "${FAKE_PROBE_FAIL:-0}" == "1" ]]; then return 1; fi
  CHECK_UPDATE_RELEASE="__NEW_VERSION__"
  return 0
}
create_backup() {
  echo "create_backup $*" >>"$CALL_LOG"
  local store="${BACKUP_DIR:?}"
  local manifest="${store}/.manifest"
  local path
  mkdir -p "$store" || return 1
  : >"$manifest"
  for path in "$@"; do
    if [[ "${FAKE_BINDMOUNT:-0}" == "1" ]]; then
      echo "WARN: Skipping backup of '${path}' (is a mount point)" >&2
      continue
    fi
    mkdir -p "${store}/files$(dirname "$path")" || return 1
    cp -a "$path" "${store}/files${path}" || return 1
    echo "$path" >>"$manifest"
  done
  return 0
}
cp() {
  echo "cp $*" >>"$CALL_LOG"
  local count_file="$ROOT/cp-count" n=0
  [[ -f "$count_file" ]] && n=$(<"$count_file")
  n=$((n + 1))
  printf '%s' "$n" >"$count_file"
  if [[ "${FAKE_CP_FAIL_ON_CALL:-0}" == "$n" ]]; then return 1; fi
  command cp "$@"
}
systemctl() {
  echo "systemctl $*" >>"$CALL_LOG"
  case "${1:-}" in
    stop)
      local count_file="$ROOT/stop-count" n=0
      [[ -f "$count_file" ]] && n=$(<"$count_file")
      n=$((n + 1))
      printf '%s' "$n" >"$count_file"
      [[ "${FAKE_STOP_FAIL_ON_CALL:-0}" == "$n" ]] && return 1
      return 0
      ;;
    start) return "${FAKE_START_RC:-0}" ;;
    is-active) return "${FAKE_ACTIVE_RC:-0}" ;;
  esac
  return 0
}
curl() {
  echo "curl $*" >>"$CALL_LOG"
  return "${FAKE_CURL_RC:-0}"
}
sleep() { return 0; }
"""

FAKE_HELPER = r"""#!/usr/bin/env bash
echo "helper $*" >>"__CALL_LOG__"
printf 'NEWCODE\n' >"${APP_DIR}/server.js"
rm -f "${APP_DIR}/node_modules/DEP_OK"
printf 'polluted\n' >"${APP_DIR}/data/polluted.txt"
printf '%s\n' "${1:-}" >"${HOME}/.zettelrobbe"
if [[ "${FAKE_HELPER_FAIL:-0}" == "1" ]]; then
  echo "simulated helper failure" >&2
  exit 1
fi
printf 'new-deps\n' >"${APP_DIR}/node_modules/DEP_OK"
exit 0
"""


def extract_update_script(ct_text: str) -> str:
    match = re.search(r"(function update_script\(\) \{.*?\n\})", ct_text, re.S)
    if not match:
        raise AssertionError("update_script() not found in ct/zettelrobbe.sh")
    return match.group(1)


class UpdateScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.root = base / "root"
        self.home = base / "home"
        self.app_dir = self.root / "opt" / "zettelrobbe"
        (self.app_dir / "node_modules").mkdir(parents=True)
        (self.app_dir / "data").mkdir(parents=True)
        (self.root / "run").mkdir(parents=True)
        (self.root / "usr" / "local" / "bin").mkdir(parents=True)
        self.home.mkdir()
        (self.app_dir / "server.js").write_text("OLDCODE\n", encoding="utf-8")
        (self.app_dir / "node_modules" / "DEP_OK").write_text(
            "old-deps\n", encoding="utf-8"
        )
        (self.app_dir / "data" / "db.txt").write_text("orig-data\n", encoding="utf-8")
        self.marker = self.home / ".zettelrobbe"
        self.marker.write_text(f"{OLD_VERSION}\n", encoding="utf-8")
        self.call_log = base / "calls.log"
        self.call_log.touch()
        self.lock_path = self.root / "run" / "zettelrobbe-update.lock"

        helper = self.root / "usr" / "local" / "bin" / "zettelrobbe-update"
        helper.write_text(
            FAKE_HELPER.replace("__CALL_LOG__", str(self.call_log)), encoding="utf-8"
        )
        helper.chmod(0o755)

        harness = (
            HARNESS.replace("__CALL_LOG__", str(self.call_log))
            .replace("__ROOT__", str(self.root))
            .replace("__APP_DIR__", str(self.app_dir))
            .replace("__NEW_VERSION__", NEW_VERSION)
        )
        body = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        body = body.replace("/opt/zettelrobbe", str(self.app_dir))
        body = body.replace(
            "tar -C /opt --exclude", f"tar -C {self.root}/opt --exclude"
        )
        body = body.replace("tar -C /opt -xpf", f"tar -C {self.root}/opt -xpf")
        body = body.replace(
            "/usr/local/bin/zettelrobbe-update",
            str(self.root / "usr/local/bin/zettelrobbe-update"),
        )
        body = body.replace("/run/zettelrobbe-update.lock", str(self.lock_path))
        script = base / "run-update.sh"
        script.write_text(
            "#!/usr/bin/env bash\nset -e\n"
            + harness
            + "\n"
            + body
            + "\nupdate_script\n",
            encoding="utf-8",
        )
        self.script = script

    def run_update(self, env_extra=None):
        env = dict(os.environ)
        env["HOME"] = str(self.home)
        for key in (
            "FAKE_PROBE_FAIL",
            "FAKE_BINDMOUNT",
            "FAKE_HELPER_FAIL",
            "FAKE_CP_FAIL_ON_CALL",
            "FAKE_STOP_FAIL_ON_CALL",
            "FAKE_CURL_RC",
            "FAKE_START_RC",
            "FAKE_ACTIVE_RC",
        ):
            env.pop(key, None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["/bin/bash", str(self.script)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self):
        return self.call_log.read_text(encoding="utf-8")

    def backup_dirs(self):
        return [
            path
            for path in glob.glob(
                str(self.root / "opt" / "zettelrobbe.update-backup-*")
            )
            if not path.endswith("-app.tar")
        ]

    def app_snapshots(self):
        return glob.glob(str(self.root / "opt" / "zettelrobbe.update-backup-*-app.tar"))

    def test_update_installs_probe_release_not_recorded_marker(self):
        result = self.run_update({})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"helper {NEW_VERSION}", self.calls())
        self.assertEqual(
            (self.app_dir / "server.js").read_text(encoding="utf-8"), "NEWCODE\n"
        )
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{NEW_VERSION}\n")
        self.assertEqual(
            (self.app_dir / "data" / "db.txt").read_text(encoding="utf-8"),
            "orig-data\n",
        )
        self.assertEqual(self.backup_dirs(), [])
        self.assertEqual(self.app_snapshots(), [])

    def test_concurrent_update_is_refused_by_lock(self):
        self.lock_path.touch()
        lock_fd = os.open(str(self.lock_path), os.O_RDWR)
        self.addCleanup(os.close, lock_fd)
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        result = self.run_update({})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("already running", result.stderr)
        self.assertNotIn("helper ", self.calls())
        self.assertNotIn("systemctl stop", self.calls())

    def test_helper_failure_rolls_back_application_and_data(self):
        result = self.run_update({"FAKE_HELPER_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            (self.app_dir / "server.js").read_text(encoding="utf-8"), "OLDCODE\n"
        )
        self.assertEqual(
            (self.app_dir / "node_modules" / "DEP_OK").read_text(encoding="utf-8"),
            "old-deps\n",
        )
        self.assertFalse((self.app_dir / "data" / "polluted.txt").exists())
        self.assertEqual(
            (self.app_dir / "data" / "db.txt").read_text(encoding="utf-8"),
            "orig-data\n",
        )
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{OLD_VERSION}\n")
        self.assertIn("systemctl start zettelrobbe", self.calls())
        self.assertEqual(self.backup_dirs(), [])
        self.assertEqual(self.app_snapshots(), [])

    def test_readiness_failure_rolls_back_application_and_data(self):
        result = self.run_update({"FAKE_CURL_RC": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            (self.app_dir / "server.js").read_text(encoding="utf-8"), "OLDCODE\n"
        )
        self.assertEqual(
            (self.app_dir / "node_modules" / "DEP_OK").read_text(encoding="utf-8"),
            "old-deps\n",
        )
        self.assertFalse((self.app_dir / "data" / "polluted.txt").exists())
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{OLD_VERSION}\n")

    def test_failed_stop_in_rollback_leaves_live_files_untouched(self):
        # Stop call 1 (before snapshot) succeeds; the rollback stop
        # (call 2) fails: no restore may run and the snapshot is kept.
        result = self.run_update(
            {"FAKE_HELPER_FAIL": "1", "FAKE_STOP_FAIL_ON_CALL": "2"}
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.app_dir / "data" / "polluted.txt").exists())
        self.assertEqual(
            (self.app_dir / "server.js").read_text(encoding="utf-8"), "NEWCODE\n"
        )
        self.assertEqual(len(self.backup_dirs()), 1)
        self.assertIn("update-backup-", result.stderr)
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{OLD_VERSION}\n")
        self.assertNotIn("systemctl start", self.calls())

    def test_failed_restore_keeps_service_stopped_and_snapshot(self):
        # cp call 1 is the data snapshot; cp call 2 is the rollback
        # restore copy, which fails after the live dir was removed.
        result = self.run_update({"FAKE_HELPER_FAIL": "1", "FAKE_CP_FAIL_ON_CALL": "2"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("snapshot kept", result.stderr)
        self.assertEqual(len(self.backup_dirs()), 1)
        self.assertNotIn("systemctl start", self.calls())

    def test_bindmounted_data_aborts_before_helper_runs(self):
        result = self.run_update({"FAKE_BINDMOUNT": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("does not include", result.stderr)
        self.assertNotIn("helper ", self.calls())
        self.assertEqual(
            (self.app_dir / "server.js").read_text(encoding="utf-8"), "OLDCODE\n"
        )
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{OLD_VERSION}\n")


class InstallHeaderTests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_guest_default_precedes_functions_load(self):
        default_at = self.install.index(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"'
        )
        load_at = self.install.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, load_at)


class LockPlacementTests(unittest.TestCase):
    def test_lock_taken_before_version_probe(self):
        ct = CT_PATH.read_text(encoding="utf-8")
        self.assertLess(
            ct.index("flock -n 9"), ct.index('check_for_gh_release "zettelrobbe"')
        )
        self.assertIn('LOCK_FILE="/run/zettelrobbe-update.lock"', ct)


class SyntaxTests(unittest.TestCase):
    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["/bin/bash", "-n", str(path)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()

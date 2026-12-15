#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #719 (Pulsarr).

1. ct/pulsarr.sh stopped the service, then backed up and downloaded; a
   backup/download failure exited via the core error handler without
   restarting Pulsarr even though the download fails before the helper
   changes /opt/pulsarr. The updater must restart the old service when
   the application tree is unchanged (entrypoint byte-identical), and
   must not start an incomplete deployment without restoring first.
2. fetch_and_deploy_gh_release recorded the new version before
   restore_backup ran, so a restoration failure made the next run
   report "no update" and skip restoration forever. The updater must
   retain the previous version marker until restoration, configuration
   and service startup have all succeeded, keeping the update retryable.
3. install/pulsarr-install.sh created the pulsarr group and then ran
   useradd without -g; with Debian's USERGROUPS_ENAB=yes useradd tries
   to create the group again and exits 9. The user must be assigned to
   the existing group explicitly with -g pulsarr.
4. On a verified pre-deployment download failure (entrypoint unchanged)
   the updater restarted the old service but left the backup manifest in
   place; the next update could then silently restore that stale backup
   over newer data. The backup must be retired before the unaffected
   service restarts, while remaining preserved when deployment or
   restoration is incomplete.
5. That retirement is only safe when the backup was created by this
   attempt. If a manifest already existed before the update (an
   earlier restoration still pending), a download failure must not
   delete it: complete the pending recovery first, or preserve the
   intact backup for the next retry, instead of restarting over
   possibly-incomplete live data.
6. The shared restore_backup() does not check its copies, and the
   conditional (if) call in the pending-restoration branch disables
   errexit/ERR-trap inside it, so a failed copy still deleted the store
   and reported success. The updater now uses a Heretek-owned
   restore_pulsarr_backup() that checks every mkdir/rm/cp explicitly and
   only retires the store after all copies succeed.
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "pulsarr.sh"
INSTALL_PATH = REPO_ROOT / "install" / "pulsarr-install.sh"

PREVIOUS_VERSION = "1.0.0"
NEW_VERSION = "2.0.0"


def extract_update_script(ct_text: str) -> str:
    match = re.search(r"(function update_script\(\) \{.*?\n\})", ct_text, re.S)
    if not match:
        raise AssertionError("update_script() not found in ct/pulsarr.sh")
    return match.group(1)


def extract_restore_helper(ct_text: str) -> str:
    match = re.search(r"(function restore_pulsarr_backup\(\) \{.*?\n\})", ct_text, re.S)
    if not match:
        raise AssertionError("restore_pulsarr_backup() not found in ct/pulsarr.sh")
    return match.group(1)


HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
export ROOT="__ROOT__"
APP="Pulsarr"
HOME="__HOME__"
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO: $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
msg_warn() { echo "WARN: $*" >&2; }
check_for_gh_release() { echo "check_for_gh_release $*" >>"$CALL_LOG"; return 0; }
arch_resolve() { echo x64; }
systemctl() { echo "systemctl $*" >>"$CALL_LOG"; return 0; }
chown() { echo "chown $*" >>"$CALL_LOG"; return 0; }
create_backup() {
  echo "create_backup $*" >>"$CALL_LOG"
  local store="$ROOT/opt/pulsarr.backup"
  mkdir -p "$store"
  touch "$store/.manifest"
  local path
  for path in "$@"; do
    if grep -qxF "$path" "$store/.manifest" 2>/dev/null; then
      continue
    fi
    [[ -e "$path" ]] || continue
    mkdir -p "$store/files$(dirname "$path")"
    cp -a "$path" "$store/files$path"
    echo "$path" >>"$store/.manifest"
  done
}
restore_backup() {
  echo "restore_backup shared-called" >>"$CALL_LOG"
  return 0
}
# The real Heretek-owned helper is extracted from ct/pulsarr.sh and appended
# below; cp is stubbed (FAKE_CP_FAIL) so a copy failure after the live
# destination is removed still exercises the explicit checks.
cp() {
  if [[ "${FAKE_CP_FAIL:-0}" == "1" && "$1" == "-a" && "$2" == *"/pulsarr.backup/files"* ]]; then
    echo "cp $*" >>"$CALL_LOG"
    return 1
  fi
  command cp "$@"
}
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy_gh_release $*" >>"$CALL_LOG"
  local rc="${FAKE_FETCH_RC:-0}"
  if [[ "$rc" == "0" ]]; then
    printf 'new-start\n' >"$ROOT/opt/pulsarr/start.sh"
    printf 'env-example\n' >"$ROOT/opt/pulsarr/.env.example"
    rm -f "$ROOT/opt/pulsarr/.env"
    printf '%s\n' "__NEW_VERSION__" >"$HOME/.pulsarr"
  fi
  if [[ "${FAKE_FETCH_CHANGE_ENTRYPOINT:-0}" == "1" ]]; then
    printf 'new-start\n' >"$ROOT/opt/pulsarr/start.sh"
  fi
  return "$rc"
}
"""


class UpdateScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.root = base / "root"
        self.home = base / "home"
        self.home.mkdir()
        app_dir = self.root / "opt" / "pulsarr"
        (app_dir / "data" / "db").mkdir(parents=True)
        (app_dir / "start.sh").write_text("old-start\n", encoding="utf-8")
        (app_dir / ".env").write_text("orig-env\n", encoding="utf-8")
        (app_dir / ".env.example").write_text("env-example\n", encoding="utf-8")
        (app_dir / "data" / "db" / "pulsarr.sqlite3").write_text(
            "orig-db\n", encoding="utf-8"
        )
        self.marker = self.home / ".pulsarr"
        self.marker.write_text(f"{PREVIOUS_VERSION}\n", encoding="utf-8")
        self.store_manifest = (
            Path(str(self.root / "opt" / "pulsarr.backup")) / ".manifest"
        )
        self.call_log = base / "calls.log"
        self.call_log.touch()
        harness = (
            HARNESS.replace("__CALL_LOG__", str(self.call_log))
            .replace("__ROOT__", str(self.root))
            .replace("__HOME__", str(self.home))
            .replace("__NEW_VERSION__", NEW_VERSION)
        )
        ct_text = CT_PATH.read_text(encoding="utf-8")
        body = extract_update_script(ct_text)
        helper = extract_restore_helper(ct_text)
        helper = helper.replace(
            "/opt/pulsarr.backup", f"{self.root}/opt/pulsarr.backup"
        )
        body = (
            helper + "\n\n" + body.replace("/opt/pulsarr", f"{self.root}/opt/pulsarr")
        )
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
        self.call_log.write_text("", encoding="utf-8")
        env = dict(os.environ)
        env.pop("BACKUP_DIR", None)
        env.pop("FAKE_FETCH_RC", None)
        env.pop("FAKE_RESTORE_FAIL", None)
        env.pop("FAKE_CP_FAIL", None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["/bin/bash", str(self.script)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )

    def calls(self):
        return self.call_log.read_text(encoding="utf-8")

    def test_download_failure_restarts_unchanged_service(self):
        result = self.run_update({"FAKE_FETCH_RC": "250"})
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        calls = self.calls()
        self.assertLess(
            calls.index("systemctl stop pulsarr"),
            calls.index("systemctl start pulsarr"),
        )
        self.assertIn("Restarted the previously installed Pulsarr", result.stdout)
        self.assertEqual(
            self.marker.read_text(encoding="utf-8"), f"{PREVIOUS_VERSION}\n"
        )
        # The tree never changed, so the backup is redundant now: leaving
        # its manifest behind would let a later update restore stale data
        # over newer files. It must be retired before the restart above.
        self.assertFalse(self.store_manifest.exists())

    def _seed_pending_manifest(self):
        # Seed a retained backup manifest (as left by an interrupted
        # restoration) whose snapshot of the live .env/data predates
        # this run, with contents distinguishable from the live files.
        store = self.root / "opt" / "pulsarr.backup"
        store.mkdir(parents=True, exist_ok=True)
        (store / ".manifest").write_text(
            f"{self.root}/opt/pulsarr/data {self.root}/opt/pulsarr/.env\n".replace(
                " ", "\n"
            ),
            encoding="utf-8",
        )
        env_snap = Path(str(store / "files") + str(self.root / "opt/pulsarr"))
        env_snap.mkdir(parents=True, exist_ok=True)
        (env_snap / ".env").write_text("pending-env\n", encoding="utf-8")
        db_snap = Path(str(store / "files") + str(self.root / "opt/pulsarr/data/db"))
        db_snap.mkdir(parents=True, exist_ok=True)
        (db_snap / "pulsarr.sqlite3").write_text("pending-db\n", encoding="utf-8")
        return store

    def test_download_failure_with_pending_restoration_recovers_first(self):
        # A manifest retained by an earlier interrupted restoration
        # means the backup is still the recovery copy: even when this
        # run's download fails before any deployment, the pending
        # restoration must be completed (not the backup deleted and the
        # service restarted with possibly incomplete live data).
        store = self._seed_pending_manifest()
        app_dir = self.root / "opt" / "pulsarr"
        (app_dir / ".env").write_text("partial-env\n", encoding="utf-8")
        (app_dir / "data" / "db" / "pulsarr.sqlite3").write_text(
            "partial-db\n", encoding="utf-8"
        )
        result = self.run_update({"FAKE_FETCH_RC": "250"})
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        self.assertIn("Restored data", result.stdout)
        self.assertNotIn("shared-called", self.calls())
        self.assertNotIn("systemctl start pulsarr", self.calls())
        self.assertEqual(
            (app_dir / ".env").read_text(encoding="utf-8"), "pending-env\n"
        )
        self.assertEqual(
            (app_dir / "data" / "db" / "pulsarr.sqlite3").read_text(encoding="utf-8"),
            "pending-db\n",
        )
        self.assertIn("Completed the pending", result.stdout)
        # Successful restore consumed the store.
        self.assertFalse(self.store_manifest.exists())

    def test_download_failure_pending_restore_failure_retains_backup(self):
        # If completing the pending restoration also fails, the backup
        # must be retained (not deleted) and the service left stopped.
        store = self._seed_pending_manifest()
        app_dir = self.root / "opt" / "pulsarr"
        result = self.run_update({"FAKE_FETCH_RC": "250", "FAKE_CP_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.store_manifest.is_file())
        self.assertNotIn("systemctl start pulsarr", self.calls())
        self.assertIn("could not be completed", result.stderr)
        self.assertIn("preserved at", result.stderr)

    def test_failed_restore_copy_preserves_backup(self):
        # Regression for the conditional-call errexit/ERR-trap disable:
        # the helper removes the live destination, then the copy fails.
        # The backup must be retained (not deleted) and the update must
        # not report success.
        result = self.run_update({"FAKE_CP_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.store_manifest.is_file())
        self.assertIn("Restoration of", result.stderr)
        self.assertIn("backup preserved at", result.stderr)
        self.assertNotIn("shared-called", self.calls())

    def test_incomplete_deployment_preserves_backup_for_recovery(self):
        result = self.run_update(
            {
                "FAKE_FETCH_RC": "252",
                "FAKE_FETCH_CHANGE_ENTRYPOINT": "1",
                "FAKE_CP_FAIL": "1",
            }
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.store_manifest.is_file())

    def test_changed_tree_is_restored_not_started(self):
        result = self.run_update(
            {"FAKE_FETCH_RC": "252", "FAKE_FETCH_CHANGE_ENTRYPOINT": "1"}
        )
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        calls = self.calls()
        self.assertNotIn("systemctl start pulsarr", calls)
        self.assertIn("Restored data", result.stdout)
        self.assertNotIn("shared-called", calls)
        self.assertIn("were restored but the service was not started", result.stderr)
        self.assertEqual(
            self.marker.read_text(encoding="utf-8"), f"{PREVIOUS_VERSION}\n"
        )

    def test_restore_failure_keeps_previous_version_marker(self):
        result = self.run_update({"FAKE_CP_FAIL": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            self.marker.read_text(encoding="utf-8"), f"{PREVIOUS_VERSION}\n"
        )
        self.assertTrue(self.store_manifest.is_file())

    def test_retry_after_restore_failure_completes_update(self):
        first = self.run_update({"FAKE_CP_FAIL": "1"})
        self.assertNotEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertTrue(self.store_manifest.is_file())

        second = self.run_update({})
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{NEW_VERSION}\n")
        app_dir = self.root / "opt" / "pulsarr"
        self.assertEqual((app_dir / ".env").read_text(encoding="utf-8"), "orig-env\n")
        self.assertEqual(
            (app_dir / "data" / "db" / "pulsarr.sqlite3").read_text(encoding="utf-8"),
            "orig-db\n",
        )

    def test_happy_path_records_new_version(self):
        result = self.run_update({})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.marker.read_text(encoding="utf-8"), f"{NEW_VERSION}\n")
        self.assertIn("Updated successfully!", result.stdout)


class InstallScriptTests(unittest.TestCase):
    def test_useradd_assigns_existing_group_explicitly(self):
        text = INSTALL_PATH.read_text(encoding="utf-8")
        match = re.search(r"useradd[^\n]*\bpulsarr\b[^\n]*", text)
        self.assertIsNotNone(match)
        self.assertIn("-g pulsarr", match.group(0))


if __name__ == "__main__":
    unittest.main()

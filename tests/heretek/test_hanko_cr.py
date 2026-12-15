#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #714 (Hanko).

1. ct/hanko.sh stopped the service before downloading the release, so a
   download failure left Hanko stopped with the error handler exiting
   before the start line. The updater must snapshot the config before
   stopping, and restart the unchanged installation when deployment fails.
2. A backup store retained after a failed download made the next retry
   skip the snapshot (core create_backup is idempotent per path), so
   restore_backup overwrote post-failure config edits with stale bytes.
   When the live config is still intact the retained store is discarded;
   when deployment removed it, the store is the recovery copy and stays.
3. install/hanko-install.sh wrote the DB password and HANKO_SECRET_KEY
   into config.yaml under the inherited umask and only chmod-ed 0600
   afterwards, exposing the secrets during install under umask 022.
   The file must be created mode 0600 before any secret is written.
4. Hanko reads CORS from the top-level TenantConfig `cors` key
   (backend/config/config.go in backend/v3.2.2); ServerSettings has only
   `address`, so the nested server.public.cors block configured nothing.
   The installer and catalog note must use top-level `cors.allow_origins`.
5. A deployment that removed config.yaml and then failed retained its
   backup but never restored it: the next invocation died at the
   installation guard before reaching restore_backup, so retrying the
   update could not recover the stopped service. A validated retained
   store must be reachable past the guard, restored before any fresh
   snapshot, and redeploy the binary when it is missing too.
6. Recovery consumed the retained backup before the destructive
   CLEAN_INSTALL redeployment, which wipes /opt/hanko - so a restored
   configuration was deleted again, and a download failure before the
   wipe left a restored config with the store already gone. Recovery
   must keep the backup through deployment and restore it before
   migration, preserving it when deployment fails.
7. restore_backup called inside `if !` runs with errexit disabled, so
   a failed copy still deleted the store and reported success. The
   recovery path must use a checked restore that stops on copy
   failure and retains the store.
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "hanko.sh"
INSTALL_PATH = REPO_ROOT / "install" / "hanko-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "hanko.json"


FAKE_BINARY = """#!/bin/sh
echo "hanko-binary $*" >>"$CALL_LOG"
config=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--config" ]; then config="$a"; fi
  prev="$a"
done
if [ -n "$config" ]; then
  if [ ! -f "$config" ]; then echo "missing config: $config" >&2; exit 1; fi
  cat "$config" >/dev/null || exit 1
fi
exit "${FAKE_MIGRATE_RC:-0}"
"""


def extract_update_script(ct_text: str) -> str:
    start = ct_text.index("function update_script()")
    brace = ct_text.index("{", start)
    depth = 0
    for i in range(brace, len(ct_text)):
        if ct_text[i] == "{":
            depth += 1
        elif ct_text[i] == "}":
            depth -= 1
            if depth == 0:
                return ct_text[start : i + 1]
    raise AssertionError("update_script() not found in ct/hanko.sh")


HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
export ROOT="__ROOT__"
APP="Hanko"
HOME="__ROOT__"
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO: $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
check_for_gh_release() { echo "check_for_gh_release $*" >>"$CALL_LOG"; return 0; }
arch_resolve() { echo x86_64; }
systemctl() {
  echo "systemctl $*" >>"$CALL_LOG"
  if [[ "${1:-}" == "start" && "${FAKE_SYSTEMCTL_FAIL:-0}" == "1" ]]; then
    return 1
  fi
  return 0
}
create_backup() {
  echo "create_backup $*" >>"$CALL_LOG"
  local store="$ROOT/opt/hanko.backup"
  mkdir -p "$store"
  touch "$store/.manifest"
  if grep -qxF "$1" "$store/.manifest" 2>/dev/null; then
    echo "create_backup SKIPPED $1" >>"$CALL_LOG"
    return 0
  fi
  mkdir -p "$store/files$(dirname "$1")"
  cp -a "$1" "$store/files$1"
  echo "$1" >>"$store/.manifest"
}
restore_backup() {
  echo "restore_backup" >>"$CALL_LOG"
  local store="$ROOT/opt/hanko.backup"
  local path src
  while IFS= read -r path; do
    src="$store/files$path"
    [[ -e "$src" ]] || continue
    mkdir -p "$(dirname "$path")"
    cp -a "$src" "$path"
  done <"$store/.manifest"
  rm -rf "$store"
}
# NOTE: no restore_checked stub - ct/hanko.sh defines the checked restore
# itself inside update_script(), and the tests exercise that real routine
# (its ordering is proven via the wipe-stub + config-rejecting migration).
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy_gh_release $*" >>"$CALL_LOG"
  local rc="${FAKE_FETCH_RC:-0}"
  if [[ "$rc" == "0" ]]; then
    # Mirror the real helper: CLEAN_INSTALL=1 wipes the target contents
    # before placing the payload, so anything restored into /opt/hanko
    # before deployment is gone afterwards. A successful deployment
    # always places the binary.
    if [[ "${CLEAN_INSTALL:-0}" == "1" ]]; then
      find "$ROOT/opt/hanko" -mindepth 1 -delete
    fi
    mkdir -p "$ROOT/opt/hanko"
    cat >"$ROOT/opt/hanko/hanko" <<'FAKEBIN'
#!/bin/sh
echo "hanko-binary $*" >>"$CALL_LOG"
config=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--config" ]; then config="$a"; fi
  prev="$a"
done
if [ -n "$config" ]; then
  if [ ! -f "$config" ]; then echo "missing config: $config" >&2; exit 1; fi
  cat "$config" >/dev/null || exit 1
fi
exit "${FAKE_MIGRATE_RC:-0}"
FAKEBIN
    chmod 755 "$ROOT/opt/hanko/hanko"
  fi
  if [[ "${FAKE_FETCH_WIPE_CONFIG:-0}" == "1" ]]; then
    rm -f "$ROOT/opt/hanko/config/config.yaml"
  fi
  return "$rc"
}
"""


class UpdateScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "root"
        self.config = self.root / "opt" / "hanko" / "config" / "config.yaml"
        self.config.parent.mkdir(parents=True)
        self.config.write_text("live-config\n", encoding="utf-8")
        binary = self.root / "opt" / "hanko" / "hanko"
        binary.write_text(FAKE_BINARY, encoding="utf-8")
        binary.chmod(0o755)
        self.call_log = Path(self.tmp.name) / "calls.log"
        self.call_log.touch()
        harness = HARNESS.replace("__CALL_LOG__", str(self.call_log)).replace(
            "__ROOT__", str(self.root)
        )
        body = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        body = body.replace("/opt/hanko", f"{self.root}/opt/hanko")
        script = Path(self.tmp.name) / "run-update.sh"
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
        env.pop("BACKUP_DIR", None)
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
        self.assertIn("systemctl stop hanko", calls)
        self.assertLess(
            calls.index("systemctl stop hanko"), calls.index("systemctl start hanko")
        )
        self.assertIn("Restarted the previously installed Hanko", result.stdout)

    def test_backup_is_taken_before_service_stop(self):
        result = self.run_update({"FAKE_FETCH_RC": "250"})
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        calls = self.calls()
        self.assertLess(
            calls.index("create_backup"), calls.index("systemctl stop hanko")
        )

    def test_incomplete_deployment_is_not_restarted(self):
        result = self.run_update(
            {"FAKE_FETCH_RC": "252", "FAKE_FETCH_WIPE_CONFIG": "1"}
        )
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        self.assertNotIn("systemctl start hanko", self.calls())
        self.assertIn("deployment is incomplete", result.stderr)

    def test_stale_retained_backup_does_not_overwrite_newer_config(self):
        store = self.root / "opt" / "hanko.backup"
        snapshot_dir = Path(str(store / "files") + str(self.root / "opt/hanko/config"))
        snapshot_dir.mkdir(parents=True)
        (store / ".manifest").write_text(
            f"{self.root}/opt/hanko/config/config.yaml\n", encoding="utf-8"
        )
        (snapshot_dir / "config.yaml").write_text("stale-config\n", encoding="utf-8")
        # The operator edited the live config after the failed attempt.
        self.config.write_text("edited-after-failure\n", encoding="utf-8")
        result = self.run_update({"FAKE_FETCH_RC": "0"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            self.config.read_text(encoding="utf-8"), "edited-after-failure\n"
        )

    def _seed_retained_store(self, snapshot_text="retained-config\n"):
        store = self.root / "opt" / "hanko.backup"
        snapshot_dir = Path(str(store / "files") + str(self.root / "opt/hanko/config"))
        snapshot_dir.mkdir(parents=True)
        (store / ".manifest").write_text(
            f"{self.root}/opt/hanko/config/config.yaml\n", encoding="utf-8"
        )
        (snapshot_dir / "config.yaml").write_text(snapshot_text, encoding="utf-8")
        return store

    def test_interrupted_deployment_recovers_on_next_attempt(self):
        # Deployment removed the live config and failed; the retained
        # store is the only copy. The retry must restore it (before any
        # fresh snapshot) and start the service. The binary still exists
        # here, so no redeployment happens and the restore happens
        # straight away.
        self._seed_retained_store()
        self.config.unlink()
        result = self.run_update({"FAKE_FETCH_RC": "0"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.config.read_text(encoding="utf-8"), "retained-config\n")
        calls = self.calls()
        self.assertIn("systemctl start hanko", calls)
        self.assertNotIn("create_backup", calls)
        self.assertIn("Restored Hanko configuration", result.stdout)

    def test_recovery_copy_failure_retains_store(self):
        # The destination directory is replaced by a regular file so the
        # checked restore's mkdir/cp fails. The retained store must
        # survive (not be deleted as if the restore succeeded) and the
        # updater must report the failure instead of success.
        store = self._seed_retained_store()
        self.config.unlink()
        self.config.parent.rmdir()
        self.config.parent.write_text("blocker\n", encoding="utf-8")
        result = self.run_update(
            {"FAKE_FETCH_RC": "0", "FAKE_FETCH_RECREATE_BINARY": "1"}
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((store / ".manifest").is_file())
        self.assertIn("could not be restored", result.stderr)
        self.assertNotIn("Restored Hanko configuration", result.stdout)

    def test_recovery_deploy_failure_preserves_retained_backup(self):
        # The redeploy download fails before the wipe: the retained store
        # (and a later retry) must remain available, with Hanko stopped
        # rather than reported recovered with no binary.
        store = self._seed_retained_store()
        self.config.unlink()
        (self.root / "opt" / "hanko" / "hanko").unlink()
        result = self.run_update(
            {"FAKE_FETCH_RC": "250", "FAKE_FETCH_RECREATE_BINARY": "1"}
        )
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        self.assertTrue((store / ".manifest").is_file())
        self.assertIn("will be restored on retry", result.stderr)
        self.assertNotIn("systemctl start hanko", self.calls())

    def test_recovery_redeploys_missing_binary(self):
        # The interrupted deployment removed the binary as well; recovery
        # redeploys it (CLEAN_INSTALL wipes /opt/hanko, so the retained
        # config must be restored after deployment, before migration)
        # and migrates before starting. The fake migration fails if the
        # --config file is missing, so a restore-before-deploy regression
        # fails here instead of silently passing.
        self._seed_retained_store()
        self.config.unlink()
        (self.root / "opt" / "hanko" / "hanko").unlink()
        result = self.run_update({"FAKE_FETCH_RECREATE_BINARY": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.config.read_text(encoding="utf-8"), "retained-config\n")
        calls = self.calls()
        self.assertIn("fetch_and_deploy_gh_release", calls)
        # The wipe stub deleted anything under /opt/hanko during deploy;
        # the migration (which rejects a missing --config) only passes
        # if the config was restored after deployment.
        migrate_at = calls.index("hanko-binary migrate")
        self.assertLess(calls.index("fetch_and_deploy_gh_release"), migrate_at)
        self.assertLess(migrate_at, calls.index("systemctl start hanko"))
        self.assertTrue((self.root / "opt" / "hanko" / "hanko").exists())

    def test_missing_config_without_valid_store_is_not_recovered(self):
        before = self.root / "opt" / "hanko.backup"
        self.config.unlink()
        result = self.run_update({"FAKE_FETCH_RC": "0"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("No Hanko Installation Found!", result.stderr)
        self.assertFalse(before.exists())
        self.assertFalse(self.config.exists())
        self.assertNotIn("restore_backup", self.calls())

    def test_missing_binary_without_config_is_not_an_installation(self):
        (self.root / "opt" / "hanko" / "hanko").unlink()
        result = self.run_update({"FAKE_FETCH_RC": "0"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("No Hanko Installation Found!", result.stderr)
        self.assertNotIn("restore_backup", self.calls())

    def test_migration_failure_restarts_service(self):
        result = self.run_update({"FAKE_MIGRATE_RC": "1"})
        self.assertEqual(result.returncode, 250, result.stdout + result.stderr)
        self.assertIn("systemctl start hanko", self.calls())
        self.assertIn("Database migration failed", result.stderr)


class InstallScriptTests(unittest.TestCase):
    def setUp(self):
        self.text = INSTALL_PATH.read_text(encoding="utf-8")

    def test_config_created_mode_600_before_secrets_written(self):
        create_at = self.text.index(
            "install -m 600 /dev/null /opt/hanko/config/config.yaml"
        )
        write_at = self.text.index("cat <<EOF >/opt/hanko/config/config.yaml")
        self.assertLess(create_at, write_at)

    def test_cors_is_top_level_not_under_server_public(self):
        match = re.search(
            r"cat <<EOF >/opt/hanko/config/config\.yaml\n(.*?)\nEOF", self.text, re.S
        )
        self.assertIsNotNone(match)
        body = match.group(1)
        self.assertRegex(body, r"(?m)^cors:\n  allow_origins:")
        public_block = body[body.index("  public:") : body.index("  admin:")]
        self.assertNotIn("cors", public_block)

    def test_catalog_note_uses_top_level_cors_path(self):
        import json

        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(note["text"] for note in data["notes"])
        self.assertIn("cors.allow_origins", notes)
        self.assertNotIn("server.public.cors", notes)


if __name__ == "__main__":
    unittest.main()

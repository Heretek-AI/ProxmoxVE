#!/usr/bin/env python3
"""Regression tests for the Blinko installer (PR #693 review).

Covers CodeRabbit threads on ``ct/blinko.sh`` and
``install/blinko-install.sh``:

* A failed Node setup / Bun install during update preparation must
  leave the working Blinko service running and must not leave any
  backup snapshot behind (preparation happens before ``systemctl
  stop``). The mutable-data snapshot is captured only after the stop
  into a per-attempt store, so uploads accepted during preparation
  survive the update; a failure after the stop (backup, fetch, build,
  migrations) must restore the previous version marker and old runtime
  and attempt to restart the previous service.
* ``fetch_and_deploy_gh_release`` writes the ``~/.blinko`` version marker
  before the rebuild/migrations run; the previous marker must be
  preserved until the update completes (likewise on fresh install, where
  the marker must not be recorded until migrations succeed).
* ``install/blinko-install.sh`` must create ``/opt/blinko/.env`` (which
  holds secrets) under a restrictive umask, not merely ``chmod 600``
  after writing it world-readable under umask 022.
* A restore copy failure must keep the snapshot: the shared
  ``restore_backup`` helper removes each destination, ignores the
  ``cp`` result, deletes the store, and returns 0, so a failed copy
  leaves a partial live path with no snapshot to recover from. The
  updater's checked local restore returns nonzero on any failed copy
  and deletes the store only after every copy succeeds.

The functional tests extract ``update_script`` from ``ct/blinko.sh``,
redirect paths into a temp dir, stub the core helpers, and drive the
real function. Requires: bash.
"""

from __future__ import annotations

import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "blinko.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "blinko-install.sh"

HARNESS_TEMPLATE = """\
#!/usr/bin/env bash
set -o pipefail
APP="Blinko"
STD=""
msg_info() { :; }
msg_ok() { :; }
msg_error() { echo "ERROR: $*" >&2; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
systemctl() { echo "systemctl $*" >> "$LOG"; return 0; }
cp() {
  # Fail only copies restoring INTO the live /opt/blinko tree (the
  # snapshot copies into the backup store pass through).
  if [[ "${STUB_RESTORE_CP_FAIL:-0}" == "1" ]]; then
    local dest="${@: -1}"
    case "$dest" in
      "__OPT_BLINKO__"/*) return 1 ;;
    esac
  fi
  command cp "$@"
}
create_backup() {
  echo "create_backup $*" >> "$LOG"
  # Mirror the real helper: on failure it exits the script itself, and
  # paths already recorded in the store manifest are skipped.
  if [[ "${STUB_BACKUP_FAIL:-0}" == "1" ]]; then exit 1; fi
  local store="${BACKUP_DIR:-__BACKUP_DEFAULT__}" manifest dest path
  mkdir -p "$store" || exit 1
  manifest="$store/.manifest"
  touch "$manifest" || exit 1
  for path in "$@"; do
    path="${path%/}"
    grep -qxF "$path" "$manifest" 2>/dev/null && continue
    [[ -e "$path" ]] || continue
    dest="${store}/files${path}"
    mkdir -p "$(dirname "$dest")" || exit 1
    cp -a "$path" "$dest" || exit 1
    echo "$path" >> "$manifest"
  done
}
restore_backup() {
  echo "restore_backup" >> "$LOG"
  # Mirror the real helper: copy every manifest path back, delete the store.
  local store="${BACKUP_DIR:-__BACKUP_DEFAULT__}" manifest path src
  manifest="$store/.manifest"
  [[ -f "$manifest" ]] || return 0
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    src="${store}/files${path}"
    [[ -e "$src" ]] || continue
    mkdir -p "$(dirname "$path")"
    rm -rf "$path"
    cp -a "$src" "$path"
  done < "$manifest"
  rm -rf "$store"
}
setup_nodejs() {
  echo "setup_nodejs" >> "$LOG"
  if [[ "${STUB_NODE_FAIL:-0}" == "1" ]]; then return 1; fi
  # Simulate an upload accepted while preparation runs and the service
  # is still up.
  if [[ "${STUB_UPLOAD_DURING_PREP:-0}" == "1" ]]; then
    echo "uploaded-during-prep" > "__OPT_BLINKO__/.blinko/upload.txt"
  fi
  return 0
}
check_for_gh_release() { CHECK_UPDATE_RELEASE="2.0.0"; return 0; }
curl() {
  echo "curl $*" >> "$LOG"
  if [[ "${STUB_CURL_FAIL:-0}" == "1" ]]; then return 22; fi
  return 0
}
fetch_and_deploy_gh_release() {
  echo "fetch_and_deploy $*" >> "$LOG"
  if [[ "${STUB_FETCH_FAIL:-0}" == "1" ]]; then return 22; fi
  # Mirror the real helper: it records the new version before returning.
  echo "2.0.0" > "$HOME/.blinko"
  local target="__OPT_BLINKO__"
  # Simulate a CLEAN_INSTALL wipe that does not preserve .env/.blinko.
  if [[ "${STUB_FETCH_WIPES_DATA:-0}" == "1" ]]; then
    rm -rf "$target/.blinko" "$target/.env"
  fi
  mkdir -p "$target/dist" "$target/server" "$target/prisma" "$target/node_modules/.prisma/client"
  echo "new-dist" > "$target/dist/index.html"
  echo "lute" > "$target/server/lute.min.js"
  echo "schema" > "$target/prisma/schema.prisma"
  echo "client" > "$target/node_modules/.prisma/client/index.js"
  return 0
}
bun() {
  echo "bun $*" >> "$LOG"
  if [[ "$*" == *"build:web"* && "${STUB_BUILD_FAIL:-0}" == "1" ]]; then return 1; fi
  return 0
}
bunx() { echo "bunx $*" >> "$LOG"; return 0; }
npm() { echo "npm $*" >> "$LOG"; return 0; }
npx() {
  echo "npx $*" >> "$LOG"
  if [[ "$*" == *"migrate"* && "${STUB_MIGRATE_FAIL:-0}" == "1" ]]; then return 1; fi
  return 0
}
node() { echo "node $*" >> "$LOG"; return 0; }
__UPDATE_SCRIPT__
( update_script )
echo "exit:$?" >> "$LOG"
"""


def _extract_update_script(source: str) -> str:
    lines = source.splitlines(keepends=True)
    start = next(
        i for i, line in enumerate(lines) if line.startswith("function update_script()")
    )
    end = next(i for i in range(start + 1, len(lines)) if lines[i].rstrip() == "}")
    return "".join(lines[start : end + 1])


class BlinkoUpdateFlowTest(unittest.TestCase):
    """Drive the real update_script with stubbed core helpers."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="blinko-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

        self.opt_dir = self.tmp / "opt" / "blinko"
        (self.opt_dir / ".blinko").mkdir(parents=True)
        (self.opt_dir / ".env").write_text("FOO=bar\n", encoding="utf-8")

        self.runtime_dir = self.tmp / "opt" / "blinko-runtime"
        (self.runtime_dir / "server").mkdir(parents=True)
        (self.runtime_dir / "server" / "index.js").write_text(
            "old-runtime-index\n", encoding="utf-8"
        )

        self.home = self.tmp / "home"
        self.home.mkdir()
        (self.home / ".blinko").write_text("1.0.0\n", encoding="utf-8")

        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.log = self.tmp / "calls.log"

        source = CT_SCRIPT.read_text(encoding="utf-8")
        update_script = _extract_update_script(source)
        update_script = update_script.replace(
            "/opt/blinko", str(self.tmp / "opt" / "blinko")
        )
        update_script = update_script.replace("/root/.bun", str(self.home / ".bun"))
        update_script = update_script.replace(
            "/usr/local/bin/bunx", str(self.bin_dir / "bunx")
        )
        update_script = update_script.replace(
            "/usr/local/bin/bun", str(self.bin_dir / "bun")
        )
        harness = (
            HARNESS_TEMPLATE.replace("__OPT_BLINKO__", str(self.opt_dir))
            .replace("__BACKUP_DEFAULT__", str(self.tmp / "opt" / "blinko.backup"))
            .replace("__UPDATE_SCRIPT__", update_script)
        )
        self.harness = self.tmp / "harness.sh"
        self.harness.write_text(harness, encoding="utf-8")

    def _run_update(self, **stub_env: str) -> tuple[int, list[str]]:
        env = dict(os.environ)
        env.update({"HOME": str(self.home), "LOG": str(self.log)})
        env.update(stub_env)
        proc = subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
            check=False,
        )
        lines = (
            self.log.read_text(encoding="utf-8").splitlines()
            if self.log.exists()
            else []
        )
        exit_lines = [line for line in lines if line.startswith("exit:")]
        rc = int(exit_lines[-1].split(":", 1)[1]) if exit_lines else proc.returncode
        return rc, lines

    def _marker(self) -> str:
        marker = self.home / ".blinko"
        return marker.read_text(encoding="utf-8") if marker.exists() else ""

    def _runtime_index(self) -> str:
        index = self.runtime_dir / "server" / "index.js"
        return index.read_text(encoding="utf-8") if index.exists() else ""

    def _assert_prep_failure(self, **stub_env: str) -> None:
        rc, lines = self._run_update(**stub_env)
        self.assertNotEqual(rc, 0, f"env={stub_env} log={lines}")
        self.assertNotIn("systemctl stop blinko", lines)
        self.assertNotIn("systemctl start blinko", lines)
        self.assertEqual(self._marker(), "1.0.0\n")
        self.assertEqual(self._runtime_index(), "old-runtime-index\n")

    def _assert_post_stop_failure_restores(self, **stub_env: str) -> None:
        rc, lines = self._run_update(**stub_env)
        self.assertNotEqual(rc, 0, f"env={stub_env} log={lines}")
        self.assertIn("systemctl stop blinko", lines)
        # Previous service restart is attempted (marker + old runtime back).
        self.assertLess(
            lines.index("systemctl stop blinko"), lines.index("systemctl start blinko")
        )
        self.assertEqual(self._marker(), "1.0.0\n")
        self.assertEqual(self._runtime_index(), "old-runtime-index\n")
        self.assertFalse((self.tmp / "opt" / "blinko-runtime.old").exists())

    def test_backup_failure_after_stop_restarts_previous_service(self) -> None:
        # The mutable-data snapshot is taken only after the stop, so a
        # backup failure is a post-stop failure: the partial attempt
        # store is retired, the previous marker is restored, and the
        # previous service is restarted.
        self._assert_post_stop_failure_restores(STUB_BACKUP_FAIL="1")

    def test_node_setup_failure_leaves_service_running(self) -> None:
        self._assert_prep_failure(STUB_NODE_FAIL="1")
        # Preparation must not create any backup snapshot at all: a
        # snapshot taken while the service is still accepting uploads
        # would be stale by the time it is restored.
        _, lines = self._run_update(STUB_NODE_FAIL="1")
        self.assertFalse(
            any(line.startswith("create_backup") for line in lines),
            f"prep failure must not leave a backup snapshot behind: {lines}",
        )

    def test_fetch_failure_after_stop_restores_previous_service(self) -> None:
        self._assert_post_stop_failure_restores(STUB_FETCH_FAIL="1")

    def test_build_failure_restores_marker_and_runtime(self) -> None:
        self._assert_post_stop_failure_restores(STUB_BUILD_FAIL="1")

    def test_migration_failure_restores_marker_and_runtime(self) -> None:
        self._assert_post_stop_failure_restores(STUB_MIGRATE_FAIL="1")

    def test_upload_accepted_during_preparation_survives_update(self) -> None:
        # An upload accepted while preparation runs (service still up)
        # must survive the update even when the fetch wipes
        # .env/.blinko: the snapshot restored after the fetch is taken
        # after the stop, so it includes the upload. A backup taken
        # during preparation would restore over it and lose the upload.
        (self.opt_dir / ".blinko" / "existing.txt").write_text(
            "existing\n", encoding="utf-8"
        )
        rc, lines = self._run_update(
            STUB_UPLOAD_DURING_PREP="1", STUB_FETCH_WIPES_DATA="1"
        )
        self.assertEqual(rc, 0, f"log={lines}")
        data_dir = self.opt_dir / ".blinko"
        self.assertEqual(
            (data_dir / "upload.txt").read_text(encoding="utf-8"),
            "uploaded-during-prep\n",
        )
        self.assertEqual(
            (data_dir / "existing.txt").read_text(encoding="utf-8"), "existing\n"
        )
        self.assertEqual(
            (self.opt_dir / ".env").read_text(encoding="utf-8"), "FOO=bar\n"
        )

    def test_failed_restore_copy_keeps_snapshot(self) -> None:
        # Every restore copy into the live tree fails. The shared
        # restore_backup ignores cp errors, deletes the store and
        # returns 0, so the update would proceed with snapshot data
        # lost and nothing left to recover from. The checked local
        # restore must fail the update and keep the snapshot intact.
        rc, lines = self._run_update(STUB_RESTORE_CP_FAIL="1")
        self.assertNotEqual(rc, 0, f"failed restore must fail the update: {lines}")
        stores = list((self.tmp / "opt").glob("blinko.update-backup-*"))
        self.assertTrue(stores, f"snapshot store must be kept: {lines}")
        snapshot_env = stores[0] / "files" / str(self.opt_dir).lstrip("/") / ".env"
        self.assertEqual(snapshot_env.read_text(encoding="utf-8"), "FOO=bar\n")
        # Previous version marker restored; restart attempted.
        self.assertEqual(self._marker(), "1.0.0\n")
        self.assertIn("systemctl start blinko", lines)

    def test_successful_update_records_version_after_migrations(self) -> None:
        rc, lines = self._run_update()
        self.assertEqual(rc, 0, f"log={lines}")
        fetch_at = next(
            i for i, line in enumerate(lines) if line.startswith("fetch_and_deploy")
        )
        backup_at = next(
            i for i, line in enumerate(lines) if line.startswith("create_backup")
        )
        # The snapshot must be captured after the stop (quiescent data)
        # and before the fetch wipes/restores the runtime tree.
        self.assertLess(lines.index("systemctl stop blinko"), backup_at)
        self.assertLess(backup_at, fetch_at)
        self.assertLess(
            lines.index("systemctl stop blinko"), lines.index("systemctl start blinko")
        )
        self.assertEqual(self._marker(), "2.0.0\n")
        self.assertEqual(
            (self.runtime_dir / "server" / "index.html").read_text(encoding="utf-8"),
            "new-dist\n",
        )
        self.assertFalse((self.tmp / "opt" / "blinko-runtime.old").exists())


class BlinkoInstallEnvTest(unittest.TestCase):
    """The .env holding secrets must be created under a restrictive umask."""

    def setUp(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="blinko-env-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.opt_dir = self.tmp / "opt" / "blinko"
        self.opt_dir.mkdir(parents=True)
        lines = INSTALL_SCRIPT.read_text(encoding="utf-8").splitlines(keepends=True)
        start = next(
            i
            for i, line in enumerate(lines)
            if line.startswith("mkdir -p /opt/blinko/.blinko")
        )
        end = next(
            i
            for i, line in enumerate(lines)
            if line.startswith("chmod 600 /opt/blinko/.env")
        )
        snippet = "".join(lines[start : end + 1]).replace(
            "/opt/blinko", str(self.opt_dir)
        )
        harness = (
            "#!/usr/bin/env bash\n"
            "umask 022\n"
            "msg_ok() { :; }\n"
            'APP="Blinko"\n'
            'NEXTAUTH_SECRET_VALUE="testsecret"\n'
            'LOCAL_IP="192.0.2.10"\n'
            'PG_DB_USER="blinko"\n'
            'PG_DB_PASS="dbpass"\n'
            'PG_DB_NAME="blinko"\n' + snippet
        )
        self.harness = self.tmp / "env.sh"
        self.harness.write_text(harness, encoding="utf-8")
        self.snippet = snippet

    def test_env_created_under_restrictive_umask(self) -> None:
        # Static guard for the race window: the heredoc write itself must
        # run inside a subshell with umask 077 (chmod afterwards is not
        # enough under a permissive inherited umask).
        self.assertIn("umask 077", self.snippet)
        self.assertLess(
            self.snippet.index("umask 077"), self.snippet.index("cat <<EOF")
        )
        proc = subprocess.run(
            ["bash", str(self.harness)],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        env_file = self.opt_dir / ".env"
        self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
        content = env_file.read_text(encoding="utf-8")
        self.assertIn("NEXTAUTH_SECRET=testsecret", content)
        self.assertIn("DATABASE_URL=postgresql://blinko:dbpass@", content)


class BlinkoInstallMarkerTest(unittest.TestCase):
    def test_install_defers_version_marker_until_migrations(self) -> None:
        source = INSTALL_SCRIPT.read_text(encoding="utf-8")
        fetch_at = source.index("fetch_and_deploy_gh_release")
        # The marker written by fetch must be dropped right after the
        # fetch and only recorded again after migrations succeed.
        drop_at = source.index('rm -f "$BLINKO_VERSION_FILE"')
        migrate_at = source.index('msg_ok "Ran Migrations"')
        record_at = source.index(
            'printf \'%s\\n\' "$BLINKO_NEW_VERSION" >"$BLINKO_VERSION_FILE"'
        )
        self.assertLess(fetch_at, drop_at)
        self.assertLess(drop_at, migrate_at)
        self.assertLess(migrate_at, record_at)

    def test_scripts_pass_bash_syntax_check(self) -> None:
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            proc = subprocess.run(
                ["bash", "-n", str(script)], capture_output=True, text=True, check=False
            )
            self.assertEqual(proc.returncode, 0, f"{script}: {proc.stderr}")


if __name__ == "__main__":
    unittest.main()

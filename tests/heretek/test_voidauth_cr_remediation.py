#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #801 (VoidAuth).

1. ct/voidauth.sh stopped the service before `npm ci` / `server:build`,
   which destructively remove node_modules/dist. A failed build left
   the EXIT handler restarting a service with no runnable build.
   Fix: preserve dist/node_modules (+ frontend) before the destructive
   steps and restore them in the EXIT handler on failure.
2. The env restore used a bare `cp` to the target, truncating it
   before writing; a failed write left a partial env (losing
   STORAGE_KEY) and marked the backup invalid. Fix: restore via
   temp-file + rename (atomic) on both the main and EXIT paths, and
   back up the env the same way so a partial backup can never be
   mistaken for a valid one.
3. The installer wrote STORAGE_KEY into voidauth.env before chmod
   600 under umask 022, leaving it world-readable (0644) in between.
   Fix: create the file at mode 600 before writing.
4. Bare IPv6 LOCAL_IP was interpolated unbracketed into APP_URL,
   producing an invalid URL. Fix: bracket IPv6 hosts.
5. update_script exited 0 (bare `exit` after msg_error) when no
   installation existed. Fix: exit 1.

The ct tests drive the extracted update_script() in a sandbox with
the absolute /opt and /etc prefixes rewritten and git/npm/systemctl
faked. The installer tests extract the env block and run it sandboxed.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "voidauth.sh"
INSTALL_PATH = REPO_ROOT / "install" / "voidauth-install.sh"

APP_DIR = "opt/voidauth"
ENV_REL = "etc/voidauth/voidauth.env"
ENV_BACKUP_REL = "opt/voidauth_env_backup"
PREV_REL = "opt/voidauth_prev_build"

FAKE_SYSTEMCTL = """#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_STATE_DIR/calls.log"
exit 0
"""

FAKE_GIT = """#!/usr/bin/env bash
echo "git $*" >> "$FAKE_STATE_DIR/calls.log"
case "$1" in
  rev-parse)
    if [[ -f "$FAKE_STATE_DIR/checkedout" ]]; then echo "newcommit";
    elif [[ "${FAKE_COMMIT:-}" == "old" ]]; then echo "oldcommit"; else echo "newcommit"; fi
    ;;
  fetch) exit "${FAKE_GIT_FETCH_EXIT:-0}" ;;
  tag)
    if [[ "${FAKE_NO_TAGS:-0}" == "1" ]]; then exit 0; fi
    echo "v9.9.9"
    ;;
  rev-list) echo "newcommit" ;;
  checkout)
    echo "checkout $*" >> "$FAKE_STATE_DIR/calls.log"
    touch "$FAKE_STATE_DIR/checkedout"
    # Simulate checkout -f keeping untracked state (unchanged).
    exit "${FAKE_GIT_CHECKOUT_EXIT:-0}"
    ;;
esac
exit 0
"""

# Fake npm: `ci` destroys node_modules (like the real one), backend
# build can destroy dist then fail (like esbuild removing outDir),
# frontend build similar. Env FAKE_NPM_FAIL_STEP picks the failing step.
FAKE_NPM = """#!/usr/bin/env bash
echo "npm $(pwd) $*" >> "$FAKE_STATE_DIR/calls.log"
step=""
if [[ "$*" == *"server:build"* ]]; then step="server_build";
elif [[ "$*" == *"npm ci"* || "$1" == "ci" ]]; then step="ci";
elif [[ "$*" == *"npm run build"* || "$1" == "run" ]]; then step="frontend_build";
fi
cwd="$(pwd)"
case "$step" in
  ci)
    rm -rf "$cwd/node_modules"
    if [[ "${FAKE_NPM_FAIL_STEP:-}" == "ci" ]]; then exit 1; fi
    mkdir -p "$cwd/node_modules/pkg"
    printf 'deps\\n' > "$cwd/node_modules/pkg/index.js"
    ;;
  server_build)
    rm -rf "$cwd/dist"
    if [[ "${FAKE_NPM_FAIL_STEP:-}" == "server_build" ]]; then exit 1; fi
    mkdir -p "$cwd/dist"
    printf 'new-server-bundle\\n' > "$cwd/dist/index.mjs"
    ;;
  frontend_build)
    rm -rf "$cwd/dist"
    if [[ "${FAKE_NPM_FAIL_STEP:-}" == "frontend_build" ]]; then exit 1; fi
    mkdir -p "$cwd/dist/browser"
    printf 'new-frontend\\n' > "$cwd/dist/browser/index.html"
    ;;
esac
exit 0
"""

FAKE_CHOWN = """#!/usr/bin/env bash
echo "chown $*" >> "$FAKE_STATE_DIR/calls.log"
exit 0
"""


def extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + len("\n}\n")
    return text[start:end]


class VoidAuthBuildPreserveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        for name, content in [
            ("systemctl", FAKE_SYSTEMCTL),
            ("git", FAKE_GIT),
            ("npm", FAKE_NPM),
            ("chown", FAKE_CHOWN),
        ]:
            p = self.bin_dir / name
            p.write_text(content, encoding="utf-8")
            p.chmod(p.stat().st_mode | stat.S_IXUSR)

        self.app = self.root / APP_DIR
        (self.app / ".git").mkdir(parents=True)
        (self.app / "dist").mkdir()
        (self.app / "dist" / "index.mjs").write_text("old-bundle\n", encoding="utf-8")
        (self.app / "node_modules" / "pkg").mkdir(parents=True)
        (self.app / "node_modules" / "pkg" / "index.js").write_text(
            "old-deps\n", encoding="utf-8"
        )
        fe = self.app / "frontend"
        (fe / "node_modules" / "pkg").mkdir(parents=True)
        (fe / "node_modules" / "pkg" / "index.js").write_text(
            "old-fe-deps\n", encoding="utf-8"
        )
        (fe / "dist" / "browser").mkdir(parents=True)
        (fe / "dist" / "browser" / "index.html").write_text(
            "old-frontend\n", encoding="utf-8"
        )
        (self.app / ".installed-version").write_text("v1.0.0\n", encoding="utf-8")
        (self.root / ENV_REL).parent.mkdir(parents=True, exist_ok=True)
        (self.root / ENV_REL).write_text(
            "APP_URL=http://x\nSTORAGE_KEY=secret123\n", encoding="utf-8"
        )

        ct_text = CT_PATH.read_text(encoding="utf-8")
        block = extract_update_script(ct_text)
        # Rewrite absolute system prefixes into the sandbox.
        block = block.replace("/opt/voidauth_prev_build", "@@PREV@@")
        block = block.replace("/opt/voidauth_env_backup", "@@ENVBK@@")
        block = block.replace("/opt/voidauth", str(self.app))
        block = block.replace("/etc/voidauth", str(self.root / "etc/voidauth"))
        block = block.replace("@@PREV@@", str(self.root / PREV_REL))
        block = block.replace("@@ENVBK@@", str(self.root / ENV_BACKUP_REL))
        preamble = (
            "#!/usr/bin/env bash\n"
            "set -u\n"
            'msg_info() { echo "INFO $*"; }\n'
            'msg_ok() { echo "OK $*"; }\n'
            'msg_error() { echo "ERROR $*" >&2; }\n'
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            'APP="VoidAuth"\nSTD=""\n'
        )
        self.driver = self.root / "driver.sh"
        self.driver.write_text(preamble + block + "\nupdate_script\n", encoding="utf-8")

    def _run(
        self, env_extra: dict[str, str] | None = None
    ) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '')}"
        env["FAKE_STATE_DIR"] = str(self.state)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.driver)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def _assert_prev_build_restored(self):
        self.assertEqual(
            (self.app / "dist" / "index.mjs").read_text(encoding="utf-8"),
            "old-bundle\n",
        )
        self.assertEqual(
            (self.app / "node_modules" / "pkg" / "index.js").read_text(
                encoding="utf-8"
            ),
            "old-deps\n",
        )
        self.assertEqual(
            (self.app / "frontend" / "node_modules" / "pkg" / "index.js").read_text(
                encoding="utf-8"
            ),
            "old-fe-deps\n",
        )
        self.assertEqual(
            (self.app / "frontend" / "dist" / "browser" / "index.html").read_text(
                encoding="utf-8"
            ),
            "old-frontend\n",
        )
        # Env intact and complete (not partial).
        env_text = (self.root / ENV_REL).read_text(encoding="utf-8")
        self.assertIn("STORAGE_KEY=secret123", env_text)
        # Marker must NOT have advanced.
        self.assertEqual(
            (self.app / ".installed-version").read_text(encoding="utf-8"), "v1.0.0\n"
        )
        calls = (self.state / "calls.log").read_text(encoding="utf-8")
        self.assertIn("systemctl start voidauth", calls)

    def test_failed_backend_build_restores_prev_build_and_env(self):
        result = self._run({"FAKE_NPM_FAIL_STEP": "server_build", "FAKE_COMMIT": "old"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self._assert_prev_build_restored()

    def test_failed_npm_ci_restores_prev_build_and_env(self):
        result = self._run({"FAKE_NPM_FAIL_STEP": "ci", "FAKE_COMMIT": "old"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self._assert_prev_build_restored()

    def test_successful_update_installs_new_build_and_cleans_prev(self):
        result = self._run({"FAKE_COMMIT": "old"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            (self.app / "dist" / "index.mjs").read_text(encoding="utf-8"),
            "new-server-bundle\n",
        )
        self.assertEqual(
            (self.app / ".installed-version").read_text(encoding="utf-8"), "v9.9.9\n"
        )
        self.assertFalse((self.root / PREV_REL).exists())
        self.assertFalse((self.root / ENV_BACKUP_REL).exists())

    def test_no_installation_exits_nonzero(self):
        # Remove the checkout dir marker the guard checks.
        import shutil

        shutil.rmtree(self.app / ".git")
        result = self._run({"FAKE_COMMIT": "old"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_failed_update_restores_previous_checkout_before_restart(self):
        # Regression (PR #801): a failure after `git checkout` of the
        # target tag must check the previous commit back out before
        # restarting, so the old bundle does not run migrate.latest
        # against the target ./migrations directory.
        result = self._run({"FAKE_NPM_FAIL_STEP": "server_build", "FAKE_COMMIT": "old"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = (self.state / "calls.log").read_text(encoding="utf-8")
        checkout_idx = calls.find("checkout -f oldcommit")
        start_idx = calls.find("systemctl start voidauth")
        self.assertNotEqual(checkout_idx, -1, calls)
        self.assertNotEqual(start_idx, -1, calls)
        self.assertLess(checkout_idx, start_idx)

    def test_failed_checkout_restore_keeps_service_stopped(self):
        # Regression (PR #801): if the previous checkout cannot be
        # restored, the service must stay stopped rather than start
        # the old bundle against target migrations.
        result = self._run({"FAKE_COMMIT": "old", "FAKE_GIT_CHECKOUT_EXIT": "1"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = (self.state / "calls.log").read_text(encoding="utf-8")
        self.assertNotIn("systemctl start voidauth", calls)
        # The preserved build is still restored on disk for repair.
        self.assertEqual(
            (self.app / "dist" / "index.mjs").read_text(encoding="utf-8"),
            "old-bundle\n",
        )

    def _stash_artifacts_in_prev(self, names: list[str]) -> None:
        # Simulate a SIGKILL/container restart that interrupted the
        # previous update mid-preservation: named artifacts sit only
        # in the prev-build dir, absent from the active tree.
        import shutil

        mapping = {
            "dist": self.app / "dist",
            "node_modules": self.app / "node_modules",
            "frontend-node_modules": self.app / "frontend" / "node_modules",
            "frontend-dist": self.app / "frontend" / "dist",
        }
        prev = self.root / PREV_REL
        prev.mkdir(parents=True, exist_ok=True)
        for name in names:
            shutil.move(str(mapping[name]), str(prev / name))

    def test_interrupted_backup_recovered_before_deletion(self):
        # Regression (PR #801): artifacts retained by an interrupted
        # update must be recovered into the active tree before the
        # retry deletes prev_build_dir, even when preservation was
        # interrupted partway (only some artifacts retained).
        self._stash_artifacts_in_prev(["dist", "frontend-node_modules"])
        result = self._run({"FAKE_NPM_FAIL_STEP": "ci", "FAKE_COMMIT": "old"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self._assert_prev_build_restored()

    def test_interrupted_backup_recovered_before_config_backup(self):
        # Regression (PR #801): recovery happens before the config
        # backup, so when that backup then fails, the EXIT handler
        # restarts the service from artifacts already back in place
        # (build_backup_valid is still 0 on that path).
        self._stash_artifacts_in_prev(["dist"])
        (self.root / ENV_REL).unlink()
        result = self._run({"FAKE_COMMIT": "old"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            (self.app / "dist" / "index.mjs").read_text(encoding="utf-8"),
            "old-bundle\n",
        )
        calls = (self.state / "calls.log").read_text(encoding="utf-8")
        self.assertIn("systemctl start voidauth", calls)


class VoidAuthEnvAtomicTests(unittest.TestCase):
    """restore_env_atomic: failed write leaves target unchanged."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        ct_text = CT_PATH.read_text(encoding="utf-8")
        start = ct_text.index("  restore_env_atomic() {")
        end = ct_text.index("\n  }\n", start) + len("\n  }\n")
        self.block = ct_text[start:end]
        (self.root / "etc/voidauth").mkdir(parents=True)

    def _run_restore(
        self, backup_text: str, env_text: str, fake_install_exit: str = "0"
    ):
        backup = self.root / "opt/voidauth_env_backup"
        backup.parent.mkdir(parents=True, exist_ok=True)
        backup.write_text(backup_text, encoding="utf-8")
        env_file = self.root / ENV_REL
        env_file.write_text(env_text, encoding="utf-8")
        bindir = self.root / "bin"
        bindir.mkdir(exist_ok=True)
        if fake_install_exit != "0":
            fake = bindir / "install"
            fake.write_text("#!/usr/bin/env bash\nexit 9\n", encoding="utf-8")
            fake.chmod(0o755)
        block = self.block.replace("/opt/voidauth_env_backup", str(backup))
        block = block.replace("/etc/voidauth", str(self.root / "etc/voidauth"))
        harness = self.root / "h.sh"
        harness.write_text(
            "#!/usr/bin/env bash\nset -u\n" + block + "\nrestore_env_atomic\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
        result = subprocess.run(
            ["bash", str(harness)], capture_output=True, text=True, env=env
        )
        return result, env_file

    def test_successful_restore_replaces_env(self):
        result, env_file = self._run_restore("NEW=1\n", "OLD=1\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(env_file.read_text(encoding="utf-8"), "NEW=1\n")

    def test_failed_write_leaves_existing_env_untouched(self):
        result, env_file = self._run_restore(
            "NEW=1\n", "OLD=intact\n", fake_install_exit="9"
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(env_file.read_text(encoding="utf-8"), "OLD=intact\n")


def _extract_env_block(install_text: str) -> str:
    start = install_text.index('STORAGE_KEY="$(openssl rand -hex 32)"')
    end = install_text.index("\nEOF\n", start) + len("\nEOF\n")
    return install_text[start:end]


class VoidAuthInstallEnvTests(unittest.TestCase):
    def _run_block(self, local_ip: str) -> subprocess.CompletedProcess:
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        block = _extract_env_block(install_text)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "etc/voidauth").mkdir(parents=True)
            bindir = root / "bin"
            bindir.mkdir()
            fake_openssl = bindir / "openssl"
            fake_openssl.write_text(
                "#!/usr/bin/env bash\necho deadbeefdeadbeef\n", encoding="utf-8"
            )
            fake_openssl.chmod(0o755)
            block = block.replace("/etc/voidauth", str(root / "etc/voidauth"))
            harness = root / "h.sh"
            harness.write_text(
                "#!/usr/bin/env bash\nset -u\numask 022\n"
                f'LOCAL_IP="{local_ip}"\n'
                + block
                + f'\ncat "{root}/etc/voidauth/voidauth.env"\n'
                + f'stat -c %a "{root}/etc/voidauth/voidauth.env"\n',
                encoding="utf-8",
            )
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            return subprocess.run(
                ["bash", str(harness)], capture_output=True, text=True, env=env
            )

    def test_env_created_mode_600_before_secret_ipv4(self):
        result = self._run_block("192.168.1.50")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("APP_URL=http://192.168.1.50:3000", result.stdout)
        self.assertIn("\n600\n", result.stdout)

    def test_ipv6_host_bracketed_in_app_url(self):
        result = self._run_block("2001:db8::123")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("APP_URL=http://[2001:db8::123]:3000", result.stdout)
        self.assertNotIn("http://2001:db8::123:3000", result.stdout)


class VoidAuthStaticTests(unittest.TestCase):
    def test_scripts_parse_and_json_valid(self):
        for path in (CT_PATH, INSTALL_PATH):
            r = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(r.returncode, 0, f"{path}: {r.stderr}")
        data = json.loads(
            (REPO_ROOT / "frontend/public/json/voidauth.json").read_text(
                encoding="utf-8"
            )
        )
        self.assertEqual(data["slug"], "voidauth")

    def test_no_bare_cp_restore_remains(self):
        ct_text = CT_PATH.read_text(encoding="utf-8")
        self.assertNotIn(
            "cp /opt/voidauth_env_backup /etc/voidauth/voidauth.env", ct_text
        )
        self.assertIn("restore_env_atomic", ct_text)


if __name__ == "__main__":
    unittest.main()

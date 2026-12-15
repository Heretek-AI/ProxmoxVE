"""Behavioral tests for the generated ``neodesk-update`` helper."""

from __future__ import annotations

import fcntl
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "neodesk-install.sh"

# Same uname -m -> upstream asset mapping as the updater helper.
ASSET_BY_MACHINE = {
    "x86_64": "neodesk-server-linux-amd64",
    "aarch64": "neodesk-server-linux-arm64",
    "arm64": "neodesk-server-linux-arm64",
    "armv7l": "neodesk-server-linux-armv7",
    "armv7": "neodesk-server-linux-armv7",
}

FAKE_BINARY = """#!/usr/bin/env python3
# FAKEBIN-__MARKER__
import os, sys
log = os.environ.get("FAKE_LOG", "")
if log:
    with open(log, "a") as fh:
        fh.write("BIN " + " ".join(sys.argv[1:]) + "\\n")
args = sys.argv[1:]
if "env" in args and "merge" in args:
    target = args[args.index("--target") + 1]
    with open(target, "a") as fh:
        fh.write("MERGED=1\\n")
    if os.environ.get("FAKE_MERGE_FAIL") == "1":
        sys.exit(3)
    print('{"success":true}')
elif "upgrade-env" in args:
    if os.environ.get("FAKE_UPGRADE_FAIL") == "1":
        sys.exit(4)
"""

CURL_SHIM = r"""#!/usr/bin/env python3
import base64, hashlib, os, re, subprocess, sys
args = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write("CURL " + " ".join(args) + "\n")
out = args[args.index("-o") + 1] if "-o" in args else None
url = args[-1]
state = os.environ["FAKE_STATE"]
def active():
    try:
        return open(os.path.join(state, "active")).read().strip() == "1"
    except OSError:
        return False
healthy = True
try:
    healthy = open(os.path.join(state, "healthy")).read().strip() == "1"
except OSError:
    healthy = True
if "/api/health" in url or url.endswith("/health"):
    ok = active() and healthy
    if url.startswith("https://"):
        m = re.search(r"127\.0\.0\.1:(\d+)/health", url)
        ok = ok and m is not None and m.group(1) == os.environ.get("FAKE_HTTPS_PORT", "5443")
    sys.exit(0 if ok else 22)
if "neodesk-server-linux-" in url:
    data = open(os.environ["FAKE_NEW_BIN"], "rb").read()
    open(out, "wb").write(data)
    sys.exit(0)
if url.endswith("SHA256SUMS"):
    data = open(os.environ["FAKE_NEW_BIN"], "rb").read()
    asset = url.rsplit("/", 1)[-1]
    sums = f"{hashlib.sha256(data).hexdigest()}  {os.environ['FAKE_ASSET']}\n".encode()
    open(out, "wb").write(sums)
    open(os.path.join(state, "sums"), "wb").write(sums)
    sys.exit(0)
if url.endswith("SHA256SUMS.sig"):
    sums = open(os.path.join(state, "sums"), "rb").read()
    signed = os.path.join(state, "signed")
    open(signed, "wb").write(b"neodesk-release-files-v1\n" + sums)
    sig = os.path.join(state, "sig.bin")
    subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", os.environ["FAKE_PRIVKEY"], "-rawin", "-in", signed, "-out", sig], check=True)
    open(out, "wb").write(base64.b64encode(open(sig, "rb").read()))
    sys.exit(0)
sys.exit(22)
"""

SYSTEMCTL_SHIM = """#!/bin/bash
printf 'SYSTEMCTL %s\\n' "$*" >> "$FAKE_LOG"
state="$FAKE_STATE/active"
action="${1:-}"
case "$action" in
stop) [ "$FAKE_STOP_FAIL" = 1 ] && exit 1; printf '0' > "$state"; exit 0 ;;
restart|start)
  [ "$FAKE_RESTART_FAIL" = 1 ] && exit 1
  printf '1' > "$state"; exit 0 ;;
is-active)
  [ "$(cat "$FAKE_STATE/healthy" 2>/dev/null)" = "1" ] || exit 3
  [ "$(cat "$state" 2>/dev/null)" = "1" ] && exit 0 || exit 3 ;;
env) printf '1' > "$state"; exit 0 ;;
*) exit 0 ;;
esac
"""


def _shim(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


class UpdateHelperTests(unittest.TestCase):
    ENV_FIXTURE = (
        "SESSION_SECRET=sek\nREMOTE_TARGET_VAULT_KEY=vault\n"
        "DEFAULT_ADMIN_PASSWORD=\nHTTPS_PORT=8443\n"
    )

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.root = root
        self.bin_dir = root / "opt" / "neodesk"
        self.console_dir = root / "opt" / "NeoDeskConsole"
        self.bin_dir.mkdir(parents=True)
        self.console_dir.mkdir(parents=True)
        # Stand-in for the root-controlled lock directory (/run/lock).
        self.lock_dir = root / "run-lock"
        self.lock_dir.mkdir(parents=True)
        self.fakebin = root / "fakebin"
        self.fakebin.mkdir()
        self.state = root / "state"
        self.state.mkdir()
        (self.state / "active").write_text("1")
        (self.state / "healthy").write_text("1")
        self.log = root / "calls.log"
        self.log.write_text("")
        # Test signing key; its public half replaces the pinned upstream
        # key in the extracted helper copy (fixture injection only).
        self.privkey = root / "key.pem"
        subprocess.run(
            ["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(self.privkey)],
            check=True,
            capture_output=True,
        )
        pub = subprocess.run(
            ["openssl", "pkey", "-in", str(self.privkey), "-pubout"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        self.pub_b64 = [
            l for l in pub.splitlines() if l and "BEGIN" not in l and "END" not in l
        ]
        self.new_bin = root / "new-bin"
        self.new_bin.write_text(FAKE_BINARY.replace("__MARKER__", "NEW"))
        self.bin = self.bin_dir / "neodesk-server"
        self.bin.write_text(FAKE_BINARY.replace("__MARKER__", "OLD"))
        self.bin.chmod(0o755)
        self.env_file = self.console_dir / ".env"
        self.env_file.write_text(self.ENV_FIXTURE)
        self._write_shims()
        self.updater = root / "neodesk-update"
        self.updater.write_text(self._extract_helper())
        self.updater.chmod(0o755)
        (root / "home").mkdir(exist_ok=True)

    def _extract_helper(self) -> str:
        src = INSTALL_SCRIPT.read_text(encoding="utf-8")
        marker = "cat >/usr/local/bin/neodesk-update <<'HELPER'\n"
        start = src.index(marker) + len(marker)
        body = src[start : src.index("\nHELPER\n", start)] + "\n"
        body = body.replace("/opt/neodesk", str(self.bin_dir))
        body = body.replace("/opt/NeoDeskConsole", str(self.console_dir))
        body = body.replace("/run/lock", str(self.lock_dir))
        old_pem = "MCowBQYDK2VwAyEAiwissiXvSjeFFsG8SdKEZq11uAtRLWCrD7Ky1vfY2n4="
        self.assertIn(old_pem, body)
        body = body.replace(old_pem, "\n".join(self.pub_b64))
        return body

    def _write_shims(self):
        _shim(self.fakebin / "curl", CURL_SHIM)
        _shim(self.fakebin / "systemctl", SYSTEMCTL_SHIM)
        _shim(self.fakebin / "sleep", "#!/bin/bash\nexit 0\n")
        _shim(
            self.fakebin / "ss",
            """#!/bin/bash
printf 'SS %s\\n' "$*" >> "$FAKE_LOG"
if [ "$(cat "$FAKE_STATE/active" 2>/dev/null)" = "1" ]; then
  printf 'tcp LISTEN 0 4096 127.0.0.1:21116 0.0.0.0:*\\n'
  printf 'tcp LISTEN 0 4096 127.0.0.1:21117 0.0.0.0:*\\n'
fi
exit 0
""",
        )
        _shim(
            self.fakebin / "install",
            """#!/bin/bash
args=(); skip=0
for a in "$@"; do
  if [ $skip = 1 ]; then skip=0; continue; fi
  case "$a" in -o|-g) skip=1 ;; *) args+=("$a") ;; esac
done
last="${args[$((${#args[@]}-1))]}"
case "$last" in *.new) [ "$FAKE_STAGE_FAIL" = 1 ] && exit 1 ;; esac
printf 'INSTALL %s\\n' "${args[*]}" >> "$FAKE_LOG"
exec /usr/bin/install "${args[@]}"
""",
        )
        _shim(
            self.fakebin / "cp",
            """#!/bin/bash
case " $* " in *" .prev"*|*" .prev ")
  [ "$FAKE_CP_FAIL" = 1 ] && exit 1 ;;
esac
case " $* " in *".prev"*) [ "$FAKE_CP_FAIL" = 1 ] && exit 1 ;; esac
exec /bin/cp "$@"
""",
        )
        _shim(
            self.fakebin / "chown",
            """#!/bin/bash
printf 'CHOWN %s\\n' "$*" >> "$FAKE_LOG"
[ "$FAKE_CHOWN_FAIL" = 1 ] && exit 1
exit 0
""",
        )

    def run_update(self, **env):
        full = {
            "PATH": f"{self.fakebin}:/usr/local/bin:/usr/bin:/bin",
            "HOME": str(self.root / "home"),
            "FAKE_LOG": str(self.log),
            "FAKE_STATE": str(self.state),
            "FAKE_PRIVKEY": str(self.privkey),
            "FAKE_NEW_BIN": str(self.new_bin),
            "FAKE_ASSET": ASSET_BY_MACHINE[
                subprocess.run(
                    ["uname", "-m"], capture_output=True, text=True
                ).stdout.strip()
            ],
            "FAKE_HTTPS_PORT": "8443",
        }
        if env.pop("default_port", False):
            full["FAKE_HTTPS_PORT"] = "5443"
            self.env_file.write_text(self.ENV_FIXTURE.replace("HTTPS_PORT=8443\n", ""))
        full.update(env)
        return subprocess.run(
            ["/bin/bash", str(self.updater), "v9.9.9"],
            capture_output=True,
            text=True,
            env=full,
            timeout=120,
        )

    def calls(self) -> str:
        return self.log.read_text()

    def test_success_swaps_binary_keeps_prev_and_uses_configured_port(self):
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FAKEBIN-NEW", self.bin.read_text())
        self.assertIn("FAKEBIN-OLD", (self.bin_dir / "neodesk-server.prev").read_text())
        env_now = self.env_file.read_text()
        self.assertIn("MERGED=1", env_now)
        self.assertIn("SESSION_SECRET=sek", env_now)
        self.assertFalse((self.console_dir / ".env.pre-update").exists())
        self.assertEqual((self.root / "home" / ".neodesk").read_text(), "v9.9.9\n")
        calls = self.calls()
        self.assertIn("127.0.0.1:8443/health", calls)
        self.assertNotIn("127.0.0.1:5443/health", calls)
        self.assertLess(calls.index("SYSTEMCTL stop"), calls.index("SYSTEMCTL restart"))

    def test_health_probe_defaults_to_5443_without_https_port(self):
        result = self.run_update(default_port=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("127.0.0.1:5443/health", self.calls())

    def test_asset_mapping_matches_updater_architectures(self):
        self.assertEqual(
            ASSET_BY_MACHINE,
            {
                "x86_64": "neodesk-server-linux-amd64",
                "aarch64": "neodesk-server-linux-arm64",
                "arm64": "neodesk-server-linux-arm64",
                "armv7l": "neodesk-server-linux-armv7",
                "armv7": "neodesk-server-linux-armv7",
            },
        )

    def test_lock_file_not_in_service_writable_bin_dir(self):
        helper = self.updater.read_text()
        self.assertIn(str(self.lock_dir), helper)
        self.assertNotIn(f"{self.bin_dir}/.update.lock", helper)

    def test_lock_symlink_refused_without_truncating_target(self):
        victim = self.root / "victim"
        victim.write_text("do not truncate\n")
        (self.lock_dir / "neodesk-update.lock").symlink_to(victim)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(victim.read_text(), "do not truncate\n")
        self.assertIn("FAKEBIN-OLD", self.bin.read_text())
        self.assertNotIn("SYSTEMCTL stop", self.calls())

    def test_rollback_disarmed_before_config_backup_deletion(self):
        helper = self.updater.read_text()
        committed = helper[helper.index("# Transaction committed") :]
        self.assertLess(
            committed.index("TXN_ACTIVE=0"),
            committed.index('rm -f "${ENV_FILE}.pre-update"'),
        )

    def test_lock_refuses_concurrent_update_without_stopping_service(self):
        lock_path = self.lock_dir / "neodesk-update.lock"
        with lock_path.open("w") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("Another neodesk-update is already running", result.stderr)
        self.assertIn("FAKEBIN-OLD", self.bin.read_text())
        self.assertNotIn("SYSTEMCTL stop", self.calls())
        self.assertNotIn("neodesk-server-linux-", self.calls())

    def assert_rolled_back(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FAKEBIN-OLD", self.bin.read_text())
        self.assertEqual(self.env_file.read_text(), self.ENV_FIXTURE)
        self.assertFalse((self.console_dir / ".env.pre-update").exists())
        self.assertIn("SYSTEMCTL stop", self.calls())
        self.assertEqual((self.state / "active").read_text().strip(), "1")

    def test_config_merge_failure_rolls_back_and_restarts(self):
        result = self.run_update(FAKE_MERGE_FAIL="1")
        self.assert_rolled_back(result)
        self.assertIn("rolling back", result.stderr)

    def test_upgrade_env_failure_rolls_back_and_restarts(self):
        self.assert_rolled_back(self.run_update(FAKE_UPGRADE_FAIL="1"))

    def test_permission_failure_rolls_back_and_restarts(self):
        self.assert_rolled_back(self.run_update(FAKE_CHOWN_FAIL="1"))

    def test_binary_backup_failure_restarts_original_service(self):
        result = self.run_update(FAKE_CP_FAIL="1")
        self.assert_rolled_back(result)
        # Backup never completed: recovery must not install a stale
        # .prev over the live binary; it just restarts what is there.
        self.assertFalse((self.bin_dir / "neodesk-server.prev").exists())

    def test_staging_failure_rolls_back_and_restarts(self):
        self.assert_rolled_back(self.run_update(FAKE_STAGE_FAIL="1"))

    def test_restart_failure_rolls_back_binary(self):
        result = self.run_update(FAKE_RESTART_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FAKEBIN-OLD", self.bin.read_text())
        # Recovery attempted a restart of the restored binary too.
        self.assertGreaterEqual(self.calls().count("SYSTEMCTL restart"), 2)

    def test_health_failure_rolls_back_and_restarts(self):
        (self.state / "healthy").write_text("0")
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FAKEBIN-OLD", self.bin.read_text())
        self.assertEqual(self.env_file.read_text(), self.ENV_FIXTURE)
        self.assertIn("SYSTEMCTL restart", self.calls())


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the Ferron updater (PR #689).

ferron-deploy (embedded in install/ferron-install.sh) and the caller
update_script() in ct/ferron.sh run as root inside a container against
/usr/sbin and systemd, so they are driven here with the absolute
system prefixes rewritten into a temp sandbox and curl/systemctl/
uname replaced by fakes. The archive is a real ZIP served by the fake
curl, verified with the real sha256sum/unzip.

Covered (CodeRabbit PRRT_kwDOT3k7I87ESZ04 / PRRT_kwDOT3k7I87ESZ1A,
PRRT_kwDOT3k7I87ESzD- / PRRT_kwDOT3k7I87ESzEN):
  * Download failure: old binary untouched, service restarted by trap,
    version marker not advanced.
  * Checksum mismatch: same guarantees.
  * Failure mid-install (after the first binary was replaced): every
    old binary restored, service restarted.
  * Success: binaries replaced, marker written, no stray restore.
  * ct caller: a failing ferron-deploy leaves the service running.
  * frontend/public/json/ferron.json uses os "Debian".
  * A backup copy that fails mid-write (ESzD-) leaves no partial backup
    file behind for the trap to restore over the intact binary, and the
    intact binaries stay untouched; the service is restarted.
  * A rename failure after staging to /usr/sbin/$bin.tmp.$$ (ESzEN)
    leaves no staging files behind on the failure path, and the success
    path removes them too.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_FERRON = REPO_ROOT / "ct" / "ferron.sh"
INSTALL_FERRON = REPO_ROOT / "install" / "ferron-install.sh"
FERRON_JSON = REPO_ROOT / "frontend" / "public" / "json" / "ferron.json"

TOOLS = ("bash", "unzip", "sha256sum")


def _have_tools() -> bool:
    return all(shutil.which(t) for t in TOOLS)


def extract_deploy(source: str) -> str:
    marker = "cat <<'EOF' >/usr/local/bin/ferron-deploy\n"
    start = source.find(marker)
    if start < 0:
        raise AssertionError("ferron-deploy heredoc not found")
    start += len(marker)
    end = source.find("\nEOF\n", start)
    if end < 0:
        raise AssertionError("ferron-deploy heredoc terminator not found")
    return source[start : end + 1]


def extract_update_function(source: str) -> str:
    start = source.find("function update_script() {")
    if start < 0:
        raise AssertionError("update_script not found in ct/ferron.sh")
    end = source.find("\n}\n", start)
    if end < 0:
        raise AssertionError("update_script closing brace not found")
    return source[start : end + 3]


FAKE_SYSTEMCTL = r"""#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_STATE/calls.log"
exit 0
"""

FAKE_UNAME = r"""#!/usr/bin/env bash
if [[ "${1:-}" == "-m" ]]; then echo x86_64; else echo ferron-test-os; fi
"""

FAKE_CURL = r"""#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_STATE/calls.log"
dest=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then dest="$arg"; fi
  prev="$arg"
done
if [[ "${FAKE_CURL_MODE:-}" == "download_fail" ]]; then
  echo "curl: (22) simulated download failure" >&2
  exit 22
fi
if [[ -n "$dest" ]]; then
  cp "$FAKE_PAYLOAD_ZIP" "$dest"
fi
exit 0
"""

FAKE_DEPLOY = r"""#!/usr/bin/env bash
echo "ferron-deploy $*" >> "$FAKE_STATE/calls.log"
exit "${FAKE_DEPLOY_EXIT:-0}"
"""

CT_HELPERS = r"""
msg_info()  { echo "MSG_INFO: $*"; }
msg_ok()    { echo "MSG_OK: $*"; }
msg_error() { echo "MSG_ERROR: $*"; }
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
check_for_gh_release() { CHECK_UPDATE_RELEASE="2.9.0"; return 0; }
STD=""
APP="Ferron"
"""


def make_payload_zip(path: Path, *, with_ferron: bool = True) -> None:
    with zipfile.ZipFile(path, "w") as zf:

        def add(name: str, data: bytes, mode: int = 0o755) -> None:
            info = zipfile.ZipInfo(name)
            info.create_system = 3
            info.external_attr = mode << 16
            zf.writestr(info, data)

        if with_ferron:
            add("ferron", b"new ferron\n")
        add("ferron-passwd", b"new passwd\n")
        add("wwwroot/index.html", b"<h1>ferron</h1>\n", 0o644)


class FerronDeployRegressionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not _have_tools():
            raise unittest.SkipTest(f"requires tools: {TOOLS}")

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ferron-update-test-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.state = self.tmp / "state"
        self.state.mkdir()
        (self.state / "calls.log").write_text("")
        self.sbin = self.tmp / "usr" / "sbin"
        self.sbin.mkdir(parents=True)
        (self.sbin / "ferron").write_text("old ferron\n")
        (self.sbin / "ferron-passwd").write_text("old passwd\n")
        (self.sbin / "ferron").chmod(0o755)
        (self.sbin / "ferron-passwd").chmod(0o755)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.payload = self.tmp / "payload.zip"
        make_payload_zip(self.payload, with_ferron=True)
        self.sha256 = hashlib.sha256(self.payload.read_bytes()).hexdigest()
        self.bindir = self.tmp / "bin"
        self.bindir.mkdir()
        for name, body in (
            ("systemctl", FAKE_SYSTEMCTL),
            ("uname", FAKE_UNAME),
            ("curl", FAKE_CURL),
        ):
            p = self.bindir / name
            p.write_text(body)
            p.chmod(0o755)
        self.deploy = self.tmp / "ferron-deploy"
        body = extract_deploy(INSTALL_FERRON.read_text(encoding="utf-8"))
        body = body.replace("/usr/sbin/", f"{self.sbin}/")
        body = body.replace("/var/www/ferron", str(self.tmp / "var" / "www" / "ferron"))
        self.deploy.write_text(body)
        self.deploy.chmod(0o755)

    def run_deploy(self, *args, env_extra=None):
        env = dict(os.environ)
        env["PATH"] = f"{self.bindir}:{env.get('PATH', '')}"
        env["FAKE_STATE"] = str(self.state)
        env["FAKE_PAYLOAD_ZIP"] = str(self.payload)
        env["HOME"] = str(self.home)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.deploy), *args],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self) -> str:
        return (self.state / "calls.log").read_text()

    def sbin_snapshot(self):
        return {
            p.name: p.read_text() for p in sorted(self.sbin.iterdir()) if p.is_file()
        }

    def test_download_failure_preserves_binary_and_restarts_service(self):
        before = self.sbin_snapshot()
        r = self.run_deploy(
            "2.9.0", self.sha256, env_extra={"FAKE_CURL_MODE": "download_fail"}
        )
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(self.sbin_snapshot(), before)
        self.assertIn("systemctl start ferron", self.calls())
        self.assertFalse((self.home / ".ferron").exists())

    def test_checksum_mismatch_preserves_binary_and_restarts_service(self):
        before = self.sbin_snapshot()
        r = self.run_deploy("2.9.0", "0" * 64)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(self.sbin_snapshot(), before)
        self.assertIn("systemctl start ferron", self.calls())
        self.assertFalse((self.home / ".ferron").exists())

    def test_missing_ferron_binary_in_archive_preserves_old_install(self):
        make_payload_zip(self.payload, with_ferron=False)
        sha = hashlib.sha256(self.payload.read_bytes()).hexdigest()
        before = self.sbin_snapshot()
        r = self.run_deploy("2.9.0", sha)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(self.sbin_snapshot(), before)
        self.assertIn("systemctl start ferron", self.calls())

    def test_mid_install_failure_restores_old_binaries(self):
        real_install = shutil.which("install")
        self.assertIsNotNone(real_install)
        fake_install = self.bindir / "install"
        fake_install.write_text(
            "#!/usr/bin/env bash\n"
            'for arg in "$@"; do\n'
            '  case "$arg" in *ferron-passwd.tmp*) echo "simulated install failure" >&2; exit 1;; esac\n'
            "done\n"
            f'exec "{real_install}" "$@"\n'
        )
        fake_install.chmod(0o755)
        before = self.sbin_snapshot()
        r = self.run_deploy("2.9.0", self.sha256)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(self.sbin_snapshot(), before)
        self.assertIn("systemctl start ferron", self.calls())

    def test_partial_backup_failure_preserves_intact_binaries(self):
        # ESzD-: a `cp` that runs out of space after writing part of the
        # backup leaves a partial file. The trap must not restore that
        # partial file over the intact installed binary: the deploy
        # fails before replacement starts, so the old set is untouched.
        real_cp = shutil.which("cp")
        self.assertIsNotNone(real_cp)
        fake_cp = self.bindir / "cp"
        fake_cp.write_text(
            "#!/usr/bin/env bash\n"
            'for arg in "$@"; do\n'
            '  case "$arg" in */backup/*ferron*)\n'
            '    for a in "$@"; do dest="$a"; done\n'
            '    printf "part" > "$dest"\n'
            '    echo "cp: write error: No space left on device" >&2\n'
            "    exit 1;;\n"
            "  esac\n"
            "done\n"
            f'exec "{real_cp}" "$@"\n'
        )
        fake_cp.chmod(0o755)
        before = self.sbin_snapshot()
        r = self.run_deploy("2.9.0", self.sha256)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(self.sbin_snapshot(), before)
        self.assertIn("systemctl start ferron", self.calls())

    def test_rename_failure_leaves_no_staging_files(self):
        # ESzEN: staging to /usr/sbin/$bin.tmp.$$ succeeds but the rename
        # fails. Cleanup must remove this invocation's staging files.
        real_mv = shutil.which("mv")
        self.assertIsNotNone(real_mv)
        fake_mv = self.bindir / "mv"
        fake_mv.write_text(
            "#!/usr/bin/env bash\n"
            'for arg in "$@"; do\n'
            '  case "$arg" in *.tmp.*) echo "simulated rename failure" >&2; exit 1;; esac\n'
            "done\n"
            f'exec "{real_mv}" "$@"\n'
        )
        fake_mv.chmod(0o755)
        before = {k: v for k, v in self.sbin_snapshot().items() if ".tmp." not in k}
        r = self.run_deploy("2.9.0", self.sha256)
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertFalse(list(self.sbin.glob("*.tmp.*")), out)
        self.assertEqual(self.sbin_snapshot(), before)
        self.assertIn("systemctl start ferron", self.calls())

    def test_success_replaces_binaries_and_writes_marker(self):
        r = self.run_deploy("2.9.0", self.sha256)
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertEqual((self.sbin / "ferron").read_text(), "new ferron\n")
        self.assertEqual((self.sbin / "ferron-passwd").read_text(), "new passwd\n")
        self.assertEqual((self.home / ".ferron").read_text().strip(), "2.9.0")
        self.assertNotIn("systemctl start ferron", self.calls())
        self.assertFalse(list(self.sbin.glob("*.tmp.*")))

    def test_ct_update_restarts_service_when_deploy_fails(self):
        fake_deploy = self.tmp / "fake-ferron-deploy"
        fake_deploy.write_text(FAKE_DEPLOY)
        fake_deploy.chmod(0o755)
        (self.sbin / "ferron").write_text("old ferron\n")
        source = CT_FERRON.read_text(encoding="utf-8")
        body = extract_update_function(source)
        body = body.replace("/usr/local/bin/ferron-deploy", str(fake_deploy))
        body = body.replace("/usr/sbin/ferron", str(self.sbin / "ferron"))
        script = self.tmp / "run-ct-update.sh"
        script.write_text(
            "#!/usr/bin/env bash\n" + CT_HELPERS + body + "\nupdate_script\n"
        )
        env = dict(os.environ)
        env["PATH"] = f"{self.bindir}:{env.get('PATH', '')}"
        env["FAKE_STATE"] = str(self.state)
        env["FAKE_DEPLOY_EXIT"] = "1"
        r = subprocess.run(
            ["bash", str(script)], capture_output=True, text=True, env=env, timeout=60
        )
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertIn("systemctl stop ferron", self.calls())
        self.assertIn("systemctl start ferron", self.calls())

    def test_ferron_json_os_is_debian_capitalised(self):
        data = json.loads(FERRON_JSON.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")


if __name__ == "__main__":
    unittest.main()

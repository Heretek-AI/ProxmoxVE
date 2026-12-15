#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #799 (LittleLink).

Functional probe: the embedded littlelink-update helper is extracted
and driven with stubbed curl/systemctl against a temp webroot.
Each test fails on the pre-fix tree:
- the default (no/empty version) is the digest-pinned v3.11.0, not
  an unverified `latest`;
- a failure between the live-move and the staging move restores the
  previous webroot before restarting nginx;
- concurrent invocations are serialized by an flock taken before the
  shared staging tree is touched.
Stubs include the pinned v3.11.0 tag so the digest-verified path runs
without network.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "littlelink.sh"
INSTALLER = REPO_ROOT / "install" / "littlelink-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "littlelink.json"


def extract_updater() -> str:
    text = INSTALLER.read_text()
    m = re.search(
        r"<<'EOF' >/usr/local/bin/littlelink-update\n(.*?)\nEOF\n", text, re.S
    )
    assert m, "updater heredoc not found"
    return m.group(1)


class LittleLinkCrStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text()
        cls.installer = INSTALLER.read_text()
        cls.catalog = json.loads(CATALOG.read_text())

    def test_default_is_pinned_v3110_everywhere(self) -> None:
        self.assertIn(
            'var_littlelink_version="${var_littlelink_version:-v3.11.0}"', self.ct
        )
        self.assertIn('"${var_littlelink_version:-v3.11.0}"', self.installer)
        self.assertIn('requested="${1:-v3.11.0}"', self.installer)

    def test_lock_before_staging(self) -> None:
        self.assertLess(
            self.installer.index("exec 9>/run/lock/littlelink-update.lock"),
            self.installer.index(".littlelink.new"),
        )
        self.assertIn("flock -n 9", self.installer)

    def test_failure_restore_tracked(self) -> None:
        self.assertIn("live_moved=1", self.installer)
        self.assertIn("restore_live_on_failure", self.installer)


class LittleLinkUpdaterFunctionalTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        # Fake live webroot with an edited page.
        self.opt = self.root / "opt"
        (self.opt / "littlelink" / "images").mkdir(parents=True)
        (self.opt / "littlelink" / "index.html").write_text("<html>edited</html>")
        (self.opt / "littlelink" / "images" / "avatar.png").write_bytes(b"avatar")
        self.bindir = self.root / "bin"
        self.bindir.mkdir()
        self.log = self.root / "calls.log"
        self.log.write_text("")
        home = self.root / "home"
        home.mkdir()
        self.env = dict(os.environ)
        self.env["PATH"] = f"{self.bindir}:{self.env.get('PATH', '')}"
        self.env["CALL_LOG"] = str(self.log)
        self.env["HOME"] = str(home)
        self._stub_systemctl()
        self._stub_curl()
        self._stub_lock_and_redirect()
        self.updater = self.root / "littlelink-update"
        self.updater.write_text(
            extract_updater()
            .replace("/opt/littlelink", str(self.opt / "littlelink"))
            .replace(
                "/run/lock/littlelink-update.lock",
                str(self.root / "littlelink-update.lock"),
            )
        )
        self.updater.chmod(0o755)

    def _stub_systemctl(self) -> None:
        p = self.bindir / "systemctl"
        p.write_text(
            '#!/usr/bin/env bash\necho "systemctl $*" >> "$CALL_LOG"\nif [[ "${STUB_ACTIVE:-1}" == "1" && "$1" == "is-active" ]]; then exit 0; fi\nexit 0\n'
        )
        p.chmod(0o755)

    def _stub_curl(self) -> None:
        # Emits a tarball shaped like upstream's (top-level littlelink-3.11.0/)
        # with the correct digest for v3.11.0 is impractical to fake here;
        # instead run with a tag that has no recorded digest... but the
        # default must be pinned. So: build the tarball, compute its
        # digest, and patch the expected digest in the extracted copy.
        import hashlib, tarfile, io

        tree = self.root / "src" / "littlelink-3.11.0"
        (tree / "css").mkdir(parents=True)
        (tree / "images").mkdir(parents=True)
        (tree / "index.html").write_text("<html>stock</html>")
        (tree / "css" / "style.css").write_text("body{}")
        tarball = self.root / "littlelink-v3.11.0.tar.gz"
        with tarfile.open(tarball, "w:gz") as tf:
            tf.add(tree, arcname="littlelink-3.11.0")
        digest = hashlib.sha256(tarball.read_bytes()).hexdigest()
        self.tarball = tarball
        self.digest = digest
        patched = self.updater_text = None  # placeholder
        p = self.bindir / "curl"
        p.write_text(f'''#!/usr/bin/env bash
echo "curl $*" >> "$CALL_LOG"
for a in "$@"; do last="$a"; done
case "$last" in
  *releases/latest*) echo '{{"tag_name":"v3.11.0"}}' ;;
  *) cp "{tarball}" "$last" 2>/dev/null || true
     # -o target is the argument after -o; curl stub receives full args:
     while [[ $# -gt 0 ]]; do
       if [[ "$1" == "-o" ]]; then cp "{tarball}" "$2"; break; fi
       shift
     done ;;
esac
exit 0
''')
        p.chmod(0o755)

    def _stub_lock_and_redirect(self) -> None:
        pass

    def _run(self, *args, extra=None):
        # Patch expected digest to the stub tarball's digest.
        text = self.updater.read_text().replace(
            "d88756f8e43240ede66041edff39ef268c8a47118b4297ee08363c9421201b91",
            self.digest,
        )
        self.updater.write_text(text)
        env = dict(self.env)
        if extra:
            env.update(extra)
        return subprocess.run(
            ["bash", str(self.updater), *args],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def test_happy_path_preserves_edited_page(self) -> None:
        r = self._run()  # bare invocation -> pinned default path
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertEqual(
            (self.opt / "littlelink" / "index.html").read_text(), "<html>edited</html>"
        )

    def test_concurrent_run_refused(self) -> None:
        import fcntl

        lock = open(self.root / "littlelink-update.lock", "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            r = self._run()
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("already running", r.stderr + r.stdout)
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
            lock.close()

    def test_failure_between_moves_restores_previous(self) -> None:
        # Remove the staging dir handling by making the second mv fail:
        # shadow `mv` so moving .littlelink.new -> live fails once.
        mvdir = self.root / "failmv"
        mvdir.mkdir()
        real_mv = subprocess.run(
            ["which", "mv"], capture_output=True, text=True
        ).stdout.strip()
        fake = mvdir / "mv"
        fake.write_text(f'''#!/usr/bin/env bash
for a in "$@"; do last="$a"; done
marker="{self.root}/mv-failed-once"
if [[ "$last" == "{self.opt}/littlelink" && -n "${{STUB_FAIL_STAGE:-}}" && ! -e "$marker" ]]; then
  touch "$marker"
  echo "mv: simulated failure" >&2; exit 1
fi
exec {real_mv} "$@"
''')
        fake.chmod(0o755)
        env = dict(self.env)
        env["PATH"] = f"{mvdir}:{env['PATH']}"
        text = self.updater.read_text().replace(
            "d88756f8e43240ede66041edff39ef268c8a47118b4297ee08363c9421201b91",
            self.digest,
        )
        self.updater.write_text(text)
        r = subprocess.run(
            ["bash", str(self.updater)],
            capture_output=True,
            text=True,
            env={**env, "STUB_FAIL_STAGE": "1"},
            timeout=60,
        )
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        # Previous webroot (with the edited page) is back in place.
        self.assertEqual(
            (self.opt / "littlelink" / "index.html").read_text(), "<html>edited</html>"
        )


if __name__ == "__main__":
    unittest.main()

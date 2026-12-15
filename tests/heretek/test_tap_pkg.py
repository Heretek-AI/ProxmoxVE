#!/usr/bin/env python3
"""Unit tests for heretek/lib/tap-pkg.func.

Builds a fake homebrew-tap release (manifest.json + SHA256SUMS +
.tar.zst payloads) in a temp dir and drives the real bash helper against
it via a file:// base URL. Covers install, checksum-mismatch refusal,
atomic upgrade + rollback, flock contention, and name allowlists.
Requires: bash, tar, zstd, sha256sum, flock (util-linux), curl or wget.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
TAP_PKG = REPO_ROOT / "heretek" / "lib" / "tap-pkg.func"

TOOLS = ("bash", "tar", "zstd", "sha256sum", "flock")


def _have_tools() -> bool:
    if any(shutil.which(t) is None for t in TOOLS):
        return False
    return shutil.which("curl") is not None or shutil.which("wget") is not None


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_release(release_dir: Path, versions=("1.0.0", "2.0.0")) -> None:
    release_dir.mkdir(parents=True, exist_ok=True)
    packages = []
    sums_lines = []
    for version in versions:
        payload = release_dir.parent / f"payload-{version}"
        payload.mkdir(parents=True, exist_ok=True)
        (payload / "mytool.txt").write_text(f"mytool {version} payload\n")
        artifact = release_dir / f"mytool-{version}-x86_64.tar.zst"
        # tar | zstd pipeline without a shell:
        with artifact.open("wb") as fh:
            tar_proc = subprocess.Popen(
                ["tar", "-cf", "-", "-C", str(payload), "."],
                stdout=subprocess.PIPE,
            )
            try:
                zstd_proc = subprocess.run(
                    ["zstd", "-q", "-c"],
                    stdin=tar_proc.stdout,
                    stdout=fh,
                    check=True,
                )
            finally:
                if tar_proc.stdout is not None:
                    tar_proc.stdout.close()
            tar_proc.wait()
            assert zstd_proc.returncode == 0
        digest = _sha256(artifact)
        sums_lines.append(f"{digest}  {artifact.name}\n")
        packages.append(
            {
                "name": "mytool",
                "version": version,
                "arch": "x86_64",
                "sha256": digest,
                "file": artifact.name,
            }
        )
    (release_dir / "SHA256SUMS").write_text("".join(sums_lines))
    (release_dir / "manifest.json").write_text(
        json.dumps({"schema": 1, "packages": packages}, indent=2)
    )


class TapPkgTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not _have_tools():
            raise unittest.SkipTest(
                f"requires tools: {TOOLS} plus curl/wget; missing: "
                + ", ".join(t for t in TOOLS if shutil.which(t) is None)
            )

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="heretek-tap-test-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.release = self.tmp / "release"
        self.root = self.tmp / "root"
        self.cache = self.tmp / "cache"
        build_release(self.release)
        self.root.mkdir(parents=True, exist_ok=True)

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        env.update(
            {
                "TAP_RELEASE_BASE": f"file://{self.release}",
                "TAP_ROOT": str(self.root),
                "TAP_CACHE_DIR": str(self.cache),
            }
        )
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            env=env,
            timeout=120,
        )

    def source_and(self, body: str) -> str:
        return f'source "{TAP_PKG}"\n{body}'

    def current_text(self) -> str:
        return (self.root / "mytool" / "current" / "mytool.txt").read_text().strip()

    def test_install(self):
        r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")
        link = (self.root / "mytool" / "current").resolve()
        self.assertTrue(str(link).endswith("versions/1.0.0-x86_64"))

    def test_install_latest_resolves_from_manifest(self):
        r = self.run_bash(self.source_and("tap_pkg_install mytool latest x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 2.0.0 payload")

    def test_checksum_mismatch_refuses(self):
        sums = self.release / "SHA256SUMS"
        text = sums.read_text()
        sums.write_text(
            text.replace("mytool-2.0.0", "mytool-2.0.0").replace(
                text.splitlines()[1][:4], "0000", 1
            )
            if len(text.splitlines()) > 1
            else text
        )
        # Corrupt exactly the 2.0.0 line's digest (keep manifest intact so
        # SHA256SUMS-vs-manifest mismatch is what fires).
        lines = sums.read_text().splitlines(True)
        fixed = []
        for line in lines:
            if "2.0.0" in line:
                line = "0" + line[1:]
            fixed.append(line)
        sums.write_text("".join(fixed))
        r = self.run_bash(self.source_and("tap_pkg_install mytool 2.0.0 x86_64"))
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("mismatch", (r.stdout + r.stderr).lower())
        self.assertFalse((self.root / "mytool" / "current").exists())

    def test_atomic_upgrade_and_rollback(self):
        r = self.run_bash(
            self.source_and(
                "tap_pkg_install mytool 1.0.0 x86_64 && "
                "tap_pkg_update mytool 2.0.0 x86_64 && "
                "tap_pkg_rollback mytool"
            )
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.current_text(), "mytool 1.0.0 payload")
        previous = (self.root / "mytool" / ".previous").read_text().strip()
        self.assertEqual(previous, "2.0.0-x86_64")

    def test_rollback_without_previous_fails(self):
        r = self.run_bash(self.source_and("tap_pkg_rollback mytool"))
        self.assertNotEqual(r.returncode, 0)

    def test_traversal_name_refused(self):
        r = self.run_bash(self.source_and('tap_pkg_install "../evil" 1.0.0 x86_64'))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("invalid package name", r.stderr)

    def test_invalid_version_refused(self):
        r = self.run_bash(self.source_and('tap_pkg_install mytool "../../etc" x86_64'))
        self.assertNotEqual(r.returncode, 0)

    def test_install_fails_when_current_is_real_directory(self):
        # Regression: a real directory at `current` (the old Crucible
        # fallback layout) cannot be replaced by the atomic symlink swap.
        # The install must report failure instead of claiming success while
        # the old directory stays active.
        pkg_dir = self.root / "mytool"
        (pkg_dir / "current").mkdir(parents=True, exist_ok=True)
        (pkg_dir / "current" / "stale.txt").write_text("stale\n")
        r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((pkg_dir / "current" / "stale.txt").read_text(), "stale\n")
        self.assertFalse((pkg_dir / "current").is_symlink())

    def test_flock_contention_refused_then_succeeds(self):
        # Pre-create the lock file's directory the way the helper does.
        (self.root / "mytool").mkdir(parents=True, exist_ok=True)
        lock = self.root / "mytool" / ".update.lock"
        holder = subprocess.Popen(
            ["bash", "-c", f'exec 9>"{lock}"; flock -x 9; sleep 5'],
        )
        try:
            import time

            time.sleep(0.7)
            r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
            self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("locked", (r.stdout + r.stderr).lower())
        finally:
            holder.terminate()
            holder.wait(timeout=10)
        r = self.run_bash(self.source_and("tap_pkg_install mytool 1.0.0 x86_64"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for CodeRabbit thread on PR #824 (ZNC).

The previous-package rollback archive used to live in the updater's
tmpdir, which the EXIT trap deletes. Once Debian's indexes superseded
the installed version, re-downloading it for rollback failed and every
update refused. The fix retains one verified archive of the installed
version outside tmpdir and refreshes it after each successful update.
"""

from __future__ import annotations
import hashlib, os, re, stat, subprocess, tempfile, unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL = REPO_ROOT / "install" / "znc-install.sh"
OLD = "1.9.1-2"
NEW = "1.9.2-1"
NEWER = "1.9.3-1"


def deb_content(version):
    return f"ZNCFakeDeb version={version} arch=amd64\n".encode()


def extract_updater(text):
    m = re.search(r"<<'EOF' >/usr/local/bin/znc-update\n(.*?)\nEOF", text, re.S)
    assert m, "embedded znc-update heredoc not found"
    return m.group(1) + "\n"


FAKE_APT_GET = """#!/bin/sh
echo "apt-get $*" >> "$FAKE_LOG"
cmd="$1"; shift
case "$cmd" in
  update) exit 0 ;;
  download)
    spec=""
    for a in "$@"; do case "$a" in znc*) spec="$a" ;; esac; done
    ver="${spec#znc=}"
    if [ "$ver" = "znc" ]; then ver="$FAKE_LATEST_VERSION"; fi
    for bad in ${FAKE_UNAVAILABLE:-}; do
      if [ "$ver" = "$bad" ]; then echo "E: version not found (simulated superseded)" >&2; exit 100; fi
    done
    printf 'ZNCFakeDeb version=%s arch=amd64\\n' "$ver" > "znc_${ver}_amd64.deb"
    exit 0 ;;
  install)
    deb=""
    for a in "$@"; do deb="$a"; done
    ver="$(sed -n 's/.*version=\\([^ ]*\\).*/\\1/p' "$deb" | head -n 1)"
    if [ -n "${FAKE_FAIL_VERSION:-}" ] && [ "$ver" = "$FAKE_FAIL_VERSION" ]; then
      echo "simulated install failure for $ver" >&2; exit 1
    fi
    printf '%s' "$ver" > "$FAKE_STATE_DIR/installed"
    exit 0 ;;
  *) echo "unexpected apt-get $cmd" >&2; exit 1 ;;
esac
"""
FAKE_APT_CACHE = """#!/bin/sh
# apt-cache show znc: one stanza per FAKE_INDEX_VERSIONS entry, SHA256
# computed exactly as the updater will compute it over the fake deb.
for v in ${FAKE_INDEX_VERSIONS:-}; do
  h="$(printf 'ZNCFakeDeb version=%s arch=amd64\\n' "$v" | sha256sum | awk '{print $1}')"
  printf 'Package: znc\\nVersion: %s\\nSHA256: %s\\n\\n' "$v" "$h"
done
exit 0
"""
FAKE_DPKG_QUERY = """#!/bin/sh
if [ -f "$FAKE_STATE_DIR/installed" ]; then cat "$FAKE_STATE_DIR/installed"; exit 0; fi
exit 1
"""
FAKE_DPKG_DEB = """#!/bin/sh
# dpkg-deb -f <file> Version
f=""
for a in "$@"; do case "$a" in -f) ;; Version) ;; *) f="$a" ;; esac; done
[ -n "$f" ] && [ -f "$f" ] || exit 1
sed -n 's/.*version=\\([^ ]*\\).*/\\1/p' "$f" | head -n 1
"""
FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  is-active) if [ "${FAKE_ACTIVE:-0}" = "1" ]; then exit 0; else exit 3; fi ;;
  start) if [ "${FAKE_START_FAIL:-0}" = "1" ]; then echo "simulated start fail" >&2; exit 1; fi; exit 0 ;;
  stop) exit 0 ;;
esac
exit 0
"""


class ZncRetainTests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL.read_text(encoding="utf-8")
        self.helper_src = extract_updater(self.install)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.state = root / "state"
        self.state.mkdir()
        self.varlib = root / "var-lib-znc"
        self.varlib.mkdir()
        self.retained_dir = self.varlib / "rollback"
        self.log = root / "calls.log"
        self.log.write_text("")
        for name, body in (
            ("apt-get", FAKE_APT_GET),
            ("apt-cache", FAKE_APT_CACHE),
            ("dpkg-query", FAKE_DPKG_QUERY),
            ("dpkg-deb", FAKE_DPKG_DEB),
            ("systemctl", FAKE_SYSTEMCTL),
        ):
            p = self.bin / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)
        src = self.helper_src.replace("/var/lib/znc", str(self.varlib))
        self.helper = root / "znc-update"
        self.helper.write_text(src)
        self.helper.chmod(0o755)

    def set_installed(self, version):
        if version is None:
            (self.state / "installed").unlink(missing_ok=True)
        else:
            (self.state / "installed").write_text(version)

    def installed(self):
        p = self.state / "installed"
        return p.read_text() if p.exists() else None

    def seed_retained(self, version, corrupt=False):
        self.retained_dir.mkdir(parents=True, exist_ok=True)
        data = deb_content(version)
        (self.retained_dir / "previous.deb").write_bytes(data)
        digest = hashlib.sha256(b"tampered" if corrupt else data).hexdigest()
        (self.retained_dir / "previous.deb.sha256").write_text(digest + "\n")

    def retained_version(self):
        p = self.retained_dir / "previous.deb"
        if not p.exists():
            return None
        m = re.search(rb"version=([^ ]+)", p.read_bytes())
        return m.group(1).decode() if m else None

    def run_updater(self, *args, **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env["FAKE_STATE_DIR"] = str(self.state)
        env["FAKE_LATEST_VERSION"] = NEW
        env["FAKE_INDEX_VERSIONS"] = f"{OLD} {NEW}"
        for k, v in env_extra.items():
            env[k] = v
        return subprocess.run(
            ["bash", str(self.helper), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def log_text(self):
        return self.log.read_text()

    def test_retained_archive_used_when_old_version_superseded(self):
        # Installed OLD is no longer downloadable (Debian superseded
        # it) but a verified retained archive exists: the update to
        # NEW must proceed WITHOUT re-downloading OLD, and afterwards
        # the retained slot must hold NEW for the next update.
        self.set_installed(OLD)
        self.seed_retained(OLD)
        r = self.run_updater(
            FAKE_UNAVAILABLE=OLD, FAKE_INDEX_VERSIONS=NEW, FAKE_LATEST_VERSION=NEW
        )
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out)
        self.assertEqual(self.installed(), NEW)
        self.assertNotIn(f"znc={OLD}", self.log_text())
        self.assertEqual(self.retained_version(), NEW)
        recorded = (self.retained_dir / "previous.deb.sha256").read_text().split()[0]
        actual = hashlib.sha256(
            (self.retained_dir / "previous.deb").read_bytes()
        ).hexdigest()
        self.assertEqual(recorded, actual)

    def test_archive_retained_after_install_enables_next_update(self):
        # Fresh install retains NEW; a later update to NEWER must
        # succeed even though NEW is by then superseded/undownloadable.
        self.set_installed(None)
        r1 = self.run_updater()
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertEqual(self.installed(), NEW)
        self.assertEqual(self.retained_version(), NEW)
        self.log.write_text("")
        r2 = self.run_updater(
            FAKE_UNAVAILABLE=NEW,
            FAKE_INDEX_VERSIONS=NEWER,
            FAKE_LATEST_VERSION=NEWER,
        )
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertEqual(self.installed(), NEWER)
        self.assertNotIn(f"znc={NEW}", self.log_text())
        self.assertEqual(self.retained_version(), NEWER)

    def test_refusal_when_no_retained_and_old_not_downloadable(self):
        # Neither retained archive nor download: refuse BEFORE any
        # install attempt, leaving the installed version untouched.
        self.set_installed(OLD)
        r = self.run_updater(
            FAKE_UNAVAILABLE=OLD, FAKE_INDEX_VERSIONS=NEW, FAKE_LATEST_VERSION=NEW
        )
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertIn("could not preserve previous", out)
        self.assertEqual(self.installed(), OLD)
        self.assertNotIn("apt-get install", self.log_text())

    def test_corrupt_retained_not_trusted_falls_back_to_download(self):
        # Retained archive whose recorded hash does not match must
        # not be used; the updater falls back to downloading OLD
        # (available here) and succeeds.
        self.set_installed(OLD)
        self.seed_retained(OLD, corrupt=True)
        r = self.run_updater()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.installed(), NEW)
        self.assertIn(f"znc={OLD}", self.log_text())
        self.assertEqual(self.retained_version(), NEW)

    def test_failed_install_rolls_back_with_retained_archive(self):
        # NEW fails to install; rollback must install the retained
        # OLD archive (OLD itself is no longer downloadable) and the
        # installed version must be OLD again afterwards.
        self.set_installed(OLD)
        self.seed_retained(OLD)
        r = self.run_updater(
            FAKE_UNAVAILABLE=OLD,
            FAKE_INDEX_VERSIONS=NEW,
            FAKE_LATEST_VERSION=NEW,
            FAKE_FAIL_VERSION=NEW,
            FAKE_ACTIVE="1",
        )
        out = r.stdout + r.stderr
        self.assertNotEqual(r.returncode, 0, out)
        self.assertEqual(self.installed(), OLD)
        self.assertIn(
            "rollback", self.retained_dir.as_posix().split("/")[-1] + " " + out.lower()
        )
        self.assertIn("previous.deb", self.log_text())
        # Retained slot still holds the (still installed) OLD archive.
        self.assertEqual(self.retained_version(), OLD)

    def test_static_retention_outside_tmpdir(self):
        self.assertIn('RETAINED_DIR="/var/lib/znc/rollback"', self.helper_src)
        self.assertIn("retained_matches_installed", self.helper_src)
        self.assertIn('retain_archive "${deb}"', self.helper_src)


if __name__ == "__main__":
    unittest.main()

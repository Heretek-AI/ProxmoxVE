#!/usr/bin/env python3
"""Regression tests for CodeRabbit thread on PR #812 (WAHA).

The generated waha-update.src updater deleted the `.pre-update`
compose backup before `docker compose pull`, so a failed pull left
the new (uncached) image pin in place: the next restart would
remove the running container and fail to start WAHA until the
registry returned. Fix: keep the backup until the pull succeeds
and restore the previous compose file when the pull fails.

The tests extract the UPDATEEOF heredoc from the installer and run
it sandboxed with curl/dpkg/docker faked.
"""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_PATH = REPO_ROOT / "install" / "waha-install.sh"

OLD_PIN = "devlikeapro/waha:noweb-2026.11.1@sha256:" + "c" * 64
NEW_PIN = "devlikeapro/waha:noweb-2027.1.0@sha256:" + "a" * 64

FAKE_INSTALLER_SRC = (
    'WAHA_VERSION="2027.1.0"\n'
    'WAHA_IMAGE_AMD64="devlikeapro/waha:noweb-${WAHA_VERSION}@sha256:'
    + "a"
    * 64
    + '"\n'
    'WAHA_IMAGE_ARM64="devlikeapro/waha:noweb-arm-${WAHA_VERSION}@sha256:'
    + "b" * 64
    + '"\n'
)

FAKE_CURL = """#!/usr/bin/env bash
cat "$FAKE_INSTALLER_SRC_FILE"
"""

FAKE_DPKG = """#!/usr/bin/env bash
echo amd64
"""

FAKE_DOCKER = """#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_STATE_DIR/calls.log"
if [[ "$*" == *"compose config"* ]]; then exit 0; fi
if [[ "$*" == *"compose pull"* ]]; then exit "${FAKE_DOCKER_PULL_EXIT:-0}"; fi
if [[ "$*" == *"compose up"* ]]; then exit 0; fi
exit 0
"""


def extract_updater(text: str) -> str:
    start = text.index("<<'UPDATEEOF'\n") + len("<<'UPDATEEOF'\n")
    end = text.index("\nUPDATEEOF\n", start)
    return text[start:end] + "\n"


class WahaImageUpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        for name, content in [
            ("curl", FAKE_CURL),
            ("dpkg", FAKE_DPKG),
            ("docker", FAKE_DOCKER),
        ]:
            p = self.bin_dir / name
            p.write_text(content, encoding="utf-8")
            p.chmod(p.stat().st_mode | stat.S_IXUSR)

        self.src_file = self.root / "fake-installer.sh"
        self.src_file.write_text(FAKE_INSTALLER_SRC, encoding="utf-8")

        self.app = self.root / "opt/waha"
        self.app.mkdir(parents=True)
        self.compose = self.app / "docker-compose.yml"
        self.compose.write_text(
            "services:\n  waha:\n    image: " + OLD_PIN + "\n",
            encoding="utf-8",
        )

        block = extract_updater(INSTALL_PATH.read_text(encoding="utf-8"))
        block = block.replace("/opt/waha", str(self.app))
        self.updater = self.root / "waha-update.src"
        self.updater.write_text(block, encoding="utf-8")

    def _run(self, pull_exit: str):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '')}"
        env["FAKE_STATE_DIR"] = str(self.state)
        env["FAKE_INSTALLER_SRC_FILE"] = str(self.src_file)
        env["FAKE_DOCKER_PULL_EXIT"] = pull_exit
        return subprocess.run(
            ["bash", str(self.updater)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def test_failed_pull_restores_previous_image_pin(self):
        result = self._run("1")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        compose_text = self.compose.read_text(encoding="utf-8")
        self.assertIn(OLD_PIN, compose_text)
        self.assertNotIn(NEW_PIN, compose_text)
        self.assertFalse(Path(str(self.compose) + ".pre-update").exists())

    def test_successful_pull_keeps_new_pin_and_drops_backup(self):
        result = self._run("0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        compose_text = self.compose.read_text(encoding="utf-8")
        self.assertIn(NEW_PIN, compose_text)
        self.assertFalse(Path(str(self.compose) + ".pre-update").exists())
        calls = (self.state / "calls.log").read_text(encoding="utf-8")
        self.assertIn("docker compose pull", calls)
        self.assertIn("docker compose up", calls)


if __name__ == "__main__":
    unittest.main()

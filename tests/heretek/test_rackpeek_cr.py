#!/usr/bin/env python3
"""Regression tests for the CodeRabbit thread on PR #718 (RackPeek).

update_script stopped the service, backed up the Compose file, rewrote the
image tag and ran `docker compose pull`. If the pull failed, catch_errors
(set -E) exited before the restart lines, leaving the working installation
stopped, and the Compose file already pointed at the new (unpulled) tag.

Fix: back up first, pull the candidate image before stopping the service,
and on any post-stop failure restore the original Compose file and restart
the working installation.

The shell tests extract update_script() from ct/rackpeek.sh and run it
against fake systemctl/docker/curl/jq stubs in a temp sandbox. No network,
root or Proxmox host is required.
"""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "rackpeek.sh"

FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  stop)
    printf '0\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
  start)
    fails="$(cat "$FAKE_STATE_DIR/start_fails" 2>/dev/null || echo 0)"
    if [ "$fails" -gt 0 ]; then
      printf '%s\\n' "$((fails - 1))" > "$FAKE_STATE_DIR/start_fails"
      echo "Failed to start rackpeek.service: simulated failure" >&2
      exit 1
    fi
    printf '1\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
esac
exit 0
"""

FAKE_DOCKER = """#!/bin/sh
echo "docker $*" >> "$FAKE_LOG"
if [ "${FAKE_PULL_FAIL:-0}" = "1" ]; then
  echo "Error response from daemon: simulated pull failure" >&2
  exit 1
fi
exit 0
"""

FAKE_CURL = """#!/bin/sh
printf '%s\\n' '{"tag_name":"RackPeek-v1.2.3"}'
exit 0
"""

FAKE_JQ = """#!/bin/sh
printf '%s\\n' 'RackPeek-v1.2.3'
exit 0
"""

DRIVER_PREAMBLE = """#!/usr/bin/env bash
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO $*"; }
msg_ok() { echo "OK $*"; }
msg_error() { echo "ERROR $*" >&2; }
STD=""
APP="RackPeek"
"""

ORIGINAL_COMPOSE = """services:
  rackpeek:
    image: aptacode/rackpeek:v0.9.0
    container_name: rackpeek
"""


def extract_update_script(ct_text: str) -> str:
    start = ct_text.index("function update_script() {")
    end = ct_text.index("\n}\n", start) + len("\n}\n")
    return ct_text[start:end]


class RackPeekUpdateBehaviorTests(unittest.TestCase):
    """Run the extracted update_script against fake systemctl/docker stubs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.state_dir = root / "state"
        self.state_dir.mkdir()
        (self.state_dir / "active").write_text("1\n", encoding="utf-8")
        (self.state_dir / "start_fails").write_text("0\n", encoding="utf-8")
        self.opt_dir = root / "opt" / "rackpeek"
        self.opt_dir.mkdir(parents=True)
        self.compose = self.opt_dir / "docker-compose.yml"
        self.compose.write_text(ORIGINAL_COMPOSE, encoding="utf-8")
        self.backup = root / "rackpeek_compose_backup"
        self.log = root / "calls.log"
        self.log.write_text("", encoding="utf-8")

        for name, body in (
            ("systemctl", FAKE_SYSTEMCTL),
            ("docker", FAKE_DOCKER),
            ("curl", FAKE_CURL),
            ("jq", FAKE_JQ),
        ):
            stub = self.bin_dir / name
            stub.write_text(body, encoding="utf-8")
            stub.chmod(stub.stat().st_mode | stat.S_IEXEC)

        func = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        func = func.replace("/opt/rackpeek_compose_backup", str(self.backup))
        func = func.replace("/opt/rackpeek", str(self.opt_dir))
        self.driver = root / "driver.sh"
        self.driver.write_text(
            DRIVER_PREAMBLE + func + "\nupdate_script\n", encoding="utf-8"
        )

    def run_update(self, **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env["FAKE_STATE_DIR"] = str(self.state_dir)
        for key, value in env_extra.items():
            env[key] = value
        return subprocess.run(
            ["bash", "-e", str(self.driver)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def set_active(self, value):
        (self.state_dir / "active").write_text(f"{value}\n", encoding="utf-8")

    def set_start_fails(self, value):
        (self.state_dir / "start_fails").write_text(f"{value}\n", encoding="utf-8")

    def is_active(self):
        return (self.state_dir / "active").read_text(encoding="utf-8").strip() == "1"

    def calls_log(self):
        return self.log.read_text(encoding="utf-8")

    def compose_text(self):
        return self.compose.read_text(encoding="utf-8")

    def test_failed_pull_never_stops_service_and_restores_compose(self):
        self.set_active(1)
        result = self.run_update(FAKE_PULL_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("docker compose pull", self.calls_log())
        self.assertNotIn(
            "systemctl stop rackpeek",
            self.calls_log(),
            "candidate must be pulled before the service is stopped",
        )
        self.assertEqual(self.compose_text(), ORIGINAL_COMPOSE)
        self.assertTrue(self.is_active())

    def test_failed_start_restores_compose_and_restarts_old_image(self):
        self.set_active(1)
        self.set_start_fails(1)
        result = self.run_update(FAKE_PULL_FAIL="0")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        log = self.calls_log()
        # Pull happened before the stop, and the failed first start was
        # followed by a rollback restart.
        self.assertLess(
            log.index("docker compose pull"), log.index("systemctl stop rackpeek")
        )
        self.assertEqual(log.count("systemctl start rackpeek"), 2)
        self.assertEqual(self.compose_text(), ORIGINAL_COMPOSE)
        self.assertTrue(self.is_active())

    def test_successful_update_pulls_before_stop_and_starts(self):
        self.set_active(1)
        result = self.run_update(FAKE_PULL_FAIL="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.calls_log()
        self.assertLess(
            log.index("docker compose pull"), log.index("systemctl stop rackpeek")
        )
        self.assertLess(
            log.index("systemctl stop rackpeek"),
            log.index("systemctl start rackpeek"),
        )
        self.assertIn("aptacode/rackpeek:v1.2.3", self.compose_text())
        self.assertTrue(self.is_active())


if __name__ == "__main__":
    unittest.main()

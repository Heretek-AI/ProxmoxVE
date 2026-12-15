#!/usr/bin/env python3
"""Regression tests for the CodeRabbit threads on PR #718 (RackPeek).

Round 1: update_script stopped the service, backed up the Compose file,
rewrote the image tag and ran `docker compose pull`. If the pull failed,
catch_errors (set -E) exited before the restart lines, leaving the working
installation stopped, and the Compose file already pointed at the new
(unpulled) tag. Fix: back up first, pull the candidate image before
stopping the service, and on any post-stop failure restore the original
Compose file and restart the working installation.

Round 2:
- If both installs use `latest`, restoring the Compose file does not
  restore the original image (the pull retargets the tag). Fix: resolve
  the running container's image ID before pulling and pin it in the
  rollback backup.
- Failed recovery printed unconditional success. Fix: check the config
  restore and the restart; print "Restarted Service" only on success.
- Type=simple start returns before Compose/RackPeek is up, so a
  candidate that fails during startup was reported as a successful
  update. Fix: a bounded loopback reachability probe gates both the
  success path and the rollback restart; on probe failure the candidate
  is stopped and rolled back.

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
    # Simulated Compose boundary: systemd start consumes the live
    # Compose file here, so an invalid image reference (e.g. a
    # sha256:... tag with a second colon) fails the start for every
    # caller, including all rollback restarts.
    if [ -n "${FAKE_COMPOSE_FILE:-}" ] && [ -f "$FAKE_COMPOSE_FILE" ]; then
      _img="$(sed -n 's/.*image:[[:space:]]*//p' "$FAKE_COMPOSE_FILE" | head -n 1 | tr -d ' \\r')"
      case "$_img" in
        aptacode/rackpeek:*)
          _ref_tag="${_img#aptacode/rackpeek:}"
          case "$_ref_tag" in
            *:*|*/*|"")
              echo "Error parsing reference: $_img is not a valid repository/tag" >&2
              exit 1
              ;;
          esac
          ;;
      esac
    fi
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
case "$1" in
  inspect)
    if [ "${FAKE_INSPECT_FAIL:-0}" = "1" ]; then
      echo "Error: No such object: rackpeek" >&2
      exit 1
    fi
    printf 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n'
    exit 0
    ;;
  tag)
    # Emulate: docker tag <id> aptacode/rackpeek:<valid-tag>
    case "${3:-}" in
      aptacode/rackpeek:*) ;;
      *) echo "Error: invalid reference format" >&2; exit 1 ;;
    esac
    _tag="${3#aptacode/rackpeek:}"
    case "$_tag" in
      *:*|*/*) echo "Error: invalid reference format" >&2; exit 1 ;;
    esac
    if [ "${FAKE_TAG_FAIL:-0}" = "1" ]; then
      echo "Error: simulated tag failure" >&2
      exit 1
    fi
    printf '%s\\n' "$3" >> "$FAKE_STATE_DIR/tags"
    exit 0
    ;;
  compose)
    # Simulated Compose boundary: read the live compose file (cwd is
    # /opt/rackpeek in the driver) and reject an invalid image
    # reference on pull/up — e.g. aptacode/rackpeek:sha256:... whose
    # tag contains a forbidden second colon. The candidate-pull
    # failure knob applies only to the pull of the NEW tag.
    _img="$(sed -n 's/.*image:[[:space:]]*//p' ./docker-compose.yml 2>/dev/null | head -n 1 | tr -d ' \\r')"
    case "$_img" in
      aptacode/rackpeek:*)
        _ref_tag="${_img#aptacode/rackpeek:}"
        case "$_ref_tag" in
          *:*|*/*|"")
            echo "Error parsing reference: $_img is not a valid repository/tag" >&2
            exit 1
            ;;
        esac
        ;;
      "")
        echo "Error: no image reference in compose" >&2
        exit 1
        ;;
    esac
    if [ "$2" = "pull" ] && [ "${FAKE_PULL_FAIL:-0}" = "1" ]; then
      echo "Error response from daemon: simulated pull failure" >&2
      exit 1
    fi
    exit 0
    ;;
esac
exit 0
"""

FAKE_CURL = """#!/bin/sh
echo "curl $*" >> "$FAKE_LOG"
case " $* " in
  *api.github.com*)
    printf '%s\\n' '{"tag_name":"RackPeek-v1.2.3"}'
    ;;
  *)
    # The loopback reachability probe is the only other curl call.
    if [ "${FAKE_PROBE_FAIL:-0}" = "1" ]; then
      echo "curl: (7) Failed to connect: simulated unreachable app" >&2
      exit 7
    fi
    printf 'rackpeek-ok\\n'
    ;;
esac
exit 0
"""

FAKE_SLEEP = """#!/bin/sh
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
msg_warn() { echo "WARN $*" >&2; }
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
            ("sleep", FAKE_SLEEP),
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
        env["FAKE_COMPOSE_FILE"] = str(self.compose)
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

    def assertPinnedToPreviousImage(self):
        text = self.compose_text()
        # Valid local rollback tag for the captured image ID
        # (sha256:aaaa... -> rollback-aaaaaaaaaaaa); the forbidden
        # aptacode/rackpeek:sha256:... form must never appear.
        self.assertIn(
            "aptacode/rackpeek:rollback-" + "a" * 12,
            text,
            "rollback must pin a valid local tag for the pre-pull image, "
            "not the mutable tag and not image:sha256:...",
        )
        self.assertNotIn("aptacode/rackpeek:sha256:", text)
        self.assertNotIn("aptacode/rackpeek:v1.2.3", text)
        self.assertNotIn("aptacode/rackpeek:v0.9.0", text)
        # The tag was actually created for the captured image ID, and
        # the simulated Compose boundary accepts the rollback file:
        # validate its image reference the same way `docker compose`
        # would (a second colon in the tag is invalid).
        tags = (self.state_dir / "tags").read_text(encoding="utf-8")
        self.assertIn(
            "docker tag sha256:" + "a" * 64 + " aptacode/rackpeek:rollback-" + "a" * 12,
            self.calls_log(),
        )
        self.assertIn("aptacode/rackpeek:rollback-" + "a" * 12, tags)
        image_lines = [
            ln.split("image:", 1)[1].strip()
            for ln in text.splitlines()
            if "image:" in ln
        ]
        self.assertEqual(len(image_lines), 1, image_lines)
        ref = image_lines[0]
        self.assertTrue(ref.startswith("aptacode/rackpeek:"), ref)
        tag = ref.split(":", 1)[1]
        # Split once more on the repository separator only: a valid
        # tag contains no further colon or slash.
        repo, _, tag_part = ref.rpartition(":")
        self.assertEqual(repo, "aptacode/rackpeek", ref)
        self.assertNotIn(":", tag_part, f"invalid Docker reference: {ref}")
        self.assertNotIn("/", tag_part, f"invalid Docker reference: {ref}")
        self.assertRegex(tag_part, r"^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$")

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
        self.assertPinnedToPreviousImage()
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
        self.assertPinnedToPreviousImage()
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

    def test_running_image_id_captured_before_pull_and_pinned_in_backup(self):
        result = self.run_update(FAKE_PULL_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        log = self.calls_log()
        self.assertLess(
            log.index("docker inspect"),
            log.index("docker compose pull"),
            "running image ID must be captured before the candidate pull retargets latest",
        )
        self.assertLess(
            log.index("docker inspect"),
            log.index("docker tag sha256:"),
        )
        self.assertLess(
            log.index("docker tag sha256:"),
            log.index("docker compose pull"),
            "valid rollback tag must exist before the candidate pull",
        )
        self.assertPinnedToPreviousImage()

    def test_failed_rollback_tag_keeps_original_backup_not_invalid_ref(self):
        # If docker tag fails, no invalid sha256: reference is written;
        # the backup keeps its original tag and recovery still runs.
        self.set_active(1)
        result = self.run_update(FAKE_PULL_FAIL="1", FAKE_TAG_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        text = self.compose_text()
        self.assertIn("aptacode/rackpeek:v0.9.0", text)
        self.assertNotIn("aptacode/rackpeek:sha256:", text)
        self.assertNotIn("aptacode/rackpeek:rollback-", text)
        self.assertIn("Failed to create rollback tag", result.stdout + result.stderr)

    def test_failed_recovery_start_is_reported_not_unconditional_success(self):
        self.set_active(1)
        # Every historical start fails, including the rollback restart.
        self.set_start_fails(10)
        result = self.run_update(FAKE_PULL_FAIL="0")
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Restarted Service", out)
        self.assertNotIn("Updated successfully!", out)
        self.assertIn("Failed to restart", out)

    def test_unreachable_candidate_is_stopped_and_rolled_back(self):
        self.set_active(1)
        result = self.run_update(FAKE_PULL_FAIL="0", FAKE_PROBE_FAIL="1")
        out = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Updated successfully!", out)
        self.assertNotIn("Restarted Service", out)
        self.assertIn("did not become reachable", out)
        # Initial stop plus the candidate stop before rollback.
        self.assertGreaterEqual(self.calls_log().count("systemctl stop rackpeek"), 2)
        self.assertPinnedToPreviousImage()


if __name__ == "__main__":
    unittest.main()

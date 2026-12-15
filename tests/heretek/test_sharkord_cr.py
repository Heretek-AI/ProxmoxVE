#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #715 (Sharkord).

1. ct/sharkord.sh stopped the service, ran sharkord-update unguarded, then
   started the service. If the download/checksum failed, catch_errors
   exited before the start, leaving the working installation offline.
   Fix: on updater failure, restart the preserved binary and return the
   failure.
2. sharkord-update writes the new tag to the version marker before the
   caller starts the new binary. If that start fails (e.g. start-limit-hit),
   a retry sees "no update available" and never starts the service.
   Fix: when check_for_gh_release reports no update (rc=1) but the service
   is inactive, start the current binary.
3. The completion message unconditionally pointed at /root/sharkord.creds,
   which the installer does not create when token capture times out.
   Fix: the message names the journal fallback.
4. The credentials file was written via a subshell redirection that the
   shell opens before the subshell's `umask 077` executes, so with an
   inherited umask of 022 the mode-600 claim in sharkord.json was false.
   Fix: create the file at mode 600 before writing into it.
5. A release-check failure (e.g. curl 6 on DNS failure, 22 on HTTP error)
   was captured but neither branch handled it: the bare exit returned 0
   without any update check having completed. Fix: exit with the
   propagated rc, preserving the rc=1 no-update recovery.

The shell tests extract update_script() / the credentials block from the
production scripts and run them against fake systemctl / updater stubs in
a temp sandbox. No network, root or Proxmox host is required.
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
CT_PATH = REPO_ROOT / "ct" / "sharkord.sh"
INSTALL_PATH = REPO_ROOT / "install" / "sharkord-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "sharkord.json"

FAKE_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "$FAKE_LOG"
case "$1" in
  is-active)
    if [ "$(cat "$FAKE_STATE_DIR/active" 2>/dev/null)" = "1" ]; then exit 0; fi
    exit 3
    ;;
  stop)
    printf '0\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
  start)
    printf '1\\n' > "$FAKE_STATE_DIR/active"
    exit 0
    ;;
esac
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
APP="Sharkord"
CHECK_UPDATE_RELEASE="v9.9.9"
check_for_gh_release() { return "${FAKE_CHECK_RC:-0}"; }
"""


def extract_update_script(ct_text: str) -> str:
    start = ct_text.index("function update_script() {")
    end = ct_text.index("\n}\n", start) + len("\n}\n")
    return ct_text[start:end]


def extract_creds_block(install_text: str) -> str:
    start = install_text.index("# --- sharkord-creds-start ---")
    end = install_text.index("# --- sharkord-creds-end ---") + len(
        "# --- sharkord-creds-end ---"
    )
    return install_text[start:end]


class SharkordMetadataTests(unittest.TestCase):
    def test_completion_message_mentions_journal_fallback(self):
        ct_text = CT_PATH.read_text(encoding="utf-8")
        self.assertIn("journalctl -u sharkord", ct_text)
        self.assertIn("/root/sharkord.creds", ct_text)

    def test_json_mode_claim_matches_enforced_install(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("mode 600", notes)
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        # The 600 mode must be enforced at file creation, not merely claimed.
        self.assertIn("install -m 0600", extract_creds_block(install_text))


class SharkordUpdateBehaviorTests(unittest.TestCase):
    """Run the extracted update_script against fake systemctl/updater stubs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.state_dir = root / "state"
        self.state_dir.mkdir()
        (self.state_dir / "active").write_text("1\n", encoding="utf-8")
        self.opt_dir = root / "opt" / "sharkord"
        self.opt_dir.mkdir(parents=True)
        self.binary = self.opt_dir / "sharkord"
        self.binary.write_text("old sharkord binary\n", encoding="utf-8")
        self.binary.chmod(0o755)
        self.updater = root / "sharkord-update"
        self.updater.write_text(
            "#!/bin/sh\n"
            'echo "sharkord-update $*" >> "$FAKE_LOG"\n'
            'if [ "${FAKE_UPDATER_FAIL:-0}" = "1" ]; then\n'
            '  echo "curl: (22) simulated download failure" >&2\n'
            "  exit 22\n"
            "fi\n"
            "printf 'new sharkord binary\\n' > \"$FAKE_SHARKORD_BIN\"\n"
            "exit 0\n",
            encoding="utf-8",
        )
        self.updater.chmod(self.updater.stat().st_mode | stat.S_IEXEC)
        self.log = root / "calls.log"
        self.log.write_text("", encoding="utf-8")

        systemctl = self.bin_dir / "systemctl"
        systemctl.write_text(FAKE_SYSTEMCTL, encoding="utf-8")
        systemctl.chmod(systemctl.stat().st_mode | stat.S_IEXEC)

        func = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        func = func.replace("/opt/sharkord", str(self.opt_dir))
        func = func.replace("/usr/local/bin/sharkord-update", str(self.updater))
        self.driver = root / "driver.sh"
        self.driver.write_text(
            DRIVER_PREAMBLE + func + "\nupdate_script\n", encoding="utf-8"
        )

    def run_update(self, **env_extra):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["FAKE_LOG"] = str(self.log)
        env["FAKE_STATE_DIR"] = str(self.state_dir)
        env["FAKE_SHARKORD_BIN"] = str(self.binary)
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

    def is_active(self):
        return (self.state_dir / "active").read_text(encoding="utf-8").strip() == "1"

    def calls_log(self):
        return self.log.read_text(encoding="utf-8")

    def test_failed_updater_restarts_preserved_binary(self):
        self.set_active(1)
        result = self.run_update(FAKE_UPDATER_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(
            self.is_active(), "preserved binary must be restarted on updater failure"
        )
        self.assertIn("systemctl start sharkord", self.calls_log())
        self.assertEqual(
            self.binary.read_text(encoding="utf-8"), "old sharkord binary\n"
        )

    def test_no_update_retry_starts_stopped_service(self):
        # A previous attempt deployed v9.9.9 (marker advanced) but the start
        # failed; a retry must start the current binary instead of no-oping.
        self.set_active(0)
        result = self.run_update(FAKE_CHECK_RC="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.is_active())
        self.assertIn("systemctl start sharkord", self.calls_log())
        self.assertNotIn("sharkord-update", self.calls_log())

    def test_no_update_leaves_running_service_running(self):
        self.set_active(1)
        result = self.run_update(FAKE_CHECK_RC="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.is_active())
        self.assertNotIn("systemctl start sharkord", self.calls_log())
        self.assertNotIn("sharkord-update", self.calls_log())

    def test_release_check_failure_propagatesExitCode(self):
        for rc in ("6", "22"):
            with self.subTest(rc=rc):
                self.set_active(0)
                result = self.run_update(FAKE_CHECK_RC=rc)
                self.assertEqual(result.returncode, int(rc), result.stderr)
                self.assertIn("Release check for Sharkord failed", result.stderr)
                # A failed check must not masquerade as the no-update
                # recovery start, and nothing may be deployed.
                self.assertNotIn("systemctl start sharkord", self.calls_log())
                self.assertNotIn("sharkord-update", self.calls_log())
                self.assertFalse(self.is_active())

    def test_successful_update_starts_service(self):
        self.set_active(1)
        result = self.run_update(FAKE_UPDATER_FAIL="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.is_active())
        self.assertEqual(
            self.binary.read_text(encoding="utf-8"), "new sharkord binary\n"
        )
        self.assertIn("sharkord-update v9.9.9", self.calls_log())
        self.assertIn("systemctl start sharkord", self.calls_log())


class SharkordCredsModeTests(unittest.TestCase):
    """The creds file must be mode 600 even under an inherited umask of 022."""

    def test_creds_file_mode_600_under_umask_022(self):
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        block = extract_creds_block(install_text)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            creds = root / "sharkord.creds"
            block = block.replace("/root/sharkord.creds", str(creds))
            driver = root / "driver.sh"
            driver.write_text(
                "#!/usr/bin/env bash\n"
                "umask 022\n"
                'OWNER_TOKEN="test-owner-token-value"\n' + block + "\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                ["bash", str(driver)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(stat.S_IMODE(creds.stat().st_mode), 0o600)
            self.assertIn(
                "test-owner-token-value",
                creds.read_text(encoding="utf-8"),
            )


if __name__ == "__main__":
    unittest.main()

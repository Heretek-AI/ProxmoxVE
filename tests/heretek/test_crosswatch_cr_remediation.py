#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #808 (CrossWatch).

1. The readiness check passed on any HTTP 200 from 127.0.0.1:8787, so
   a foreign listener on that port let a failed-to-bind update record
   completion and never retry. Fix: readiness requires the CrossWatch
   unit to be active and its main process to own the listening
   socket (procfs socket-inode match against the unit's MainPID,
   with an /proc/<pid>/exe cross-check kept as a fallback).
2. `git config --system safe.directory /opt/crosswatch` replaces the
   sole existing value and fails outright with two or more, so
   pre-existing entries were lost / registration silently skipped.
   Fix: check for the exact entry and `--add` only when absent.

The ct tests drive the extracted update_script() in a sandbox with
the absolute paths rewritten and systemctl/curl/uv/sleep faked; the
socket-ownership helper is exercised against real listening sockets
and real processes.
"""

from __future__ import annotations

import os
import re
import socket
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "crosswatch.sh"
INSTALL_PATH = REPO_ROOT / "install" / "crosswatch-install.sh"

FAKE_SYSTEMCTL = """#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_STATE_DIR/calls.log"
case "$1" in
  is-active) echo "${FAKE_SYSTEMCTL_ACTIVE:-active}" ;;
  show) echo "${FAKE_MAINPID:-424242}" ;;
esac
exit 0
"""

FAKE_CURL = """#!/usr/bin/env bash
echo "curl $*" >> "$FAKE_STATE_DIR/calls.log"
exit "${FAKE_CURL_EXIT:-0}"
"""

FAKE_UV = """#!/usr/bin/env bash
echo "uv $*" >> "$FAKE_STATE_DIR/calls.log"
exit 0
"""

FAKE_SLEEP = """#!/usr/bin/env bash
exit 0
"""

FAKE_GIT = """#!/usr/bin/env bash
echo "git $*" >> "$FAKE_STATE_DIR/calls.log"
case "$1" in
  rev-parse)
    if [[ -f "$FAKE_STATE_DIR/checkedout" ]]; then echo "newcommit";
    elif [[ "${FAKE_COMMIT:-}" == "old" ]]; then echo "oldcommit"; else echo "newcommit"; fi
    ;;
  fetch) exit 0 ;;
  tag) echo "v9.9.9" ;;
  rev-list) echo "newcommit" ;;
  checkout) touch "$FAKE_STATE_DIR/checkedout"; exit 0 ;;
esac
exit 0
"""

FAKE_CHOWN = """#!/usr/bin/env bash
exit 0
"""


def extract_block(text: str, start_marker: str) -> str:
    start = text.index(start_marker)
    end = text.index("\n  }\n", start) + len("\n  }\n")
    return text[start:end]


class CrossWatchSocketOwnersTests(unittest.TestCase):
    """unit_owns_listen_socket against real sockets/processes."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        ct_text = CT_PATH.read_text(encoding="utf-8")
        self.func = extract_block(ct_text, "  unit_owns_listen_socket() {")
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.port = self.sock.getsockname()[1]
        self.addCleanup(self.sock.close)

    def _call(self, pid: str, port: int) -> subprocess.CompletedProcess:
        harness = self.root / "h.sh"
        harness.write_text(
            "#!/usr/bin/env bash\nset -u\n"
            + self.func
            + f'unit_owns_listen_socket "{pid}" "{port}"\n',
            encoding="utf-8",
        )
        return subprocess.run(
            ["bash", str(harness)], capture_output=True, text=True, timeout=30
        )

    @unittest.skipUnless(Path("/proc/self/fd").exists(), "procfs required")
    def test_listener_owned_by_pid_passes(self):
        result = self._call(str(os.getpid()), self.port)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @unittest.skipUnless(Path("/proc/self/fd").exists(), "procfs required")
    def test_listener_owned_by_other_pid_fails(self):
        # A live sleeper that does not own the socket: ownership must
        # not be granted merely because the pid exists.
        sleeper = subprocess.Popen(
            ["sleep", "30"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )
        self.addCleanup(sleeper.kill)
        result = self._call(str(sleeper.pid), self.port)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_no_listener_on_port_fails(self):
        result = self._call(str(os.getpid()), 1)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)


class CrossWatchUpdateTests(unittest.TestCase):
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
            ("curl", FAKE_CURL),
            ("uv", FAKE_UV),
            ("sleep", FAKE_SLEEP),
            ("git", FAKE_GIT),
            ("chown", FAKE_CHOWN),
        ]:
            p = self.bin_dir / name
            p.write_text(content, encoding="utf-8")
            p.chmod(0o755)

        self.app = self.root / "opt/crosswatch"
        (self.app / ".git").mkdir(parents=True)
        (self.app / ".installed-version").write_text("v1.0.0\n", encoding="utf-8")

        ct_text = CT_PATH.read_text(encoding="utf-8")
        start = ct_text.index("function update_script() {")
        end = ct_text.index("\n}\n", start) + len("\n}\n")
        block = ct_text[start:end]
        # Rewrite sandbox prefixes (longest first).
        block = block.replace("/opt/uv-python", "@@UVPY@@")
        block = block.replace("/opt/crosswatch", "@@APP@@")
        block = block.replace("@@APP@@", str(self.app))
        block = block.replace("@@UVPY@@", str(self.root / "opt/uv-python"))
        preamble = (
            "#!/usr/bin/env bash\nset -u\n"
            'msg_info() { echo "INFO $*"; }\n'
            'msg_ok() { echo "OK $*"; }\n'
            'msg_error() { echo "ERROR $*" >&2; }\n'
            "header_info() { :; }\n"
            "check_container_storage() { :; }\n"
            "check_container_resources() { :; }\n"
            'APP="CrossWatch"\nSTD=""\n'
        )
        self.driver = self.root / "driver.sh"
        self.driver.write_text(preamble + block + "\nupdate_script\n", encoding="utf-8")

    def _run(self, env_extra: dict[str, str] | None = None):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '')}"
        env["FAKE_STATE_DIR"] = str(self.state)
        env["FAKE_COMMIT"] = "old"
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.driver)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def test_foreign_listener_200_does_not_record_completion(self):
        # HTTP 200 (fake curl) but the unit's main process does not
        # own the port-8787 socket: the update must fail and leave
        # the version marker unwritten (EXIT trap restarts service).
        result = self._run({"FAKE_MAINPID": "424242"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            (self.app / ".installed-version").read_text(encoding="utf-8"), "v1.0.0\n"
        )
        calls = (self.state / "calls.log").read_text(encoding="utf-8")
        self.assertIn("systemctl start crosswatch", calls)

    def test_non_owned_listener_is_checked_before_http(self):
        text = CT_PATH.read_text(encoding="utf-8")
        ready = text[
            text.index("wait_for_crosswatch_ready() {") : text.index(
                "\n  }\n", text.index("wait_for_crosswatch_ready() {")
            )
        ]
        owns = ready.find("unit_owns_listen_socket")
        http = ready.find("curl -fsS")
        self.assertNotEqual(owns, -1, ready)
        self.assertLess(owns, http)


class CrossWatchSafeDirectoryTests(unittest.TestCase):
    def test_both_scripts_add_only_when_absent(self):
        for path in (CT_PATH, INSTALL_PATH):
            text = path.read_text(encoding="utf-8")
            self.assertIn(
                "git config --system --get-all safe.directory", text, str(path)
            )
            self.assertIn(
                "git config --system --add safe.directory /opt/crosswatch",
                text,
                str(path),
            )
            # The replacing form must be gone.
            self.assertNotRegex(
                text,
                r"git config --system safe\.directory /opt/crosswatch(?! --| --add)",
                str(path),
            )

    def test_no_bare_replacing_safe_directory(self):
        for path in (CT_PATH, INSTALL_PATH):
            text = path.read_text(encoding="utf-8")
            for line in text.splitlines():
                stripped = line.strip()
                if "git config --system safe.directory" in stripped:
                    self.fail(
                        f"replacing safe.directory form remains in {path}: {line}"
                    )


if __name__ == "__main__":
    unittest.main()

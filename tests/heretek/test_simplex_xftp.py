#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #665 (SimpleX XFTP/SMP).

1. frontend/public/json/simplex-xftp.json must have interface_port null:
   the frontend renders http://<ip>:<port> + a "Has web UI" filter for
   non-null ports, but installation disables the web UI (--disable-web)
   and 5223 is SMP TCP transport, not HTTP.
2. Partial downloads must not leak PID-named temp files in
   /opt/simplexmq: every curl-to-temp download uses --remove-on-error
   (curl >= 7.77; Debian 13 ships curl 8.14.x) and the updater removes
   its temp file via an EXIT trap.
3. A failed `systemctl start` in the updater must not be hidden by
   `|| true`: the updater exits non-zero (diagnostics preserved) and
   ct/simplex-xftp.sh update_script propagates the failure instead of
   printing "Updated successfully!".
"""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "simplex-xftp.json"
INSTALL_PATH = REPO_ROOT / "install" / "simplex-xftp-install.sh"
CT_PATH = REPO_ROOT / "ct" / "simplex-xftp.sh"


def extract_updater(install_text: str) -> str:
    match = re.search(r"<<'UPDATEEOF'\n(.*?)\nUPDATEEOF", install_text, re.S)
    if not match:
        raise AssertionError("updater heredoc (UPDATEEOF) not found in install script")
    return match.group(1)


FAKE_CURL = """#!/bin/sh
out=""
remove_on_error=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --remove-on-error) remove_on_error=1; shift ;;
    *) shift ;;
  esac
done
if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
  printf 'partial-download' > "$out"
  if [ "$remove_on_error" = "1" ]; then rm -f "$out"; fi
  echo "curl: (22) simulated download failure" >&2
  exit 22
fi
printf 'ELF fake binary\\n' > "$out"
exit 0
"""

FAKE_FILE = """#!/bin/sh
echo "$1: ELF 64-bit LSB pie executable"
exit 0
"""

FAKE_SYSTEMCTL = """#!/bin/sh
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START:-0}" = "1" ]; then
  echo "Failed to start ${2:-service}.service: simulated failure" >&2
  exit 1
fi
exit 0
"""


class SimplexMetadataTests(unittest.TestCase):
    def test_interface_port_is_null(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertIsNone(
            data["interface_port"],
            "5223 is SMP TCP transport, not an HTTP web UI; frontend must not "
            "render http://<ip>:5223 or the Has-web-UI filter for this script",
        )

    def test_docs_note_about_disabled_web_ui_kept(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("--disable-web", notes)


class SimplexStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.updater = extract_updater(cls.install)

    def test_every_curl_to_temp_uses_remove_on_error(self):
        for line in self.install.splitlines():
            if "curl " in line and "-o " in line:
                self.assertIn(
                    "--remove-on-error",
                    line,
                    f"curl download without --remove-on-error leaks temp file: {line.strip()}",
                )

    def test_updater_removes_temp_on_exit(self):
        match = re.search(r"trap\s+('[^']*'|\"[^\"]*\")\s+EXIT", self.updater)
        self.assertIsNotNone(
            match,
            "updater must remove its PID-named temp file on EXIT",
        )
        self.assertIn("rm -f", match.group(1))

    def test_updater_systemctl_start_not_swallowed(self):
        for line in self.updater.splitlines():
            if "systemctl start" in line:
                self.assertNotIn("|| true", line, line.strip())
                self.assertNotIn("2>/dev/null", line, line.strip())

    def test_ct_update_propagates_updater_failure(self):
        self.assertRegex(
            self.ct,
            r"if !\s+/opt/simplexmq/simplex-servers-update-src|simplex-servers-update-src[^\\n]*\|\|",
            "ct update_script must guard the updater so failure exits non-zero "
            "instead of printing success",
        )
        # The success message must come after a guarded invocation.
        guard = re.search(
            r"(if !\s+/opt/simplexmq/simplex-servers-update-src[^\n]*\n(?:.*\n)*?\s*fi)"
            r"|simplex-servers-update-src[^\n]*\|\|",
            self.ct,
        )
        self.assertIsNotNone(guard)
        success = self.ct.index('msg_ok "Updated ${APP} successfully!"')
        self.assertLess(guard.start(), success)


class SimplexUpdaterBehaviorTests(unittest.TestCase):
    """Run the extracted updater against fake curl/file/systemctl binaries."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.work = root / "simplexmq"
        self.work.mkdir()
        for name, body in (
            ("curl", FAKE_CURL),
            ("file", FAKE_FILE),
            ("systemctl", FAKE_SYSTEMCTL),
        ):
            path = self.bin_dir / name
            path.write_text(body, encoding="utf-8")
            path.chmod(path.stat().st_mode | stat.S_IEXEC)
        (self.work / "smp-server").write_text("old smp-server\n", encoding="utf-8")
        (self.work / "xftp-server").write_text("old xftp-server\n", encoding="utf-8")
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        script = extract_updater(install_text).replace("/opt/simplexmq", str(self.work))
        self.updater_path = root / "updater.sh"
        self.updater_path.write_text(script, encoding="utf-8")

    def run_updater(self, *extra_env):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env.update(dict(p.split("=", 1) for p in extra_env))
        return subprocess.run(
            ["sh", str(self.updater_path), "smp-server"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_failed_download_leaves_no_temp_file(self):
        result = self.run_updater("FAKE_CURL_FAIL=1")
        self.assertNotEqual(result.returncode, 0)
        leftovers = list(self.work.glob("*.tmp*"))
        self.assertEqual(leftovers, [], f"partial download temp leaked: {leftovers}")
        self.assertEqual(
            (self.work / "smp-server").read_text(encoding="utf-8"),
            "old smp-server\n",
            "existing binary must be untouched on download failure",
        )

    def test_failed_systemctl_start_exits_nonzero_with_diagnostics(self):
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_START=1")
        self.assertNotEqual(
            result.returncode,
            0,
            "updater must propagate systemctl start failure (no || true)",
        )
        self.assertIn("Failed to start", result.stderr)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the Convex self-hosted LXC scripts.

1. frontend/public/json/convex.json interface_port is 3210: the backend
   serves HTTP on 3210 (API/CLI) and verified live that GET / and
   GET /version return 200; 3211 is the HTTP Actions site proxy.
2. Every curl download to a temp file uses --remove-on-error, the HTTPS
   proto restriction is never applied to the plain-HTTP localhost health
   poll, and the updater removes its temp workdir via an EXIT trap.
3. A failed `systemctl start` in the updater must not be swallowed and
   ct/convex.sh update_script must propagate the failure.
4. No hardcoded instance secret: the install script generates it with
   openssl rand -hex 32, stores it 0600, and validates the 64-hex shape.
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
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "convex.json"
INSTALL_PATH = REPO_ROOT / "install" / "convex-install.sh"
CT_PATH = REPO_ROOT / "ct" / "convex.sh"


def extract_updater(install_text: str) -> str:
    match = re.search(r"<<'UPDATEEOF'\n(.*?)\nUPDATEEOF", install_text, re.S)
    if not match:
        raise AssertionError("updater heredoc (UPDATEEOF) not found in install script")
    return match.group(1)


FAKE_CURL = """#!/bin/sh
out=""
remove_on_error=0
url_effective=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --remove-on-error) remove_on_error=1; shift ;;
    *url_effective*) url_effective=1; shift ;;
    *) shift ;;
  esac
done
if [ "$url_effective" = "1" ]; then
  printf 'https://github.com/get-convex/convex-backend/releases/tag/precompiled-2026-12-01-abc1234'
  exit 0
fi
if [ "${FAKE_CURL_FAIL:-0}" = "1" ]; then
  printf 'partial-download' > "$out"
  if [ "$remove_on_error" = "1" ]; then rm -f "$out"; fi
  echo "curl: (22) simulated download failure" >&2
  exit 22
fi
printf 'fake zip contents' > "$out"
exit 0
"""

FAKE_UNZIP = """#!/bin/sh
dest=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) dest="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'ELF fake binary\\n' > "$dest/convex-local-backend"
exit 0
"""

FAKE_FILE = """#!/bin/sh
echo "$1: ELF 64-bit LSB pie executable"
exit 0
"""

FAKE_SYSTEMCTL = """#!/bin/sh
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START:-0}" = "1" ]; then
  echo "Failed to start ${2:-convex}.service: simulated failure" >&2
  exit 1
fi
exit 0
"""


class ConvexMetadataTests(unittest.TestCase):
    def test_interface_port_is_backend_api(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(
            data["interface_port"],
            3210,
            "3210 is the Convex backend HTTP API (CONVEX_SELF_HOSTED_URL); "
            "the dashboard is a separate upstream service and not installed",
        )
        self.assertEqual(data["slug"], "convex")
        self.assertEqual(data["install_methods"][0]["script"], "ct/convex.sh")


class ConvexStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.updater = extract_updater(cls.install)

    def test_every_curl_to_temp_uses_remove_on_error(self):
        checked = 0
        for line in self.install.splitlines():
            if "curl " in line and "-o " in line and "-o /dev/null" not in line:
                self.assertIn(
                    "--remove-on-error",
                    line,
                    f"curl download without --remove-on-error leaks temp file: {line.strip()}",
                )
                checked += 1
        self.assertGreaterEqual(checked, 1)

    def test_https_proto_never_applied_to_http_poll(self):
        for line in self.install.splitlines():
            if "http://" in line:
                self.assertNotIn(
                    "--proto '=https'",
                    line,
                    f"HTTPS-only proto restriction breaks plain-HTTP poll: {line.strip()}",
                )

    def test_updater_removes_workdir_on_exit(self):
        match = re.search(r"trap\s+('[^']*'|\"[^\"]*\")\s+EXIT", self.updater)
        self.assertIsNotNone(match, "updater must remove its temp workdir on EXIT")
        self.assertIn("rm -rf", match.group(1))

    def test_updater_systemctl_start_not_swallowed(self):
        for line in self.updater.splitlines():
            if "systemctl start" in line and "printf" not in line:
                self.assertNotIn("|| true", line, line.strip())

    def test_ct_update_propagates_updater_failure(self):
        self.assertRegex(
            self.ct,
            r"if !\s+/opt/convex/convex-update-src",
            "ct update_script must guard the updater so failure exits non-zero",
        )
        guard = re.search(
            r"if !\s+/opt/convex/convex-update-src[^\n]*\n(?:.*\n)*?\s*fi", self.ct
        )
        self.assertIsNotNone(guard)
        success = self.ct.index('msg_ok "Updated ${APP} successfully!"')
        self.assertLess(guard.start(), success)

    def test_no_hardcoded_instance_secret(self):
        for text, label in ((self.install, "install"), (self.ct, "ct")):
            self.assertIsNone(
                re.search(r"(?<![0-9a-fA-F])[0-9a-f]{64}(?![0-9a-fA-F])", text),
                f"{label} script must not contain a hardcoded 64-hex secret",
            )
        self.assertIn("openssl rand -hex 32", self.install)
        self.assertIn("chmod 0600", self.install)

    def test_systemd_unit_shape(self):
        self.assertIn("EnvironmentFile=", self.install)
        self.assertIn("User=convex", self.install)
        self.assertIn("--port 3210", self.install)
        self.assertIn("--site-proxy-port 3211", self.install)


class ConvexUpdaterBehaviorTests(unittest.TestCase):
    """Run the extracted updater against fake curl/unzip/file/systemctl."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.bin_dir = root / "bin"
        self.bin_dir.mkdir()
        self.work = root / "convex"
        self.work.mkdir()
        for name, body in (
            ("curl", FAKE_CURL),
            ("unzip", FAKE_UNZIP),
            ("file", FAKE_FILE),
            ("systemctl", FAKE_SYSTEMCTL),
        ):
            path = self.bin_dir / name
            path.write_text(body, encoding="utf-8")
            path.chmod(path.stat().st_mode | stat.S_IEXEC)
        (self.work / "convex-local-backend").write_text(
            "old backend\n", encoding="utf-8"
        )
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        script = extract_updater(install_text).replace("/opt/convex", str(self.work))
        self.updater_path = root / "updater.sh"
        self.updater_path.write_text(script, encoding="utf-8")

    def run_updater(self, *extra_env):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env.update(dict(p.split("=", 1) for p in extra_env))
        return subprocess.run(
            ["sh", str(self.updater_path)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_failed_download_leaves_old_binary_and_no_temp(self):
        result = self.run_updater("FAKE_CURL_FAIL=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
            "old backend\n",
            "existing binary must be untouched on download failure",
        )
        leftovers = list(self.work.glob("convex-local-backend.tmp*"))
        self.assertEqual(leftovers, [], f"temp binary leaked: {leftovers}")

    def test_failed_systemctl_start_exits_nonzero_with_diagnostics(self):
        result = self.run_updater("FAKE_SYSTEMCTL_FAIL_START=1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Failed to start", result.stderr)

    def test_successful_update_replaces_binary(self):
        result = self.run_updater()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "ELF fake binary",
            (self.work / "convex-local-backend").read_text(encoding="utf-8"),
        )


if __name__ == "__main__":
    unittest.main()

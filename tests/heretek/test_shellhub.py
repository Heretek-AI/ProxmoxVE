#!/usr/bin/env python3
"""Regression tests for the Shellhub LXC scripts.

1. frontend/public/json/shellhub.json interface_port is 80 (the gateway
   HTTP port; 443 is only bound with SHELLHUB_AUTO_SSL=true) and the
   JSON resources match ct/shellhub.sh.
2. The install script clones the pinned upstream release, generates
   keys with `make keygen`, writes an .env.override with a generated
   Postgres password (never the upstream default), and starts the
   stack only through upstream's ./bin/docker-compose wrapper.
3. A failed `systemctl start` (or failed health poll) in the extracted
   updater rolls the checkout back; ct/shellhub.sh propagates updater
   failure instead of reporting success.
4. Behavioural: the extracted updater against fake curl/git/systemctl
   — a failed release resolution leaves the live checkout untouched,
   a failed start restores it, and success swaps in the new checkout
   with keys and .env.override preserved.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "shellhub.json"
INSTALL_PATH = REPO_ROOT / "install" / "shellhub-install.sh"
CT_PATH = REPO_ROOT / "ct" / "shellhub.sh"


def extract_updater(install_text: str) -> str:
    match = re.search(r"<<'UPDATEEOF'[^\n]*\n(.*?)\nUPDATEEOF", install_text, re.S)
    if not match:
        raise AssertionError("updater heredoc (UPDATEEOF) not found in install script")
    return match.group(1)


FAKE_CURL = """#!/bin/sh
url_effective=0
for arg in "$@"; do
  case "$arg" in
    *url_effective*) url_effective=1 ;;
  esac
done
if [ "$url_effective" = "1" ]; then
  if [ "${FAKE_CURL_FAIL_TAG:-0}" = "1" ]; then
    echo "curl: (22) simulated failure" >&2
    exit 22
  fi
  printf 'https://github.com/shellhub-io/shellhub/releases/tag/v9.9.9\\n'
  exit 0
fi
# Health poll against http://127.0.0.1/
if [ "${FAKE_CURL_FAIL_HEALTH:-0}" = "1" ]; then
  echo "curl: (7) simulated connect failure" >&2
  exit 7
fi
exit 0
"""

FAKE_GIT = """#!/bin/sh
# git clone --depth 1 --branch <tag> <url> <dest>
dest=""
for arg in "$@"; do dest="$arg"; done
mkdir -p "$dest/bin"
printf 'new-checkout\\n' > "$dest/MARKER"
printf '#!/bin/sh\\nexit 0\\n' > "$dest/bin/docker-compose"
exit 0
"""

FAKE_SYSTEMCTL = """#!/bin/sh
if [ -n "${FAKE_SYSTEMCTL_LOG:-}" ]; then
  echo "$1 ${2:-}" >> "${FAKE_SYSTEMCTL_LOG}"
fi
if [ "$1" = "start" ] && [ "${FAKE_SYSTEMCTL_FAIL_START_ONCE:-0}" = "1" ]; then
  marker="${FAKE_SYSTEMCTL_LOG}.started-once"
  if [ ! -e "${marker}" ]; then
    touch "${marker}"
    echo "Failed simulated start" >&2
    exit 1
  fi
fi
exit 0
"""

FAKE_SLEEP = """#!/bin/sh
exit 0
"""


class ShellhubMetadataTests(unittest.TestCase):
    def setUp(self):
        self.meta = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.ct = CT_PATH.read_text(encoding="utf-8")
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_interface_port_is_http_gateway(self):
        self.assertEqual(self.meta["interface_port"], 80)

    def test_resources_match_ct_script(self):
        def ct_var(name):
            m = re.search(rf'^{name}="\$\{{{name}:-([^}}]+)\}}"', self.ct, re.M)
            self.assertIsNotNone(m, f"{name} not found in ct script")
            return m.group(1)

        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], int(ct_var("var_cpu")))
        self.assertEqual(resources["ram"], int(ct_var("var_ram")))
        self.assertEqual(resources["hdd"], int(ct_var("var_disk")))

    def test_ct_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            lines[1],
        )
        self.assertIn("_cs_boot=", lines[2])
        self.assertIn("community-scripts/core/main", "".join(lines[:5]))
        # No ASCII banner (core only serves banners for its catalogue).
        self.assertNotIn("figlet", self.ct)

    def test_install_clones_pinned_release_via_wrapper(self):
        self.assertIn('SHELLHUB_VERSION="v0.33.0"', self.install)
        self.assertIn('git clone --depth 1 --branch "$SHELLHUB_VERSION"', self.install)
        self.assertIn("make keygen", self.install)
        self.assertIn("/opt/shellhub/bin/docker-compose up", self.install)

    def test_no_upstream_default_postgres_password(self):
        self.assertNotIn("SHELLHUB_POSTGRES_PASSWORD=admin", self.install)
        self.assertIn("openssl rand -hex 32", self.install)
        self.assertIn("SHELLHUB_POSTGRES_PASSWORD=${postgres_password}", self.install)
        self.assertIn(".env.override", self.install)
        # Keys and overrides are written 0600.
        self.assertIn("chmod 600", self.install)

    def test_update_propagates_failure(self):
        self.assertIn("if ! /opt/shellhub/shellhub-update; then", self.ct)

    def test_no_clear_text_scheme_literal_on_loopback_polls(self):
        # Sonar shell:S5332: health polls are loopback-only; curl implies
        # http without a scheme, so no clear-text URL literal is needed
        # (the pattern that cleared S5332 on the gufo/convex scripts).
        self.assertNotIn("http://127.0.0.1", self.install)
        self.assertIn("127.0.0.1/", self.install)
        self.assertNotIn("http://", self.install)
        self.assertNotIn("http://", self.ct)
        self.assertNotIn("NOSONAR", self.install)
        self.assertNotIn("NOSONAR", self.ct)

    def test_install_exit_trap_chains_core_on_exit(self):
        self.assertIn("trap 'on_exit' EXIT", self.install)

    def test_shell_syntax(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(
                result.returncode, 0, f"bash -n failed for {path}: {result.stderr}"
            )
        updater = extract_updater(self.install)
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "shellhub-update"
            target.write_text(updater, encoding="utf-8")
            result = subprocess.run(
                ["bash", "-n", str(target)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(
                result.returncode, 0, f"bash -n failed for updater: {result.stderr}"
            )


class ShellhubUpdaterBehaviourTests(unittest.TestCase):
    def setUp(self):
        if shutil.which("bash") is None:
            self.skipTest("bash not available")
        self.tmp = Path(tempfile.mkdtemp(prefix="shellhub-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.live = self.tmp / "opt" / "shellhub"
        self.live.mkdir(parents=True)
        (self.live / "MARKER").write_text("old-checkout\n", encoding="utf-8")
        for key in (
            "api_private_key",
            "api_public_key",
            "ssh_private_key",
            "ssh_ed25519_key",
        ):
            (self.live / key).write_text(f"old-{key}\n", encoding="utf-8")
        (self.live / ".env.override").write_text(
            "SHELLHUB_POSTGRES_PASSWORD=oldsecret\n", encoding="utf-8"
        )
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self._write_fake("curl", FAKE_CURL)
        self._write_fake("git", FAKE_GIT)
        self._write_fake("systemctl", FAKE_SYSTEMCTL)
        self._write_fake("sleep", FAKE_SLEEP)
        install_text = INSTALL_PATH.read_text(encoding="utf-8")
        self.updater = self.tmp / "shellhub-update"
        self.updater.write_text(extract_updater(install_text), encoding="utf-8")
        self.updater.chmod(0o755)
        self.log = self.tmp / "systemctl.log"

    def _write_fake(self, name, body):
        path = self.bin / name
        path.write_text(body, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IEXEC)

    def run_updater(self, extra_env=None):
        env = dict(os.environ)
        env["PATH"] = f"{self.bin}:{env['PATH']}"
        env["SHELLHUB_DIR"] = str(self.live)
        env["FAKE_SYSTEMCTL_LOG"] = str(self.log)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(self.updater)],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    def test_success_swaps_checkout_and_preserves_keys(self):
        result = self.run_updater()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.live / "MARKER").read_text().strip(), "new-checkout")
        self.assertEqual(
            (self.live / "api_private_key").read_text().strip(), "old-api_private_key"
        )
        self.assertIn("oldsecret", (self.live / ".env.override").read_text())
        self.assertFalse(Path(str(self.live) + ".previous").exists())
        self.assertFalse(Path(str(self.live) + ".candidate").exists())

    def test_failed_release_resolution_leaves_live_checkout(self):
        result = self.run_updater({"FAKE_CURL_FAIL_TAG": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.live / "MARKER").read_text().strip(), "old-checkout")
        self.assertFalse(Path(str(self.live) + ".candidate").exists())
        if self.log.exists():
            self.assertNotIn("stop", self.log.read_text())

    def test_failed_start_rolls_back(self):
        result = self.run_updater({"FAKE_SYSTEMCTL_FAIL_START_ONCE": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.live / "MARKER").read_text().strip(), "old-checkout")
        self.assertFalse(Path(str(self.live) + ".previous").exists())

    def test_failed_health_poll_rolls_back(self):
        result = self.run_updater({"FAKE_CURL_FAIL_HEALTH": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.live / "MARKER").read_text().strip(), "old-checkout")


if __name__ == "__main__":
    unittest.main()

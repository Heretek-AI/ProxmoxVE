#!/usr/bin/env python3
"""Regression tests for the Bluesky PDS LXC installer (issue #66).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install bluesky-pds`` with a pin variable (default
    0.4.5069, the formula-pinned version) and the per-package release
    base, on Node 24 (the packaged better-sqlite3 ABI),
  * PDS secrets are generated once with ``openssl rand -hex 32`` into
    mode-0600 files and are never printed by a ``msg_*`` line; an
    existing env file is preserved, never regenerated,
  * state lives at the stable ``/opt/bluesky-pds/var/bluesky-pds``
    (outside the versioned tap keg) so tap updates cannot orphan it,
  * install and update gate on a bounded ``/xrpc/_health`` probe and
    the update rolls back (once) when the probe fails after a swap,
  * ``PDS_HOSTNAME`` validation is per-label (a trailing-hyphen label
    such as ``bad-.com`` is rejected) and the env port parser falls
    back to 18017 on malformed or out-of-range values.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "bluesky-pds-install.sh"
CT = REPO_ROOT / "ct" / "bluesky-pds.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "bluesky-pds.json"


def _extract_function(text: str, name: str) -> str:
    match = re.search(
        rf"^{re.escape(name)}\(\) \{{.*?^\}}", text, re.MULTILINE | re.DOTALL
    )
    if not match:
        raise AssertionError(f"function {name}() not found")
    return match.group(0)


class BlueskyPdsInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: env helpers -------------------------------------

    def _run_env_helpers(self, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("bluesky_pds_env_value", "bluesky_pds_env_port")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "bluesky-pds.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nBLUESKY_PDS_ENV_FILE="{env_file}"\n'
                + "BLUESKY_PDS_PORT=18017\n"
                + 'printf "port=%s\\n" "$(bluesky_pds_env_port)"\n'
                + 'printf "host=%s\\n" "$(bluesky_pds_env_value PDS_HOSTNAME)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_port_last_value_wins(self) -> None:
        out = self._run_env_helpers("PDS_PORT=18099\nPDS_PORT=18017\n")
        self.assertEqual(out["port"], "18017")

    def test_env_port_malformed_falls_back_to_registry_port(self) -> None:
        for content in ("PDS_PORT=abc\n", "PDS_PORT=99999\n", "PDS_PORT=0\n", ""):
            with self.subTest(content=content):
                out = self._run_env_helpers(content)
                self.assertEqual(out["port"], "18017")

    def test_env_port_operator_value_honoured(self) -> None:
        out = self._run_env_helpers("PDS_PORT=3000\nPDS_HOSTNAME=pds.example.com\n")
        self.assertEqual(out["port"], "3000")
        self.assertEqual(out["host"], "pds.example.com")

    def test_hostname_validation_is_per_label(self) -> None:
        match = re.search(r'BLUESKY_PDS_HOSTNAME" =~ (\S+) \]\]', self.installer)
        self.assertIsNotNone(match)
        regex = match.group(1)
        valid = ["bluesky-pds.local", "pds.example.com", "pds", "a", "ab", "a.b"]
        invalid = [
            "-bad.com",
            "bad-.com",
            "bad.-com",
            "bad..com",
            "bad_host",
            "https://x.com",
            "x.com/p",
            "x .com",
            "a-",
            "-a",
            "",
        ]
        cases_script = (
            f"rx={shlex.quote(regex)}\n"
            "while IFS= read -r h; do\n"
            '  if [[ "$h" =~ $rx ]]; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", cases_script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_hostname_var(self) -> None:
        self.assertIn('NSAPP="bluesky-pds"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_bluesky_pds_hostname=", self.ct)

    def test_no_agent_ready_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'BLUESKY_PDS_VERSION="${BLUESKY_PDS_VERSION:-0.4.5069}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install bluesky-pds "$BLUESKY_PDS_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("bluesky-pds-latest", self.installer)
        self.assertIn("bluesky-pds-${BLUESKY_PDS_VERSION}", self.installer)
        self.assertIn("tap-pkg.func", self.installer)

    def test_node24_required(self) -> None:
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('[[ "$node_major" != "24" ]]', self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertGreaterEqual(self.installer.count("openssl rand -hex 32"), 3)
        self.assertIn('chmod 600 "$BLUESKY_PDS_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$BLUESKY_PDS_CREDS_FILE"', self.installer)
        self.assertIn("/root/bluesky-pds-credentials.txt", self.installer)
        # Existing env is preserved, never regenerated.
        self.assertIn("secrets not regenerated", self.installer)
        # No msg_* line may interpolate a secret value.
        secret_vars = ("jwt_secret", "plc_key", "admin_password", "ops_")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_stable_data_dir_outside_versioned_keg(self) -> None:
        self.assertIn(
            'BLUESKY_PDS_DATA_DIR="/opt/bluesky-pds/var/bluesky-pds"', self.installer
        )
        self.assertIn("PDS_DATA_DIRECTORY=%s", self.installer)
        self.assertNotIn(
            "/versions/",
            self.installer.split("BLUESKY_PDS_DATA_DIR=")[1].splitlines()[0],
        )

    def test_service_unit_uses_stable_symlink_and_env_file(self) -> None:
        self.assertIn(
            "ln -sf /opt/bluesky-pds/current/bin/bluesky-pds /usr/local/bin/bluesky-pds",
            self.installer,
        )
        self.assertIn("EnvironmentFile=${BLUESKY_PDS_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/bluesky-pds", self.installer)
        self.assertIn("systemctl enable -q bluesky-pds", self.installer)

    def test_health_probe_bounded_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/xrpc/_health", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("bluesky_pds_wait_for_health", text, name)

    # --- structural: update path --------------------------------------

    def test_update_tap_upgrade_probe_and_rollback(self) -> None:
        self.assertIn(
            'tap_pkg_update bluesky-pds latest "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("tap_pkg_rollback bluesky-pds", self.ct)
        # Probe gates the reported success: the wait call precedes the
        # success message inside update_script.
        update_body = self.ct.split("function update_script()", 1)[1]
        self.assertLess(
            update_body.index("bluesky_pds_wait_for_health"),
            update_body.index("Updated successfully!"),
        )
        # Rollback only when `current` actually changed (crucible rule).
        self.assertIn("current_before", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)

    # --- structural: metadata ------------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "bluesky-pds")
        self.assertEqual(self.meta["type"], "ct")
        self.assertEqual(self.meta["interface_port"], 18017)
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/bluesky-pds.sh")
        self.assertEqual(self.meta["default_credentials"]["password"], None)
        notes = " ".join(note["text"] for note in self.meta["notes"])
        self.assertIn("all interfaces", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("PDS_HOSTNAME", notes)
        self.assertIn("/root/bluesky-pds-credentials.txt", notes)


if __name__ == "__main__":
    unittest.main()

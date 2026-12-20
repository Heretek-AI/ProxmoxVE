#!/usr/bin/env python3
"""Regression tests for the Crucible installer/ct/metadata remediation.

Covers the CodeRabbit findings on PR #57:
  * default wildcard bind must carry an API-key file (upstream exits 2
    without one on 0.0.0.0/::),
  * the upstream-bundle fallback must extract into a tap version directory
    and make `current` a symlink (not a real directory),
  * the fallback must not claim a private ROCm runtime it never installs;
    a missing HIP runtime must stop the install before the service is
    enabled,
  * values written to crucible.env must be quoted so both bash (the serve
    wrapper sources the file) and systemd (EnvironmentFile) parse them,
  * `update_script` must not roll back when the failed update never
    changed `current`,
  * manual rollback instructions must restart the service.

Behavioral tests extract a single function from the installer and run it
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "crucible-install.sh"
CT = REPO_ROOT / "ct" / "crucible.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "crucible.json"


def _extract_function(text: str, name: str) -> str:
    m = re.search(rf"^{re.escape(name)}\(\) \{{.*?^\}}", text, re.MULTILINE | re.DOTALL)
    if not m:
        raise AssertionError(f"function {name}() not found in installer")
    return m.group(0)


class CrucibleInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- wildcard bind / API key -------------------------------------------

    def test_non_loopback_bind_generates_api_key_file(self):
        self.assertIn("--api-key-file", self.installer)
        self.assertIn("ensure_api_key_file", self.installer)
        fn = _extract_function(self.installer, "ensure_api_key_file")
        with tempfile.TemporaryDirectory() as tmp:
            key = Path(tmp) / "api-key"
            script = (
                f"CRUCIBLE_API_KEY_FILE={shlex.quote(str(key))}\n{fn}\n"
                "ensure_api_key_file\n"
            )
            r = self.run_bash(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            content = key.read_text().strip()
            self.assertTrue(32 <= len(content) <= 256, content)
            mode = stat.S_IMODE(key.stat().st_mode)
            self.assertEqual(mode, 0o600, oct(mode))
            # Second run keeps the existing key (restart-safe).
            r = self.run_bash(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(key.read_text().strip(), content)

    # --- fallback layout ----------------------------------------------------

    def test_fallback_uses_version_dir_and_symlink_current(self):
        self.assertNotIn("mkdir -p /opt/crucible/current", self.installer)
        self.assertIn(
            "/opt/crucible/versions/${CRUCIBLE_TAG}-linux-x86_64", self.installer
        )
        self.assertIn('ln -s "versions/${CRUCIBLE_TAG}-linux-x86_64"', self.installer)
        self.assertIn(
            "mv -Tf /opt/crucible/.current.new /opt/crucible/current", self.installer
        )

    # --- HIP runtime ---------------------------------------------------------

    def test_no_dead_private_runtime_setting(self):
        self.assertNotIn("CRUCIBLE_PRIVATE_RUNTIME", self.installer)
        self.assertNotIn("CRUCIBLE_PRIVATE_RUNTIME", META.read_text())

    def test_missing_hip_runtime_stops_install_before_service(self):
        self.assertIn("libamdhip64", self.installer)
        self.assertIn("hip_runtime_present", self.installer)
        gate = self.installer.index("hip_runtime_present")
        enable = self.installer.index("systemctl enable -q crucible-llm")
        self.assertLess(gate, enable)
        self.assertIn("exit 1", self.installer[gate:enable])

    def test_hip_runtime_accepts_lib_or_lib64_layout(self):
        # ROCm installs the HIP library under lib/ on some distros and
        # lib64/ on others. A single `ls` of both globs fails when either
        # glob is unmatched (no nullglob), so each candidate must be probed
        # independently: lib-only, lib64-only, and neither.
        fn = _extract_function(self.installer, "hip_runtime_present")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            rocmlib = root / "lib"
            rocmlib.mkdir()
            (rocmlib / "libamdhip64.so").touch()
            for layout in ("lib", "lib64"):
                shutil.rmtree(rocmlib, ignore_errors=True)
                (root / layout).mkdir(parents=True)
                (root / layout / "libamdhip64.so").touch()
                script = (
                    f"ldconfig() {{ printf ''; }}\n"
                    f"find_placeholder=1\n"
                    f"{fn.replace('/opt/rocm', str(root))}\n"
                    f"find() {{ printf ''; }}\n"
                    "hip_runtime_present\n"
                )
                r = self.run_bash(script)
                self.assertEqual(
                    r.returncode, 0, f"{layout}-only layout: {r.stdout}{r.stderr}"
                )
            shutil.rmtree(rocmlib, ignore_errors=True)
            shutil.rmtree(root / "lib64", ignore_errors=True)
            r = self.run_bash(
                f"ldconfig() {{ printf ''; }}\n{fn.replace('/opt/rocm', str(root))}\n"
                "find() { printf ''; }\n"
                "hip_runtime_present\n"
            )
            self.assertEqual(r.returncode, 1)

    def test_loopback_switch_clears_api_key_file(self):
        # Switching an installed wildcard bind to loopback must also clear
        # CRUCIBLE_API_KEY_FILE; otherwise the serve wrapper keeps passing
        # --api-key-file even though loopback needs no key.
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("CRUCIBLE_API_KEY_FILE=", notes)
        self.assertIn('CRUCIBLE_API_KEY_FILE=""', notes)
        self.assertIn("127.0.0.1", notes)
        self.assertIn("/opt/crucible/crucible.env", notes)

    # --- quoted env values ----------------------------------------------------

    def test_env_quote_roundtrips_through_bash_and_shlex(self):
        fn = _extract_function(self.installer, "env_quote")
        values = [
            "/srv/models/Qwen 4",
            'repo/with "digits" intact',
            "price $5 `tick` \\ slash",
            "--vision --streams 4 --ctx 131072",
            "plain",
        ]
        for value in values:
            with tempfile.TemporaryDirectory() as tmp:
                env_file = Path(tmp) / "crucible.env"
                script = (
                    f"{fn}\n"
                    f"printf '%s=%s\\n' CRUCIBLE_MODEL \"$(env_quote {shlex.quote(value)})\""
                    f" > {shlex.quote(str(env_file))}\n"
                    "set -a; source " + shlex.quote(str(env_file)) + "\n"
                    "printf '%s' \"$CRUCIBLE_MODEL\"\n"
                )
                r = self.run_bash(script)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(r.stdout, value)
                # systemd EnvironmentFile double-quoted values are
                # c-unescaped (\$ -> $, \` -> `, \\ -> \, \" -> "); bash
                # sourcing above already proved the same decoding.
                line = env_file.read_text().strip()
                quoted = line.split("=", 1)[1]
                self.assertTrue(quoted.startswith('"') and quoted.endswith('"'))
                unescaped = (
                    quoted[1:-1]
                    .replace("\\\\", "\0")
                    .replace('\\"', '"')
                    .replace("\\$", "$")
                    .replace("\\`", "`")
                    .replace("\0", "\\")
                )
                self.assertEqual(unescaped, value)

    def test_env_file_generation_quotes_values(self):
        for var in (
            "CRUCIBLE_MODEL",
            "CRUCIBLE_HOST",
            "CRUCIBLE_PORT",
            "CRUCIBLE_ARGS",
        ):
            self.assertIn(f"{var}=$(env_quote", self.installer)
        # The in-place model rewrite after download keeps the quoting.
        self.assertIn('MODEL_QUOTED=$(env_quote "$MODEL_DIR")', self.installer)

    # --- update rollback guard ------------------------------------------------

    def test_update_rolls_back_only_when_current_changed(self):
        self.assertIn("readlink /opt/crucible/current", self.ct)
        capture = self.ct.index("readlink /opt/crucible/current")
        rollback = self.ct.index("tap_pkg_rollback crucible")
        self.assertLess(capture, rollback)
        guard = self.ct[capture:rollback]
        self.assertIn("!=", guard)

    def test_dynamic_version_resolution_and_arch(self):
        self.assertIn('CRUCIBLE_VERSION="${CRUCIBLE_VERSION:-latest}"', self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            'tap_pkg_install crucible "$CRUCIBLE_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn(
            'tap_pkg_update crucible "${CRUCIBLE_VERSION:-latest}" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertNotIn("TAP_RELEASE_BASE", self.installer)
        self.assertNotIn("TAP_RELEASE_BASE", self.ct)

    def test_manual_rollback_instructions_restart_service(self):
        self.assertIn(
            "tap_pkg_rollback crucible && systemctl restart crucible-llm", self.ct
        )
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn(
            "tap_pkg_rollback crucible && systemctl restart crucible-llm", notes
        )

    # --- metadata --------------------------------------------------------------

    def test_metadata_os_and_bind_notes(self):
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertNotIn("without an API key", notes)
        self.assertIn("/opt/crucible/api-key", notes)


if __name__ == "__main__":
    unittest.main()

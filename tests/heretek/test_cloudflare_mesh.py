#!/usr/bin/env python3
"""Regression tests for the Cloudflare Mesh LXC installer (issue #563).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, NSAPP is pinned, and
    var_tun passes /dev/net/tun through for the unprivileged container,
  * installation apt-installs the proprietary upstream cloudflare-mesh
    client from pkg.cloudflareclient.com and consumes the homebrew-tap
    standalone wrapper through tap_pkg_install cloudflare-mesh with the
    exact pinned version 2026.9.3927.0 (failing closed until published),
  * the node token is an operator secret: supplied tokens are written once
    into the mode-0600 /opt/cloudflare-mesh/cloudflare-mesh.env and never
    printed, existing env files are preserved, and a placeholder seeds an
    enabled-but-stopped service until a real token is configured,
  * the systemd unit carries only the env-file path (never the token) and
    supervises ExecStart=cloudflare-mesh start alongside warp-svc.service,
  * install and update gate on a bounded warp-cli status Connected probe
    and the updater rolls back on failure,
  * the catalog metadata carries port 18106 as a reserved-only (no local
    listener) entry with honest token/TUN/MASQUE/cloudflared/licence notes.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "cloudflare-mesh-install.sh"
CT = REPO_ROOT / "ct" / "cloudflare-mesh.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "cloudflare-mesh.json"
TOKEN_PLACEHOLDER = "REPLACE_WITH_CLOUDFLARE_MESH_NODE_TOKEN"
VALID_TOKEN = "eyJhIjoi_dummy_TestToken123"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template contains a column-0 ``}`` intact.
    """
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(f"{name}() {{"))
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class CloudflareMeshInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str, env: dict[str, str] | None = None):
        run_env = dict(os.environ)
        if env:
            run_env.update(env)
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=run_env,
        )

    # --- behavioral: token validation / placeholder / env seeding -----

    def test_token_validation_accepts_base64_and_rejects_garbage(self) -> None:
        fn = _extract_function(self.installer, "cloudflare_mesh_token_valid")
        script = (
            f'CLOUDFLARE_MESH_TOKEN_PLACEHOLDER="{TOKEN_PLACEHOLDER}"\n'
            + fn
            + '\ncloudflare_mesh_token_valid "$TEST_TOKEN"\n'
        )
        valid = [
            VALID_TOKEN,
            "eyJhIjoiYWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXoifQ==",
            "A+/=._-z",
        ]
        invalid = [
            "",
            TOKEN_PLACEHOLDER,
            "replace-with-something",
            "bad token with spaces",
            "bad\ttoken",
            "bad;token",
            "bad$(id)token",
            "x" * 8193,
        ]
        for token in valid:
            with self.subTest(kind="valid", token=token[:24]):
                result = self.run_bash(script, env={"TEST_TOKEN": token})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn(token, result.stdout + result.stderr)
        for token in invalid:
            with self.subTest(kind="invalid", token=token[:24]):
                result = self.run_bash(script, env={"TEST_TOKEN": token})
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def _placeholder_script(self, env_file: Path, helpers_source: str):
        helpers = "\n".join(
            _extract_function(helpers_source, name)
            for name in (
                "cloudflare_mesh_env_value",
                "cloudflare_mesh_token_is_placeholder",
            )
        )
        return (
            f'CLOUDFLARE_MESH_ENV_FILE="{env_file}"\n'
            f'CLOUDFLARE_MESH_TOKEN_PLACEHOLDER="{TOKEN_PLACEHOLDER}"\n'
            + helpers
            + "\nif cloudflare_mesh_token_is_placeholder; then echo PLACEHOLDER; "
            "else echo READY; fi\n"
        )

    def test_placeholder_detection_in_both_scripts(self) -> None:
        cases = [
            (f"MESH_NODE_TOKEN={TOKEN_PLACEHOLDER}\n", "PLACEHOLDER"),
            ("MESH_NODE_TOKEN=\n", "PLACEHOLDER"),
            ("", "PLACEHOLDER"),
            (f"MESH_NODE_TOKEN={VALID_TOKEN}\n", "READY"),
        ]
        for name, source in (("ct", self.ct), ("install", self.installer)):
            for content, expected in cases:
                with self.subTest(script=name, expected=expected, content=content[:30]):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "cloudflare-mesh.env"
                        env_file.write_text(content)
                        result = self.run_bash(
                            self._placeholder_script(env_file, source)
                        )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), expected)

    def test_seed_env_file_mode600_once_and_never_printed(self) -> None:
        fn = _extract_function(self.installer, "cloudflare_mesh_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "dir" / "cloudflare-mesh.env"
            script = (
                f'CLOUDFLARE_MESH_ENV_FILE="{env_file}"\n'
                f'CLOUDFLARE_MESH_TOKEN_PLACEHOLDER="{TOKEN_PLACEHOLDER}"\n'
                + fn
                + f'\ncloudflare_mesh_seed_env_file "{VALID_TOKEN}"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(VALID_TOKEN, result.stdout + result.stderr)
            self.assertTrue(env_file.is_file())
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertIn(f"MESH_NODE_TOKEN={VALID_TOKEN}\n", env_file.read_text())
            self.assertNotIn(TOKEN_PLACEHOLDER, env_file.read_text())

            # A second call with another token must preserve the first file.
            script2 = (
                f'CLOUDFLARE_MESH_ENV_FILE="{env_file}"\n'
                f'CLOUDFLARE_MESH_TOKEN_PLACEHOLDER="{TOKEN_PLACEHOLDER}"\n'
                + fn
                + '\ncloudflare_mesh_seed_env_file "different-token-value"\n'
            )
            result2 = self.run_bash(script2)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertIn(f"MESH_NODE_TOKEN={VALID_TOKEN}\n", env_file.read_text())
            self.assertNotIn("different-token-value", env_file.read_text())

    def test_seed_env_file_without_token_writes_placeholder(self) -> None:
        fn = _extract_function(self.installer, "cloudflare_mesh_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "cloudflare-mesh.env"
            script = (
                f'CLOUDFLARE_MESH_ENV_FILE="{env_file}"\n'
                f'CLOUDFLARE_MESH_TOKEN_PLACEHOLDER="{TOKEN_PLACEHOLDER}"\n'
                + fn
                + '\ncloudflare_mesh_seed_env_file ""\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertIn(
                f"MESH_NODE_TOKEN={TOKEN_PLACEHOLDER}\n", env_file.read_text()
            )

    # --- behavioral: bounded Connected probe --------------------------

    def _run_probe(self, source: str, status_output: str):
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "cloudflare_mesh_health_once",
                "cloudflare_mesh_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            stub_bin = Path(tmp) / "bin"
            stub_bin.mkdir()
            stub = stub_bin / "warp-cli"
            stub.write_text(
                "#!/bin/bash\n"
                'printf \'%s\\n\' "$*" >>"${PROBE_LOG}"\n'
                "printf '%s\\n' \"${PROBE_STATUS}\"\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)
            log = Path(tmp) / "warp.log"
            script = helpers + "\ncloudflare_mesh_wait_for_health\n"
            result = self.run_bash(
                script,
                env={
                    "PATH": f"{stub_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "PROBE_LOG": str(log),
                    "PROBE_STATUS": status_output,
                },
            )
            calls = log.read_text() if log.exists() else ""
        return result, calls

    def test_connected_probe_writes_success_and_uses_status(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(script=name):
                result, calls = self._run_probe(source, "Status update: Connected")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("--accept-tos status", calls)

    def test_disconnected_probe_fails(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(script=name):
                fn = _extract_function(source, "cloudflare_mesh_health_once")
                with tempfile.TemporaryDirectory() as tmp:
                    stub_bin = Path(tmp) / "bin"
                    stub_bin.mkdir()
                    stub = stub_bin / "warp-cli"
                    stub.write_text("#!/bin/bash\necho 'Status update: Disconnected'\n")
                    stub.chmod(0o755)
                    result = self.run_bash(
                        fn + "\ncloudflare_mesh_health_once\n",
                        env={
                            "PATH": f"{stub_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
                        },
                    )
                    self.assertNotEqual(result.returncode, 0)

    # --- structural: ct script ----------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_exports_token_and_tun(self) -> None:
        self.assertIn('APP="Cloudflare Mesh"', self.ct)
        self.assertIn('NSAPP="cloudflare-mesh"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('var_tun="${var_tun:-yes}"', self.ct)
        self.assertIn("export var_cloudflare_mesh_token=", self.ct)
        self.assertIn("export var_cloudflare_mesh_version=", self.ct)

    def test_ct_update_uses_pinned_version_and_rolls_back(self) -> None:
        self.assertIn("cloudflare-mesh-latest", self.ct)
        self.assertIn('local version="2026.9.3927.0"', self.ct)
        self.assertIn('tap_pkg_update cloudflare-mesh "$version"', self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback cloudflare-mesh", self.ct)
        self.assertGreaterEqual(self.ct.count("cloudflare_mesh_wait_for_health"), 3)
        self.assertGreaterEqual(self.ct.count("cloudflare_mesh_rollback_and_probe"), 3)

    # --- structural: installer ----------------------------------------

    def test_upstream_client_installed_via_cloudflare_repo(self) -> None:
        self.assertIn("setup_deb822_repo", self.installer)
        self.assertIn("https://pkg.cloudflareclient.com/pubkey.gpg", self.installer)
        self.assertIn("https://pkg.cloudflareclient.com/", self.installer)
        self.assertIn("$STD apt install -y cloudflare-mesh", self.installer)
        self.assertIn("warp-cli", self.installer)
        self.assertIn("/dev/net/tun", self.installer)

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'CLOUDFLARE_MESH_VERSION="${CLOUDFLARE_MESH_VERSION:-${var_cloudflare_mesh_version:-2026.9.3927.0}}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install cloudflare-mesh "$CLOUDFLARE_MESH_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn("cloudflare-mesh-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("CURL_HTTPS_OPTS", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=cloudflare-mesh", self.installer)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)

    def test_env_file_stable_mode600_and_preserved(self) -> None:
        self.assertIn(
            'CLOUDFLARE_MESH_ENV_FILE="/opt/cloudflare-mesh/cloudflare-mesh.env"',
            self.installer,
        )
        self.assertIn(
            'CLOUDFLARE_MESH_ENV_FILE="/opt/cloudflare-mesh/cloudflare-mesh.env"',
            self.ct,
        )
        self.assertIn('chmod 600 "$CLOUDFLARE_MESH_ENV_FILE"', self.installer)
        self.assertIn("Existing ${CLOUDFLARE_MESH_ENV_FILE} preserved", self.installer)
        self.assertIn(TOKEN_PLACEHOLDER, self.installer)
        self.assertIn("cloudflare_mesh_seed_env_file", self.installer)
        # No msg_* line may interpolate the supplied token variable.
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("$CLOUDFLARE_MESH_TOKEN", line, line)
                self.assertNotIn("$existing_token", line, line)
        for line in self.ct.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("$CLOUDFLARE_MESH_TOKEN", line, line)

    def test_service_wiring(self) -> None:
        self.assertIn(
            "Environment=CLOUDFLARE_MESH_ENV_FILE=${CLOUDFLARE_MESH_ENV_FILE}",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/cloudflare-mesh start", self.installer)
        self.assertIn(
            "ln -sf /opt/cloudflare-mesh/current/bin/cloudflare-mesh", self.installer
        )
        self.assertIn(
            "ln -sf /opt/cloudflare-mesh/current/bin/cloudflare-mesh", self.ct
        )
        self.assertIn("After=network-online.target warp-svc.service", self.installer)
        self.assertIn("systemctl enable -q warp-svc", self.installer)
        self.assertIn("systemctl enable -q cloudflare-mesh", self.installer)
        self.assertNotIn("Environment=MESH_NODE_TOKEN", self.installer)
        self.assertNotIn(
            "EnvironmentFile=/opt/cloudflare-mesh/cloudflare-mesh.env", self.installer
        )

    def test_placeholder_skips_probe_and_real_token_probes(self) -> None:
        # Placeholder path: service enabled but not started, message tells
        # the operator how to set the token. Real-token path: starts and
        # probes, rollback path probes again.
        self.assertIn("if cloudflare_mesh_token_is_placeholder; then", self.installer)
        self.assertIn("Created Service (enabled, not started", self.installer)
        self.assertIn("systemctl restart warp-svc cloudflare-mesh", self.installer)
        self.assertGreaterEqual(
            self.installer.count("cloudflare_mesh_wait_for_health"), 3
        )
        self.assertIn("cloudflare_mesh_rollback_and_probe", self.installer)
        self.assertIn("SECONDS + 120", self.installer)
        self.assertIn("SECONDS + 120", self.ct)
        self.assertIn("timeout 10 warp-cli --accept-tos status", self.installer)
        self.assertIn("timeout 10 warp-cli --accept-tos status", self.ct)

    def test_no_machine_local_paths_or_banners(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
            self.assertNotIn("agent:ready", text, name)
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "cloudflare-mesh")
        self.assertEqual(self.meta["name"], "Cloudflare Mesh")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18106)
        self.assertEqual(
            self.meta["config_path"], "/opt/cloudflare-mesh/cloudflare-mesh.env"
        )
        self.assertEqual(self.meta["categories"], [4])
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/cloudflare-mesh.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 1024)
        self.assertEqual(resources["hdd"], 4)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("18106", notes)
        self.assertIn("reserved-only", notes)
        self.assertIn("MESH_NODE_TOKEN", notes)
        self.assertIn("MASQUE", notes)
        self.assertIn("cloudflared", notes)
        self.assertIn("var_tun", notes + self.meta["description"])
        self.assertIn("2026.9.3927.0", notes)
        self.assertIn("proprietary", notes)
        self.assertIn("rolling back", notes.lower())
        self.assertIn("18106", self.meta["description"])
        self.assertIn("100.96.0.0/12", self.meta["description"])
        # Socketless connector: no local host/port knobs are invented.
        self.assertNotIn("var_cloudflare_mesh_host", self.ct)
        self.assertNotIn("var_cloudflare_mesh_port", self.ct)
        self.assertNotIn("HTTP_PORT", self.installer)


if __name__ == "__main__":
    unittest.main()

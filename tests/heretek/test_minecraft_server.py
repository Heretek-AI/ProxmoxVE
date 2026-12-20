#!/usr/bin/env python3
"""Regression tests for the native Minecraft Server LXC installer (issue #412).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, NSAPP is pinned for the
    space-containing "Minecraft Server" APP name, and the bind/EULA vars
    are exported to the install script,
  * installation fetches Mojang's official ``server.jar`` directly from
    ``piston-meta.mojang.com`` with SHA-1 verification, without tap-pkg.func,
  * Java 25 is provisioned via the core ``setup_java`` helper and
    verified before the service is enabled,
  * the editable server.properties is seeded once from the sample
    with validated host/port and one generated RCON password (mode
    0600, never printed, never regenerated over an existing config),
    with query/RCON disabled and loopback 127.0.0.1:18138 by default,
  * eula.txt is seeded eula=false unless the operator explicitly presets
    MINECRAFT_SERVER_ACCEPT_EULA=true; the installer never accepts the
    EULA for the operator, preserves existing files, and leaves the
    unit installed/enabled but not started until acceptance,
  * the TCP port probe is bounded (timeout + deadline), and install /
    update gate on it; update downloads & SHA-1 verifies before stopping
    the service, backs up the existing jar, writes the version marker
    only after the probe passes, and rolls back on failure,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4
    and 1-65535 ports,
  * catalog metadata matches the ct defaults and documents EULA, RCON,
    loopback/TLS, native update, and proprietary licensing.

Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import socket
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "minecraft-server-install.sh"
CT = REPO_ROOT / "ct" / "minecraft-server.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "minecraft-server.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith((f"{name}() {{", f"function {name}() {{"))
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


class MinecraftServerInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, *, env: dict[str, str] | None = None):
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

    # --- behavioral: validators --------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "minecraft_server_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r b; do\n"
            '  if minecraft_server_host_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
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

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "minecraft_server_port_valid")
        valid = ["1", "80", "18138", "25565", "65535"]
        invalid = ["0", "65536", "-1", "abc", "18 138", "", "999999"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if minecraft_server_port_valid "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: config parsing + probe host ---------------------

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "minecraft_server_config_value",
                "minecraft_server_config_host",
                "minecraft_server_config_port",
                "minecraft_server_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "server.properties"
            config.write_text(config_content)
            script = (
                helpers
                + f'\nMINECRAFT_SERVER_CONFIG_FILE="{config}"\n'
                + 'MINECRAFT_SERVER_DEFAULT_PORT="18138"\n'
                + 'printf "host=%s\\n" "$(minecraft_server_config_host)"\n'
                + 'printf "port=%s\\n" "$(minecraft_server_config_port)"\n'
                + 'printf "probe=%s\\n" "$(minecraft_server_probe_host "$(minecraft_server_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_loopback_defaults_and_last_value_wins(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "server-ip=127.0.0.1\nserver-port=18138\n",
                )
                self.assertEqual(
                    out,
                    {"host": "127.0.0.1", "port": "18138", "probe": "127.0.0.1"},
                )
                out = self._run_config_helpers(
                    source,
                    "server-ip=0.0.0.0\nserver-port=25565\nserver-port=18138\n",
                )
                self.assertEqual(
                    out,
                    {"host": "0.0.0.0", "port": "18138", "probe": "127.0.0.1"},
                )

    def test_config_parse_lan_and_malformed(self) -> None:
        out = self._run_config_helpers(
            self.installer, "server-ip=192.168.31.10\nserver-port=25565\n"
        )
        self.assertEqual(out["probe"], "192.168.31.10")
        self.assertEqual(out["port"], "25565")
        out = self._run_config_helpers(
            self.installer, "server-ip=localhost\nserver-port=18138\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        for content in (
            "server-port=abc\n",
            "server-port=99999\n",
            "server-port=0\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18138")
                self.assertEqual(out["host"], "127.0.0.1")
        out = self._run_config_helpers(
            self.installer, "server-ip=not_a_host;rm\nserver-port=18138\n"
        )
        self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: config/env/eula seeding -------------------------

    _SAMPLE = (
        "# sample\n"
        "server-ip=127.0.0.1\n"
        "server-port=18138\n"
        "enable-query=false\n"
        "enable-rcon=false\n"
        "rcon.password=\n"
        "online-mode=true\n"
    )

    def _seed_helpers(self):
        return "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "minecraft_server_rewrite_config",
                "minecraft_server_seed_config",
            )
        )

    def test_seed_config_patches_values_generates_rcon_once_mode600(self) -> None:
        helpers = self._seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            sample = tmp_path / "sample.properties"
            sample.write_text(self._SAMPLE)
            config = tmp_path / "var" / "server.properties"
            var_dir = config.parent
            script = (
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nMINECRAFT_SERVER_SAMPLE_CONFIG="{sample}"\n'
                + f'MINECRAFT_SERVER_CONFIG_FILE="{config}"\n'
                + f'MINECRAFT_SERVER_VAR_DIR="{var_dir}"\n'
                + 'MINECRAFT_SERVER_HOST="192.168.31.10"\n'
                + 'MINECRAFT_SERVER_PORT="18500"\n'
                + "minecraft_server_seed_config\n"
                + 'cat "$MINECRAFT_SERVER_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(_mode(var_dir), 0o700)
            self.assertEqual(_mode(config), 0o600)
            self.assertIn("server-ip=192.168.31.10", result.stdout)
            self.assertIn("server-port=18500", result.stdout)
            self.assertIn("enable-query=false", result.stdout)
            self.assertIn("enable-rcon=false", result.stdout)
            self.assertIn("online-mode=true", result.stdout)
            match = re.search(r"^rcon\.password=([0-9a-f]{48})$", result.stdout, re.M)
            self.assertIsNotNone(match, result.stdout)
            self.assertNotIn(match.group(1), result.stderr)
            first_password = match.group(1)
            result2 = self.run_bash(script)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            self.assertIn(f"rcon.password={first_password}", result2.stdout)

    def test_seed_config_existing_preserved_and_missing_sample_fails(self) -> None:
        helpers = self._seed_helpers()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            config = tmp_path / "server.properties"
            config.write_text("server-port=25565\nrcon.password=mine\n")
            config.chmod(0o644)
            sample = tmp_path / "missing.properties"
            script = (
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nMINECRAFT_SERVER_SAMPLE_CONFIG="{sample}"\n'
                + f'MINECRAFT_SERVER_CONFIG_FILE="{config}"\n'
                + f'MINECRAFT_SERVER_VAR_DIR="{tmp_path}"\n'
                + 'MINECRAFT_SERVER_HOST="127.0.0.1"\n'
                + 'MINECRAFT_SERVER_PORT="18138"\n'
                + "minecraft_server_seed_config\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                config.read_text().strip(), "server-port=25565\nrcon.password=mine"
            )
            self.assertEqual(_mode(config), 0o600)

            missing = tmp_path / "fresh.properties"
            script_missing = (
                "msg_error() { printf '%s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nMINECRAFT_SERVER_SAMPLE_CONFIG="{sample}"\n'
                + f'MINECRAFT_SERVER_CONFIG_FILE="{missing}"\n'
                + f'MINECRAFT_SERVER_VAR_DIR="{tmp_path}"\n'
                + 'MINECRAFT_SERVER_HOST="127.0.0.1"\n'
                + 'MINECRAFT_SERVER_PORT="18138"\n'
                + "minecraft_server_seed_config\n"
            )
            failed = self.run_bash(script_missing)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("sample config not found", failed.stderr)
            self.assertFalse(missing.exists())

    def test_seed_eula_opt_in_and_preservation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("minecraft_server_seed_eula", "minecraft_server_eula_accepted")
        )
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            for accept, expected in (("false", "eula=false"), ("true", "eula=true")):
                with self.subTest(accept=accept):
                    eula = tmp_path / f"eula-{accept}.txt"
                    script = (
                        helpers
                        + f'\nMINECRAFT_SERVER_EULA_FILE="{eula}"\n'
                        + f'MINECRAFT_SERVER_ACCEPT_EULA="{accept}"\n'
                        + "minecraft_server_seed_eula\n"
                        + 'cat "$MINECRAFT_SERVER_EULA_FILE"\n'
                        + "if minecraft_server_eula_accepted; then echo ACCEPTED; else echo NOT_ACCEPTED; fi\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(_mode(eula), 0o600)
                    self.assertIn(expected, result.stdout)
                    self.assertEqual(
                        "ACCEPTED" if accept == "true" else "NOT_ACCEPTED",
                        result.stdout.splitlines()[-1],
                    )
            existing = tmp_path / "eula-existing.txt"
            existing.write_text("eula=true\n")
            script = (
                helpers
                + f'\nMINECRAFT_SERVER_EULA_FILE="{existing}"\n'
                + 'MINECRAFT_SERVER_ACCEPT_EULA="false"\n'
                + "minecraft_server_seed_eula\n"
                + "if minecraft_server_eula_accepted; then echo ACCEPTED; else echo NOT_ACCEPTED; fi\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(existing.read_text(), "eula=true\n")
            self.assertEqual(result.stdout.strip(), "ACCEPTED")

    def test_seed_env_mode600_and_preserved(self) -> None:
        fn = _extract_function(self.installer, "minecraft_server_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env_file = tmp_path / "minecraft-server.env"
            script = (
                fn
                + f'\nMINECRAFT_SERVER_ENV_FILE="{env_file}"\n'
                + 'MINECRAFT_SERVER_VAR_DIR="/opt/minecraft-server/var/minecraft-server"\n'
                + "minecraft_server_seed_env\n"
                + 'cat "$MINECRAFT_SERVER_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(_mode(env_file), 0o600)
            self.assertIn(
                "MINECRAFT_SERVER_VAR=/opt/minecraft-server/var/minecraft-server",
                result.stdout,
            )
            self.assertIn('MINECRAFT_SERVER_JAVA_OPTS="-Xms512M -Xmx1G"', result.stdout)
            env_file.write_text("# operator edit\nMINECRAFT_SERVER_VAR=/srv/mc\n")
            result2 = self.run_bash(script)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            self.assertEqual(
                env_file.read_text(), "# operator edit\nMINECRAFT_SERVER_VAR=/srv/mc\n"
            )

    # --- behavioral: Java major + bounded TCP probe + rollback -------

    def test_java_major_parse(self) -> None:
        fn = _extract_function(self.installer, "minecraft_server_java_major")
        with tempfile.TemporaryDirectory() as tmp:
            fakebin = Path(tmp) / "bin"
            fakebin.mkdir()
            java = fakebin / "java"
            java.write_text(
                "#!/bin/sh\necho 'openjdk version \"25.0.1\" 2026-10-20' >&2\n"
            )
            java.chmod(0o755)
            proc = self.run_bash(
                fn + "\nminecraft_server_java_major\n",
                env={"PATH": f"{fakebin}:{os.environ['PATH']}"},
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "25")
            java.write_text(
                "#!/bin/sh\necho 'openjdk version \"21.0.5\" 2025-10-21' >&2\n"
            )
            proc = self.run_bash(
                fn + "\nminecraft_server_java_major\n",
                env={"PATH": f"{fakebin}:{os.environ['PATH']}"},
            )
            self.assertEqual(proc.stdout.strip(), "21")

    def test_tcp_probe_success_and_bounded_failure(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "minecraft_server_config_value",
                "minecraft_server_config_host",
                "minecraft_server_config_port",
                "minecraft_server_probe_host",
                "minecraft_server_wait_for_port",
            )
        )
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 0))
        listener.listen(5)
        port = listener.getsockname()[1]
        self.addCleanup(listener.close)
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "server.properties"
            config.write_text(f"server-ip=127.0.0.1\nserver-port={port}\n")
            script = (
                helpers
                + f'\nMINECRAFT_SERVER_CONFIG_FILE="{config}"\n'
                + 'MINECRAFT_SERVER_DEFAULT_PORT="18138"\n'
                + 'MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS="20"\n'
                + 'MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT="2"\n'
                + "if minecraft_server_wait_for_port; then echo PASS; else echo FAIL; fi\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "PASS")

            closed = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            closed.bind(("127.0.0.1", 0))
            closed_port = closed.getsockname()[1]
            closed.close()
            config.write_text(f"server-ip=0.0.0.0\nserver-port={closed_port}\n")
            script_fail = (
                helpers
                + f'\nMINECRAFT_SERVER_CONFIG_FILE="{config}"\n'
                + 'MINECRAFT_SERVER_DEFAULT_PORT="18138"\n'
                + 'MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS="0"\n'
                + 'MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT="1"\n'
                + "if minecraft_server_wait_for_port; then echo PASS; else echo FAIL; fi\n"
            )
            failed = self.run_bash(script_fail)
            self.assertEqual(failed.returncode, 0, failed.stderr)
            self.assertEqual(failed.stdout.strip(), "FAIL")

    def test_rollback_restores_jar_restarts_and_probes(self) -> None:
        fn = _extract_function(self.ct, "minecraft_server_rollback_and_probe")
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            live = tmp_path / "server.jar"
            bak = tmp_path / "server.jar.bak"
            live.write_text("broken-new", encoding="utf-8")
            bak.write_text("good-old", encoding="utf-8")
            script = (
                f'MINECRAFT_SERVER_JAR="{live}"\n'
                'APP="Minecraft Server"\n'
                'systemctl() { echo "systemctl $*"; }\n'
                'minecraft_server_wait_for_port() { echo "probed"; return 0; }\n'
                'msg_error() { echo "msg_error $*"; }\n'
                + fn
                + f'\nminecraft_server_rollback_and_probe "{bak}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(live.read_text(encoding="utf-8"), "good-old")
            self.assertFalse(bak.exists())
            self.assertIn("systemctl restart minecraft-server", proc.stdout)
            self.assertIn("probed", proc.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_vars(self) -> None:
        self.assertIn('APP="Minecraft Server"', self.ct)
        self.assertIn('NSAPP="minecraft-server"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_minecraft_server_host=", self.ct)
        self.assertIn("export var_minecraft_server_port=", self.ct)
        self.assertIn("export var_minecraft_server_accept_eula=", self.ct)

    def test_no_tap_pkg_banner_or_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap-pkg.func", text, name)
            self.assertNotIn("tap_pkg_", text, name)
            self.assertNotIn("homebrew-tap", text, name)
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn('"http://${', text, name)
            self.assertNotIn("${IP}:", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ---------------------------------------

    def test_community_assignment_before_functions_source(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )

    def test_native_mojang_install_with_sha1(self) -> None:
        self.assertIn(
            'MINECRAFT_SERVER_VERSION="${MINECRAFT_SERVER_VERSION:-latest}"',
            self.installer,
        )
        self.assertIn(
            "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json",
            self.installer,
        )
        self.assertIn("hashlib.sha1", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )

    def test_ct_update_downloads_before_stop_and_rolls_back(self) -> None:
        body = _extract_function(self.ct, "update_script")
        self.assertIn("piston-meta.mojang.com", self.ct)
        self.assertIn("sha1sum -c --status", body)
        self.assertIn("systemctl stop minecraft-server", body)
        self.assertIn("minecraft_server_eula_accepted", body)
        self.assertIn("minecraft_server_rollback_and_probe", body)
        self.assertLess(
            body.index("curl -fsSL"), body.index("systemctl stop minecraft-server")
        )
        self.assertLess(
            body.index("minecraft_server_wait_for_port"),
            body.rindex(
                'printf \'%s\\n\' "$target_ver" >"$MINECRAFT_SERVER_VERSION_FILE"'
            ),
        )

    def test_java25_provisioned_via_setup_java_and_verified(self) -> None:
        self.assertIn('JAVA_VERSION="25" setup_java', self.installer)
        self.assertIn("minecraft_server_java_major", self.installer)
        self.assertIn('MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR="25"', self.installer)
        self.assertIn(
            "requires Java ${MINECRAFT_SERVER_REQUIRED_JAVA_MAJOR} or newer",
            self.installer,
        )
        self.assertIn("ca-certificates", self.installer)
        self.assertIn("openssl", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 24", self.installer)
        self.assertIn('chmod 600 "$MINECRAFT_SERVER_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$MINECRAFT_SERVER_EULA_FILE"', self.installer)
        self.assertIn('chmod 600 "$MINECRAFT_SERVER_ENV_FILE"', self.installer)
        self.assertIn("rcon.password=", self.installer)
        self.assertIn("never printed", self.installer)
        self.assertIn("never regenerated", self.installer.lower())
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("rcon_password", "rcon_password_value"):
                    self.assertNotIn(var, line, line)
        self.assertNotIn("sed -i", self.installer)
        self.assertIn("minecraft_server_rewrite_config", self.installer)

    def test_config_paths_stable(self) -> None:
        for path in (
            'MINECRAFT_SERVER_VAR_DIR="/opt/minecraft-server/var/minecraft-server"',
            'MINECRAFT_SERVER_CONFIG_FILE="/opt/minecraft-server/var/minecraft-server/server.properties"',
            'MINECRAFT_SERVER_EULA_FILE="/opt/minecraft-server/var/minecraft-server/eula.txt"',
            'MINECRAFT_SERVER_ENV_FILE="/opt/minecraft-server/minecraft-server.env"',
        ):
            self.assertIn(path, self.installer)
        for path in (
            'MINECRAFT_SERVER_CONFIG_FILE="/opt/minecraft-server/var/minecraft-server/server.properties"',
            'MINECRAFT_SERVER_EULA_FILE="/opt/minecraft-server/var/minecraft-server/eula.txt"',
        ):
            self.assertIn(path, self.ct)
        self.assertIn("MINECRAFT_SERVER_VAR=", self.installer)
        self.assertIn("/usr/local/bin/minecraft-server", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${MINECRAFT_SERVER_ENV_FILE}", self.installer)
        self.assertIn(
            "Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/minecraft-server", self.installer)
        self.assertIn("WorkingDirectory=${MINECRAFT_SERVER_VAR_DIR}", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("systemctl daemon-reload", self.installer)
        self.assertIn("systemctl enable -q minecraft-server", self.installer)
        self.assertIn("systemctl restart minecraft-server", self.installer)
        self.assertIn("systemctl start minecraft-server", self.installer)
        self.assertIn("NOT started", self.installer)

    # --- structural: probe -------------------------------------------

    def test_bounded_tcp_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("minecraft_server_wait_for_port", text, name)
            self.assertIn(
                "SECONDS + MINECRAFT_SERVER_PROBE_TIMEOUT_SECONDS", text, name
            )
            self.assertIn(
                'timeout "$MINECRAFT_SERVER_PROBE_CONNECT_TIMEOUT"', text, name
            )
            self.assertIn("/dev/tcp/", text, name)
            self.assertNotIn("wait -n", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "minecraft-server")
        self.assertEqual(self.meta["name"], "Minecraft Server")
        self.assertEqual(self.meta["categories"], [24])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18138)
        self.assertEqual(
            self.meta["config_path"],
            "/opt/minecraft-server/var/minecraft-server/server.properties",
        )
        self.assertEqual(
            self.meta["documentation"],
            "https://www.minecraft.net/en-us/download/server",
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/minecraft-server.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("Minecraft EULA", notes)
        self.assertIn("eula=false", notes)
        self.assertIn("eula=true", notes)
        self.assertIn("18138", notes)
        self.assertIn("NO TLS", notes)
        self.assertIn("online-mode=false", notes)
        self.assertIn("RCON", notes)
        self.assertIn("Java 25", notes)
        self.assertIn("SHA-1", notes)
        self.assertIn("proprietary", notes.lower())


    def test_native_guard_and_backup_before_stop(self) -> None:
        self.assertIn(
            'if [[ ! -s "$MINECRAFT_SERVER_JAR" || ! -x /usr/local/bin/minecraft-server ]]; then',
            self.ct,
        )
        update = _extract_function(self.ct, "update_script")
        self.assertLess(
            update.index('cp -a "$MINECRAFT_SERVER_JAR" "$backup_jar"'),
            update.index("systemctl stop minecraft-server"),
        )

if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the Immich Power Tools LXC installer (issue #366).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install immich-power-tools`` with an exact version pin
    (default 0.26.0, the formula-pinned version) and the per-package
    release base, failing closed until the artifact is published,
  * Node.js 22 (the upstream Dockerfile runner major) is provisioned;
    Immich and its PostgreSQL database stay external with non-empty
    placeholder DB_* values, and no PostgreSQL server is installed,
  * the mode-0600 env file is seeded once outside the versioned keg,
    the generated JWT_SECRET is never regenerated over an existing
    file and never printed, and the packaged upstream sample is copied
    only if absent,
  * install and update gate on a bounded ``GET /api/health`` probe and
    the update rolls back when restart or probe fails after a swap,
  * host/port/version validation accepts only loopback/wildcard/IPv4
    binds, valid ports, and exact non-traversal versions,
  * metadata carries the honest tap release status and external
    dependency notes.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "immich-power-tools-install.sh"
CT = REPO_ROOT / "ct" / "immich-power-tools.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "immich-power-tools.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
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


class ImmichPowerToolsInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
        )

    # --- behavioral: hostname / port / version validators ------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "immich_power_tools_host_valid")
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
            "\nwhile IFS= read -r h; do\n"
            '  if immich_power_tools_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "immich_power_tools_port_valid")
        script = (
            "msg_error() { :; }\n" + fn + "\nwhile IFS= read -r p; do\n"
            '  if immich_power_tools_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        valid = ["1", "18058", "65535"]
        invalid = ["0", "65536", "abc", "", "-1", "18 058"]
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

    def test_version_validation(self) -> None:
        fn = _extract_function(self.installer, "immich_power_tools_version_valid")
        valid = ["0.26.0", "v0.26.0", "1.0.0-rc1"]
        invalid = [
            "latest",
            "0.26..0",
            "../0.26.0",
            "",
            "bad version",
            "-0.26.0",
            "0.26.0+build1",
        ]
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if immich_power_tools_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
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
        for version in valid:
            self.assertIn(f"OK {version}", lines)
        for version in invalid:
            self.assertIn(f"BAD {version}", lines)

    # --- behavioral: env parsing + probe host ------------------------

    def _run_config_helpers(self, source: str, content: str) -> dict[str, str]:
        env_fn = _extract_function(source, "immich_power_tools_env_value")
        host_fn = _extract_function(source, "immich_power_tools_env_host")
        port_fn = _extract_function(source, "immich_power_tools_env_port")
        probe_fn = _extract_function(source, "immich_power_tools_probe_host")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "env"
            env_file.write_text(content, encoding="utf-8")
            script = "\n".join(
                [env_fn, host_fn, port_fn, probe_fn]
                + [
                    f'IMMICH_POWER_TOOLS_ENV_FILE="{env_file}"',
                    'IMMICH_POWER_TOOLS_HOST="127.0.0.1"',
                    'IMMICH_POWER_TOOLS_PORT="18058"',
                    'printf "host=%s\\n" "$(immich_power_tools_env_host)"',
                    'printf "port=%s\\n" "$(immich_power_tools_env_port)"',
                    'printf "probe=%s\\n" "$(immich_power_tools_probe_host "$(immich_power_tools_env_host)")"',
                ]
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_defaults_and_values(self) -> None:
        out = self._run_config_helpers(
            self.installer,
            "IMMICH_POWER_TOOLS_HOSTNAME=127.0.0.1\nPORT=18058\n",
        )
        self.assertEqual(
            out, {"host": "127.0.0.1", "port": "18058", "probe": "127.0.0.1"}
        )
        out = self._run_config_helpers(
            self.installer,
            "IMMICH_POWER_TOOLS_HOSTNAME=0.0.0.0\nPORT=8536\n",
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "8536")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_config_helpers(
            self.installer,
            "IMMICH_POWER_TOOLS_HOSTNAME=192.168.31.10\nPORT=18058\n",
        )
        self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "IMMICH_POWER_TOOLS_HOSTNAME=not a host\nPORT=abc\n",
            "IMMICH_POWER_TOOLS_HOSTNAME=\nPORT=99999\n",
            "PORT=0\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18058")

    def test_ct_config_helpers_use_same_keys_and_defaults(self) -> None:
        host_fn = _extract_function(self.ct, "immich_power_tools_config_host")
        port_fn = _extract_function(self.ct, "immich_power_tools_config_port")
        value_fn = _extract_function(self.ct, "immich_power_tools_env_value")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "env"
            env_file.write_text(
                "IMMICH_POWER_TOOLS_HOSTNAME=0.0.0.0\nPORT=19000\n",
                encoding="utf-8",
            )
            script = "\n".join(
                [value_fn, host_fn, port_fn]
                + [
                    f'IMMICH_POWER_TOOLS_ENV_FILE="{env_file}"',
                    'printf "host=%s\\n" "$(immich_power_tools_config_host)"',
                    'printf "port=%s\\n" "$(immich_power_tools_config_port)"',
                ]
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                dict(
                    line.split("=", 1)
                    for line in result.stdout.splitlines()
                    if "=" in line
                ),
                {"host": "0.0.0.0", "port": "19000"},
            )
            env_file.write_text("PORT=99999\n", encoding="utf-8")
            result = self.run_bash(script)
            self.assertEqual(
                dict(
                    line.split("=", 1)
                    for line in result.stdout.splitlines()
                    if "=" in line
                ),
                {"host": "127.0.0.1", "port": "18058"},
            )

    # --- behavioral: bounded health probe ---------------------------

    def _run_health_once(self, body: str, code: str) -> tuple[int, list[str]]:
        fn = _extract_function(self.installer, "immich_power_tools_health_once")
        with tempfile.TemporaryDirectory() as tmp:
            args_file = Path(tmp) / "args"
            fake_curl = Path(tmp) / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                f'printf "%s\\n" "$@" >> "{args_file}"\n'
                f"printf '%s\\n%s' '{body}' '{code}'\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            script = (
                "export PATH="
                + str(fake_curl.parent)
                + ':"$PATH"\n'
                + fn
                + '\nimmich_power_tools_health_once "http://127.0.0.1:18058/api/health"\n'
            )
            result = self.run_bash(script)
            args = args_file.read_text().splitlines() if args_file.exists() else []
        return result.returncode, args

    def test_health_probe_accepts_upstream_healthy_response(self) -> None:
        code, args = self._run_health_once('{"status":"healthy"}', "200")
        self.assertEqual(code, 0, args)
        self.assertIn("--connect-timeout", args)
        self.assertIn("--max-time", args)
        self.assertIn("5", args)
        self.assertIn("--proto", args)
        self.assertIn("=http", args)
        self.assertIn("http://127.0.0.1:18058/api/health", args)

    def test_health_probe_rejects_non_200_or_unhealthy_body(self) -> None:
        for body, status in (
            ('{"status":"healthy"}', "500"),
            ('{"status":"starting"}', "200"),
            ("not json", "200"),
        ):
            with self.subTest(body=body, status=status):
                code, _ = self._run_health_once(body, status)
                self.assertNotEqual(code, 0)

    # --- behavioral: sample + env seeding ---------------------------

    def test_seed_sample_only_when_absent(self) -> None:
        fn = _extract_function(self.installer, "immich_power_tools_seed_sample")
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source.sample"
            dest = Path(tmp) / "dest.env.sample"
            source.write_text("IMMICH_URL=first\n", encoding="utf-8")
            script = (
                fn
                + f'\nIMMICH_POWER_TOOLS_SAMPLE_FILE="{dest}"\n'
                + f'IMMICH_POWER_TOOLS_SAMPLE_SOURCE="{source}"\n'
                + "immich_power_tools_seed_sample\n"
                + 'cat "$IMMICH_POWER_TOOLS_SAMPLE_FILE"\n'
                + 'stat -c %a "$IMMICH_POWER_TOOLS_SAMPLE_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            self.assertEqual(lines[0], "IMMICH_URL=first")
            self.assertEqual(int(lines[1], 8), 0o600)

            source.write_text("IMMICH_URL=second\n", encoding="utf-8")
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines()[0], "IMMICH_URL=first")

    def test_ensure_env_creates_mode600_and_preserves_existing(self) -> None:
        fn = _extract_function(self.installer, "immich_power_tools_ensure_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "immich-power-tools.env"
            state_dir = Path(tmp) / "var"
            script = (
                fn
                + f'\nIMMICH_POWER_TOOLS_ENV_FILE="{env_file}"\n'
                + f'IMMICH_POWER_TOOLS_STATE_DIR="{state_dir}"\n'
                + 'IMMICH_POWER_TOOLS_HOST="127.0.0.1"\n'
                + 'IMMICH_POWER_TOOLS_PORT="18058"\n'
                + 'immich_power_tools_ensure_env "$1"\n'
            )
            result = self.run_bash(f"set -- secret-first; {script}")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(env_file.exists())
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(state_dir.stat().st_mode), 0o700)
            content = env_file.read_text(encoding="utf-8")
            self.assertIn("JWT_SECRET=secret-first", content)
            self.assertIn("IMMICH_URL=http://127.0.0.1:2283", content)
            self.assertIn("DB_PORT=5432", content)
            self.assertIn("DB_DATABASE_NAME=immich", content)
            self.assertIn("DB_USERNAME=replace-with-immich-db-username", content)
            self.assertIn("DB_PASSWORD=replace-with-immich-db-password", content)
            self.assertIn("DB_HOST=replace-with-immich-db-host", content)
            self.assertIn("IMMICH_POWER_TOOLS_HOSTNAME=127.0.0.1", content)
            self.assertIn("PORT=18058", content)
            self.assertIn(f"APP_DB_PATH={state_dir}/app.db", content)
            self.assertIn("IMMICH_POWER_TOOLS_VAR=/opt/immich-power-tools/var", content)

            result = self.run_bash(f"set -- secret-second; {script}")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.read_text(encoding="utf-8"), content)
            self.assertIn(
                "JWT_SECRET=secret-first", env_file.read_text(encoding="utf-8")
            )
            self.assertNotIn("secret-second", env_file.read_text(encoding="utf-8"))

    def test_ensure_env_refuses_empty_secret_when_absent(self) -> None:
        fn = _extract_function(self.installer, "immich_power_tools_ensure_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "immich-power-tools.env"
            state_dir = Path(tmp) / "var"
            script = (
                fn
                + f'\nIMMICH_POWER_TOOLS_ENV_FILE="{env_file}"\n'
                + f'IMMICH_POWER_TOOLS_STATE_DIR="{state_dir}"\n'
                + 'IMMICH_POWER_TOOLS_HOST="127.0.0.1"\n'
                + 'IMMICH_POWER_TOOLS_PORT="18058"\n'
                + 'immich_power_tools_ensure_env ""\n'
            )
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(env_file.exists())

    # --- structural: ct script --------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('APP="Immich Power Tools"', self.ct)
        self.assertIn('NSAPP="immich-power-tools"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_immich_power_tools_host=", self.ct)
        self.assertIn("export var_immich_power_tools_port=", self.ct)
        vars_call = self.ct.index("\nvariables\n")
        self.assertGreater(self.ct.index('NSAPP="immich-power-tools"'), vars_call)

    def test_ct_update_pin_fail_closed_and_rollback(self) -> None:
        self.assertIn("immich-power-tools-latest", self.ct)
        self.assertIn(
            'tap_pkg_update immich-power-tools "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn('local version="0.26.0"', self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback immich-power-tools", self.ct)
        self.assertIn("immich_power_tools_wait_for_health", self.ct)
        self.assertIn("immich_power_tools_rollback_and_probe", self.ct)

    def test_ct_and_install_footer_and_hygiene(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
        self.assertIn("18058", self.ct)

    # --- structural: installer --------------------------------------

    def test_tap_install_with_pin_var_release_base_and_fail_closed(self) -> None:
        self.assertIn(
            'IMMICH_POWER_TOOLS_VERSION="${IMMICH_POWER_TOOLS_VERSION:-0.26.0}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install immich-power-tools "$IMMICH_POWER_TOOLS_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("immich-power-tools-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=immich-power-tools", self.installer)
        self.assertIn("TAP_RELEASE_BASE", self.installer)
        self.assertIn("--proto '=https'", self.installer)
        self.assertIn("--proto-redir '=https'", self.installer)
        self.assertIn("--tlsv1.2", self.installer)

    def test_node22_provisioned_and_external_database_not_installed(self) -> None:
        self.assertIn('NODE_VERSION="22" setup_nodejs', self.installer)
        self.assertIn('"$node_major" != "22"', self.installer)
        self.assertNotIn("setup_postgresql", self.installer)
        self.assertNotIn("libpq5", self.installer)
        self.assertIn("DB_USERNAME=replace-with-immich-db-username", self.installer)
        self.assertIn("DB_PASSWORD=replace-with-immich-db-password", self.installer)
        self.assertIn("DB_HOST=replace-with-immich-db-host", self.installer)
        self.assertIn("DB_DATABASE_NAME=immich", self.installer)
        self.assertIn("IMMICH_URL=http://127.0.0.1:2283", self.installer)

    def test_secret_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -base64 32", self.installer)
        self.assertIn('chmod 600 "$IMMICH_POWER_TOOLS_ENV_FILE"', self.installer)
        self.assertIn(
            "Existing ${IMMICH_POWER_TOOLS_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("immich_power_tools_jwt_secret", line, line)
                self.assertNotIn("$jwt_secret", line, line)

    def test_env_file_outside_versioned_keg_and_sample_seed(self) -> None:
        self.assertIn(
            'IMMICH_POWER_TOOLS_ENV_FILE="/opt/immich-power-tools/immich-power-tools.env"',
            self.installer,
        )
        self.assertIn(
            'IMMICH_POWER_TOOLS_SAMPLE_FILE="/opt/immich-power-tools/immich-power-tools.env.sample"',
            self.installer,
        )
        self.assertIn(
            'IMMICH_POWER_TOOLS_SAMPLE_SOURCE="/opt/immich-power-tools/current/share/immich-power-tools/.env.sample"',
            self.installer,
        )
        self.assertIn("immich_power_tools_seed_sample", self.installer)
        self.assertIn(
            'IMMICH_POWER_TOOLS_STATE_DIR="/opt/immich-power-tools/var"', self.installer
        )
        self.assertIn("chmod 700", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${IMMICH_POWER_TOOLS_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/immich-power-tools", self.installer)
        self.assertIn("WorkingDirectory=/opt/immich-power-tools", self.installer)
        self.assertIn(
            "ln -sf /opt/immich-power-tools/current/bin/immich-power-tools /usr/local/bin/immich-power-tools",
            self.installer,
        )
        self.assertIn("systemctl enable -q immich-power-tools", self.installer)
        self.assertIn("systemctl restart immich-power-tools", self.installer)
        self.assertIn("IMMICH_POWER_TOOLS_NODE", self.installer)

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/api/health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("immich_power_tools_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn('"healthy"', text, name)
        self.assertIn("immich_power_tools_health_once", self.ct)
        self.assertIn("immich_power_tools_health_once", self.installer)

    # --- structural: metadata ---------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "immich-power-tools")
        self.assertEqual(self.meta["name"], "Immich Power Tools")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18058)
        self.assertEqual(
            self.meta["config_path"],
            "/opt/immich-power-tools/immich-power-tools.env",
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertIn(13, self.meta["categories"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/immich-power-tools.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("0.26.0", notes)
        self.assertIn("18058", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("Immich 3.0", notes)
        self.assertIn("JWT_SECRET", notes)
        self.assertIn("placeholder", notes)
        self.assertIn("TLS", notes)
        self.assertIn("AGPL-3.0-only", notes)
        self.assertIn("immich-power-tools-latest", notes)
        self.assertIn("fails closed", notes)


if __name__ == "__main__":
    unittest.main()

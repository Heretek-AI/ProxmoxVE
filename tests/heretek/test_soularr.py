#!/usr/bin/env python3
"""Regression tests for the Soularr LXC installer (issue #323).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed, NSAPP is pinned, and
    optional var_soularr_host/var_soularr_port overrides are exported,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install soularr`` with an exact version pin (default
    1.2.3, the formula-pinned version), the per-package soularr-latest
    release base, and fails closed until that release exists (the tap
    formula notes Python runtime relocation is deferred),
  * CPython 3.12 is provisioned via setup_uv and put on PATH as
    python3.12 because the packaged wheels are cp312 builds,
  * the loopback-only host validator, port/version validation reject
    unsafe inputs, and the service env + config.ini are seeded once
    (mode 0600) outside the versioned keg, preserve existing files,
    and keep API keys out of the service env,
  * install and update gate on a bounded GET / WebUI probe and the
    update rolls back conditionally when the probe fails after a swap,
  * metadata fields match the script and document honest limits.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "soularr-install.sh"
CT = REPO_ROOT / "ct" / "soularr.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "soularr.json"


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


class SoularrInstallerTests(unittest.TestCase):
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

    # --- behavioral: validators ---------------------------------------

    def test_host_validation_is_loopback_only(self) -> None:
        fn = _extract_function(self.installer, "soularr_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "127.255.255.254",
            "localhost",
            "::1",
            "[::1]",
        ]
        invalid = [
            "0.0.0.0",
            "192.168.31.10",
            "10.0.0.1",
            "example.com",
            "127.0.0.256",
            "127.00.0.1",
            "127.0.0",
            "1.2.3.4.5",
            "127.0.0.1/32",
            "host name",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if soularr_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "soularr_port_valid")
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if soularr_port_valid "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            "done\n"
        )
        valid = ["1", "18047", "65535"]
        invalid = ["0", "65536", "abc", "", "18047x", "-1"]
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

    def test_version_validation_rejects_latest_and_traversal(self) -> None:
        fn = _extract_function(self.installer, "soularr_version_valid")
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if soularr_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
            "done\n"
        )
        valid = ["1.2.3", "1.2.3-rc1", "v1.2.3", "1"]
        invalid = ["latest", "1..2", "../1.2.3", "1.2/3", "", ".hidden", "1.2.3 "]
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

    # --- behavioral: env/config helpers + probe -----------------------

    def _run_ct_config_helpers(self, content: str) -> dict:
        helpers = "\n".join(
            _extract_function(self.ct, name)
            for name in (
                "soularr_env_value",
                "soularr_config_host",
                "soularr_config_port",
                "soularr_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "soularr.env"
            env_file.write_text(content)
            script = (
                helpers
                + f'\nSOULARR_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(soularr_config_host)"\n'
                + 'printf "port=%s\\n" "$(soularr_config_port)"\n'
                + 'printf "probe=%s\\n" "$(soularr_probe_host "$(soularr_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_ct_config_parse_defaults_and_overrides(self) -> None:
        out = self._run_ct_config_helpers(
            "SOULARR_HOST=127.0.0.1\nSOULARR_PORT=18047\n"
        )
        self.assertEqual(
            out, {"host": "127.0.0.1", "port": "18047", "probe": "127.0.0.1"}
        )
        out = self._run_ct_config_helpers(
            "SOULARR_HOST=localhost\nSOULARR_PORT=19000\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "19000")
        out = self._run_ct_config_helpers("SOULARR_HOST=::1\nSOULARR_PORT=18047\n")
        self.assertEqual(out["host"], "::1")
        self.assertEqual(out["probe"], "[::1]")

    def test_ct_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "SOULARR_HOST=not a host\nSOULARR_PORT=abc\n",
            "SOULARR_PORT=99999\n",
            "SOULARR_PORT=0\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_ct_config_helpers(content)
                self.assertEqual(out["port"], "18047")
                self.assertEqual(out["host"], "127.0.0.1")

    def test_probe_urls_are_loopback_and_bounded(self) -> None:
        for name, source, host_fn in (
            ("install", self.installer, "soularr_env_host"),
            ("ct", self.ct, "soularr_config_host"),
        ):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "soularr_env_value",
                    host_fn,
                    "soularr_env_port" if name == "install" else "soularr_config_port",
                    "soularr_probe_host",
                    "soularr_wait_for_health",
                )
            )
            for content, expected_url in (
                (
                    "SOULARR_HOST=127.0.0.1\nSOULARR_PORT=18047\n",
                    "http://127.0.0.1:18047/",
                ),
                (
                    "SOULARR_HOST=localhost\nSOULARR_PORT=19000\n",
                    "http://127.0.0.1:19000/",
                ),
                ("SOULARR_HOST=::1\nSOULARR_PORT=18047\n", "http://[::1]:18047/"),
            ):
                with self.subTest(source=name, content=content):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "soularr.env"
                        env_file.write_text(content)
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nSOULARR_ENV_FILE="{env_file}"\n'
                            + 'SOULARR_HOST="127.0.0.1"\n'
                            + 'SOULARR_PORT="18047"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '200'; }\n"
                            + "soularr_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--proto", args)
                    self.assertFalse(
                        any(
                            a.startswith("http://")
                            and "127.0.0.1" not in a
                            and "::1" not in a
                            for a in args
                        ),
                        args,
                    )

    # --- behavioral: env + config seeding -----------------------------

    def test_seed_env_creates_mode600_without_secrets_and_preserves(self) -> None:
        fn = _extract_function(self.installer, "soularr_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "opt" / "soularr.env"
            var_dir = Path(tmp) / "opt" / "var" / "soularr"
            script = (
                'msg_info() { :; }; msg_ok() { :; }; msg_error() { echo "ERR:$*" >&2; }\n'
                + fn
                + f'\nSOULARR_ENV_FILE="{env_file}"\n'
                + f'SOULARR_VAR_DIR="{var_dir}"\n'
                + 'SOULARR_HOST="127.0.0.1"\n'
                + 'SOULARR_PORT="18047"\n'
                + "soularr_seed_env\n"
                + 'stat -c %a "$SOULARR_ENV_FILE"\n'
                + 'cat "$SOULARR_ENV_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            self.assertEqual(lines[0], "600")
            body = "\n".join(lines[1:])
            self.assertIn("SOULARR_HOST=127.0.0.1", body)
            self.assertIn("SOULARR_PORT=18047", body)
            self.assertIn("SOULARR_VAR=/", body)
            self.assertIn("SCRIPT_INTERVAL=300", body)
            self.assertIn("WEBUI_ENABLED=true", body)
            self.assertIsNone(re.search(r"^[A-Z_]*API", body, re.MULTILINE))
            self.assertNotIn("api_key=", body.lower())

            # Existing file is preserved unchanged.
            env_file.write_text("SOULARR_HOST=127.0.0.1\nSOULARR_PORT=19999\n")
            script2 = (
                'msg_info() { :; }; msg_ok() { :; }; msg_error() { echo "ERR:$*" >&2; }\n'
                + fn
                + f'\nSOULARR_ENV_FILE="{env_file}"\n'
                + f'SOULARR_VAR_DIR="{var_dir}"\n'
                + 'SOULARR_HOST="127.0.0.1"\n'
                + 'SOULARR_PORT="18047"\n'
                + "soularr_seed_env\n"
                + 'cat "$SOULARR_ENV_FILE"\n'
            )
            result2 = self.run_bash(script2)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            self.assertEqual(
                result2.stdout, "SOULARR_HOST=127.0.0.1\nSOULARR_PORT=19999\n"
            )

    def test_seed_config_copies_sample_once_mode600_and_fails_closed(self) -> None:
        fn = _extract_function(self.installer, "soularr_seed_config")
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "config.ini.sample"
            sample.write_text(
                "[Lidarr]\napi_key = placeholder\n[Slskd]\napi_key = placeholder\n"
            )
            config = Path(tmp) / "var" / "config.ini"
            script = (
                'msg_info() { :; }; msg_ok() { :; }; msg_error() { echo "ERR:$*" >&2; }\n'
                + fn
                + f'\nSOULARR_CONFIG_FILE="{config}"\n'
                + f'SOULARR_SAMPLE_CONFIG="{sample}"\n'
                + "soularr_seed_config\n"
                + 'stat -c %a "$SOULARR_CONFIG_FILE"\n'
                + 'cat "$SOULARR_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            self.assertEqual(lines[0], "600")
            self.assertIn("[Lidarr]", "\n".join(lines[1:]))
            self.assertIn("[Slskd]", "\n".join(lines[1:]))

            # Operator edits are preserved on re-run.
            config.write_text("[Lidarr]\napi_key = real\n")
            script2 = (
                'msg_info() { :; }; msg_ok() { :; }; msg_error() { echo "ERR:$*" >&2; }\n'
                + fn
                + f'\nSOULARR_CONFIG_FILE="{config}"\n'
                + f'SOULARR_SAMPLE_CONFIG="{sample}"\n'
                + "soularr_seed_config\n"
                + 'cat "$SOULARR_CONFIG_FILE"\n'
            )
            result2 = self.run_bash(script2)
            self.assertEqual(result2.returncode, 0, result2.stderr)
            self.assertEqual(result2.stdout, "[Lidarr]\napi_key = real\n")

            # Missing sample fails closed without inventing config.
            missing = Path(tmp) / "missing.ini"
            config3 = Path(tmp) / "var3" / "config.ini"
            script3 = (
                'msg_info() { :; }; msg_ok() { :; }; msg_error() { echo "ERR:$*" >&2; }\n'
                + fn
                + f'\nSOULARR_CONFIG_FILE="{config3}"\n'
                + f'SOULARR_SAMPLE_CONFIG="{missing}"\n'
                + "if soularr_seed_config; then echo UNEXPECTED; else echo FAILED; fi\n"
            )
            result3 = self.run_bash(script3)
            self.assertEqual(result3.returncode, 0, result3.stderr)
            self.assertIn("FAILED", result3.stdout)
            self.assertFalse(config3.exists())

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('NSAPP="soularr"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_soularr_host=", self.ct)
        self.assertIn("export var_soularr_port=", self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_exact_pin_and_release_base(self) -> None:
        self.assertIn('SOULARR_VERSION="${SOULARR_VERSION:-1.2.3}"', self.installer)
        self.assertIn(
            'tap_pkg_install soularr "$SOULARR_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("soularr-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=soularr", self.installer)
        self.assertIn("if ! tap_pkg_install soularr", self.installer)
        self.assertIn("Python runtime relocation", self.installer)

    def test_ct_update_uses_per_package_latest_base_and_pin(self) -> None:
        self.assertIn("soularr-latest", self.ct)
        self.assertIn('local version="1.2.3"', self.ct)
        self.assertIn('tap_pkg_update soularr "$version"', self.ct)

    def test_python312_provisioned_via_uv_and_on_path(self) -> None:
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("uv python find 3.12", self.installer)
        self.assertIn(
            'ln -sf "$soularr_python_bin" /usr/local/bin/python3.12', self.installer
        )
        self.assertIn("python3.12 -c", self.installer)
        self.assertIn("python3.12 -c", self.ct)

    def test_env_and_config_paths_stable_outside_keg(self) -> None:
        self.assertIn('SOULARR_ENV_FILE="/opt/soularr/soularr.env"', self.installer)
        self.assertIn('SOULARR_ENV_FILE="/opt/soularr/soularr.env"', self.ct)
        self.assertIn('SOULARR_VAR_DIR="/opt/soularr/var/soularr"', self.installer)
        self.assertIn(
            'SOULARR_CONFIG_FILE="${SOULARR_VAR_DIR}/config.ini"', self.installer
        )
        self.assertIn(
            'SOULARR_SAMPLE_CONFIG="/opt/soularr/current/share/soularr/config.ini.sample"',
            self.installer,
        )

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${SOULARR_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/soularr", self.installer)
        self.assertIn("WorkingDirectory=${SOULARR_VAR_DIR}", self.installer)
        self.assertIn(
            "ln -sf /opt/soularr/current/bin/soularr /usr/local/bin/soularr",
            self.installer,
        )
        self.assertIn("systemctl enable -q soularr", self.installer)
        self.assertIn("UMask=0077", self.installer)

    def test_api_keys_never_written_to_service_env(self) -> None:
        seed_env = _extract_function(self.installer, "soularr_seed_env")
        self.assertNotIn("API_KEY", seed_env)
        self.assertNotIn("api_key", seed_env.lower())
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("api_key", line.lower(), line)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_webui_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("soularr_wait_for_health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--proto '=http'", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback soularr", self.ct)
        self.assertIn("soularr_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("soularr_wait_for_health"), 3)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "soularr")
        self.assertEqual(self.meta["name"], "Soularr")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18047)
        self.assertEqual(
            self.meta["config_path"], "/opt/soularr/var/soularr/config.ini"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/soularr.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 1)
        self.assertEqual(resources["ram"], 1024)
        self.assertEqual(resources["hdd"], 8)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("Lidarr", notes)
        self.assertIn("Slskd", notes)
        self.assertIn("no authentication", notes.lower())
        self.assertIn("loopback", notes.lower())
        self.assertIn("no standalone .tar.zst package is published", notes.lower())
        self.assertIn("1.2.3", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("API keys", notes)
        self.assertIn("18047", notes)


if __name__ == "__main__":
    unittest.main()

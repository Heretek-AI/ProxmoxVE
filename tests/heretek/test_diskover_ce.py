#!/usr/bin/env python3
"""Regression tests for the native Diskover CE LXC migration."""

from __future__ import annotations

import json
import re
import shlex
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

ROOT = Path(__file__).resolve().parents[2]
CT = ROOT / "ct" / "diskover-ce.sh"
INSTALLER = ROOT / "install" / "diskover-ce-install.sh"
META = ROOT / "frontend" / "public" / "json" / "diskover-ce.json"


def _extract_function(source: str, name: str) -> str:
    match = re.search(rf"^{re.escape(name)}\(\) \{{\n.*?^\}}\n", source, re.M | re.S)
    if not match:
        raise AssertionError(f"function {name}() not found")
    return match.group(0)


class DiskoverCeInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text(encoding="utf-8")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_host_port_and_version_validation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "diskover_host_valid",
                "diskover_port_normalize",
                "diskover_version_valid",
            )
        )
        script = (
            helpers
            + '\nfor value in "$@"; do\n'
            + '  if diskover_host_valid "$value"; then echo "HOST_OK $value"; '
            + 'else echo "HOST_BAD $value"; fi\n'
            + '  if diskover_port_normalize "$value" >/dev/null; then '
            + 'echo "PORT_OK $value"; else echo "PORT_BAD $value"; fi\n'
            + '  if diskover_version_valid "$value"; then echo "VER_OK $value"; '
            + 'else echo "VER_BAD $value"; fi\n'
            + "done\n"
        )
        valid_hosts = ["127.0.0.1", "0.0.0.0", "192.168.31.10", "localhost", "diskover.lan"]
        invalid_hosts = ["", "bad host", "127.0.0.256", "999.0.0.1", "host/path"]
        valid_ports = ["18140", "1", "65535", "08080"]
        invalid_ports = ["0", "65536", "0100000", "00000", "abc", "18a", "-1", ""]
        valid_versions = ["2.3.5", "2.3.4", "v2.0.0", "1.0"]
        invalid_versions = ["latest", "", "2.3.5/..", "a b", "../x"]

        proc = subprocess.run(
            ["bash", "-c", script, "bash"]
            + valid_hosts
            + invalid_hosts
            + valid_ports
            + invalid_ports
            + valid_versions
            + invalid_versions,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid_hosts:
            self.assertIn(f"HOST_OK {host}", lines)
        for host in invalid_hosts:
            self.assertIn(f"HOST_BAD {host}", lines)
        for port in valid_ports:
            self.assertIn(f"PORT_OK {port}", lines)
        for port in invalid_ports:
            self.assertIn(f"PORT_BAD {port}", lines)
        for version in valid_versions:
            self.assertIn(f"VER_OK {version}", lines)
        for version in invalid_versions:
            self.assertIn(f"VER_BAD {version}", lines)

    def test_port_normalization_uses_bounded_decimal(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helper = _extract_function(source, "diskover_port_normalize")
                script = (
                    helper
                    + '\nfor value in "$@"; do\n'
                    + '  if out="$(diskover_port_normalize "$value")"; then\n'
                    + '    printf "OK %s %s\\n" "$value" "$out"\n'
                    + "  else\n"
                    + '    printf "BAD %s\\n" "$value"\n'
                    + "  fi\n"
                    + "done\n"
                )
                proc = subprocess.run(
                    ["bash", "-c", script, "bash", "0100000", "080", "08", "1", "65535", "00000", "65536"],
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                lines = proc.stdout.splitlines()
                self.assertIn("BAD 0100000", lines)
                self.assertIn("OK 080 80", lines)
                self.assertIn("OK 08 8", lines)
                self.assertIn("OK 1 1", lines)
                self.assertIn("OK 65535 65535", lines)
                self.assertIn("BAD 00000", lines)
                self.assertIn("BAD 65536", lines)
        self.assertIn(
            'DISKOVER_PORT="$(diskover_port_normalize "$DISKOVER_PORT")"',
            self.installer,
        )

    def _run_config_helpers(self, source: str, env_content: str) -> dict[str, str]:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "diskover_host_valid",
                "diskover_ce_env_value",
                "diskover_port_normalize",
                "diskover_ce_config_host",
                "diskover_ce_config_port",
                "diskover_ce_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "diskover-ce.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nDISKOVER_CE_ENV_FILE="{env_file}"\n'
                + 'DISKOVER_CE_DEFAULT_HOST="127.0.0.1"\n'
                + 'DISKOVER_CE_DEFAULT_PORT="18140"\n'
                + 'printf "host=%s\\n" "$(diskover_ce_config_host)"\n'
                + 'printf "port=%s\\n" "$(diskover_ce_config_port)"\n'
                + 'printf "probe=%s\\n" "$(diskover_ce_probe_host "$(diskover_ce_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_variants_and_injection_safety(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "DISKOVER_CE_HOST=127.0.0.1\nDISKOVER_CE_PORT=18140\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18140", "probe": "127.0.0.1"}
                )
                out = self._run_config_helpers(
                    source, "DISKOVER_CE_HOST=0.0.0.0\nDISKOVER_CE_PORT=8000\n"
                )
                self.assertEqual(out, {"host": "0.0.0.0", "port": "8000", "probe": "127.0.0.1"})
                out = self._run_config_helpers(
                    source, '  DISKOVER_CE_HOST = "192.168.31.10" \nDISKOVER_CE_PORT=08080\n'
                )
                self.assertEqual(
                    out, {"host": "192.168.31.10", "port": "8080", "probe": "192.168.31.10"}
                )
                with tempfile.TemporaryDirectory() as tmp:
                    marker = Path(tmp) / "executed"
                    quoted = shlex.quote(str(marker))
                    out = self._run_config_helpers(
                        source,
                        f'DISKOVER_CE_HOST="$(touch {quoted})"\n'
                        f"DISKOVER_CE_PORT=`touch {quoted}`\n",
                    )
                    self.assertFalse(marker.exists())
                    self.assertEqual(
                        out, {"host": "127.0.0.1", "port": "18140", "probe": "127.0.0.1"}
                    )

    def test_probe_uses_bounded_curl_and_expected_url(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18140/login.php"),
            ("0.0.0.0", "http://127.0.0.1:18140/login.php"),
            ("localhost", "http://127.0.0.1:18140/login.php"),
            ("192.168.31.10", "192.168.31.10:18140/login.php"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "diskover_host_valid",
                    "diskover_ce_env_value",
                    "diskover_port_normalize",
                    "diskover_ce_config_host",
                    "diskover_ce_config_port",
                    "diskover_ce_probe_host",
                    "diskover_ce_health_once",
                    "diskover_ce_wait_for_site",
                )
            )
            for host, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "diskover-ce.env"
                        env_file.write_text(
                            f"DISKOVER_CE_HOST={host}\nDISKOVER_CE_PORT=18140\n",
                            encoding="utf-8",
                        )
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nDISKOVER_CE_ENV_FILE="{env_file}"\n'
                            + 'DISKOVER_CE_DEFAULT_HOST="127.0.0.1"\n'
                            + 'DISKOVER_CE_DEFAULT_PORT="18140"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf "%s\\n" "$@" >> "$curl_args_file";'
                            + " printf '<title>diskover ce</title>\\n200'; }\n"
                            + "diskover_ce_wait_for_site\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text(encoding="utf-8").splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertEqual(args[args.index("--max-time") + 1], "5")

    def test_seed_env_creates_mode600_and_preserves_existing(self) -> None:
        helper = _extract_function(self.installer, "diskover_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "opt" / "diskover-ce" / "diskover-ce.env"
            var_dir = Path(tmp) / "opt" / "diskover-ce" / "var" / "diskover-ce"
            result = self.run_bash(
                helper + f'\ndiskover_seed_env "{env_file}" "127.0.0.1" "18140" "{var_dir}"\n'
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(var_dir.stat().st_mode & 0o777, 0o700)
            content = env_file.read_text(encoding="utf-8")
            self.assertIn("DISKOVER_CE_HOST=127.0.0.1", content)
            self.assertIn("DISKOVER_CE_PORT=18140", content)
            self.assertIn("ES_HOST=127.0.0.1", content)

            existing = "DISKOVER_CE_HOST=192.168.1.5\nDISKOVER_CE_PORT=19999\n"
            env_file.write_text(existing, encoding="utf-8")
            env_file.chmod(0o644)
            result2 = self.run_bash(
                helper + f'\ndiskover_seed_env "{env_file}" "0.0.0.0" "8000" "{var_dir}"\n'
            )
            self.assertEqual(result2.returncode, 0, result2.stderr)
            self.assertEqual(env_file.read_text(encoding="utf-8"), existing)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)

    def test_no_homebrew_tap_or_tap_pkg_references(self) -> None:
        meta_raw = META.read_text(encoding="utf-8")
        for name, text in (("ct", self.ct), ("install", self.installer), ("meta", meta_raw)):
            self.assertNotIn("tap-pkg.func", text, name)
            self.assertNotIn("tap_pkg_install", text, name)
            self.assertNotIn("tap_pkg_update", text, name)
            self.assertNotIn("tap_pkg_rollback", text, name)
            self.assertNotIn("homebrew-tap", text, name)
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)

    def test_ct_contract_and_native_uv_installer(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('NSAPP="diskover-ce"', self.ct)
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("uv venv --python 3.12", self.installer)
        self.assertIn("uv pip install", self.installer)
        self.assertIn("diskoverdata/diskover-community", self.installer)
        self.assertIn("https://artifacts.elastic.co/packages/8.x/apt", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/diskover-ce serve", self.installer)

    def test_updater_happy_path_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("diskover-ce", app_display="Diskover CE") as sb:
            root = sb.rootfs_path("opt/diskover-ce")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("2.3.4\n", encoding="utf-8")
            (root / "diskover-ce.env").write_text(
                "DISKOVER_CE_HOST=127.0.0.1\nDISKOVER_CE_PORT=18140\n",
                encoding="utf-8",
            )
            launcher = sb.bin_dir / "diskover-ce"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/diskover-ce": str(root),
                    "/usr/local/bin/diskover-ce": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'DISKOVER_CE_ROOT="{root}"',
                    f'DISKOVER_CE_ENV_FILE="{root / "diskover-ce.env"}"',
                    'DISKOVER_CE_DEFAULT_HOST="127.0.0.1"',
                    'DISKOVER_CE_DEFAULT_PORT="18140"',
                    'DISKOVER_CE_DEFAULT_VERSION="2.3.5"',
                    'diskover_ce_resolve_version() { echo "${MOCK_NEXT_VER:-2.3.5}"; }',
                    "diskover_ce_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${DISKOVER_CE_ROOT}/app.next" "${DISKOVER_CE_ROOT}/.venv.next/bin"',
                    '  touch "${DISKOVER_CE_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'diskover_ce_wait_for_site() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "diskover_ce_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(extra=helpers))

            res = sb.run(driver, env_extra={"MOCK_NEXT_VER": "2.3.5"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "2.3.5")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("2.3.4\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_NEXT_VER": "2.3.5"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_NEXT_VER": "2.3.5"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "2.3.4")
            self.assertTrue((root / "app" / "orig").exists())

    def test_update_rejects_legacy_tap_layout(self) -> None:
        self.assertIn('readlink -f /usr/local/bin/diskover-ce', self.ct)
        self.assertIn('*"/current/"*', self.ct)
        self.assertIn("legacy tap layout that cannot be migrated in place", self.ct)
        guard = self.ct.index('readlink -f /usr/local/bin/diskover-ce')
        staging = self.ct.index("Staging ${APP} ${version} before stopping service")
        self.assertLess(guard, staging)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "diskover-ce")
        self.assertEqual(self.meta["interface_port"], 18140)
        self.assertEqual(self.meta["config_path"], "/opt/diskover-ce/diskover-ce.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/diskover-ce.sh")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("diskover", notes)
        self.assertIn("darkdata", notes)
        self.assertNotIn("tap-pkg", notes)
        self.assertNotIn("Homebrew", notes)


if __name__ == "__main__":
    unittest.main()

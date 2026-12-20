#!/usr/bin/env python3
"""Regression tests for the native InvokeAI LXC migration."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

ROOT = Path(__file__).resolve().parents[2]
CT = ROOT / "ct" / "invokeai.sh"
INSTALLER = ROOT / "install" / "invokeai-install.sh"
META = ROOT / "frontend" / "public" / "json" / "invokeai.json"


def _extract_function(source: str, name: str) -> str:
    match = re.search(rf"^{re.escape(name)}\(\) \{{\n.*?^\}}\n", source, re.M | re.S)
    if not match:
        raise AssertionError(f"function {name}() not found")
    return match.group(0)


class InvokeAiInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text(encoding="utf-8")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_host_port_and_backend_validation(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("invokeai_host_valid", "invokeai_port_valid", "invokeai_backend_valid")
        )
        script = (
            helpers
            + '\nmsg_error() { echo "ERR: $*" >&2; }\n'
            + 'for h in 127.0.0.1 0.0.0.0 192.168.31.10 ::1 localhost; do invokeai_host_valid "$h" || exit 1; done\n'
            + 'for h in "" "bad host" "host/path"; do if invokeai_host_valid "$h"; then exit 1; fi; done\n'
            + 'for p in 18022 1 65535 18122; do invokeai_port_valid TEST "$p" || exit 1; done\n'
            + 'for p in "" abc 0 65536 -1 "18122 "; do if invokeai_port_valid TEST "$p" 2>/dev/null; then exit 1; fi; done\n'
            + 'for b in cpu cu130 xpu rocm7.2; do invokeai_backend_valid "$b" || exit 1; done\n'
            + 'for b in cuda metal auto ""; do if invokeai_backend_valid "$b"; then exit 1; fi; done\n'
            + "echo DONE\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("DONE", proc.stdout)

    def _run_config_helpers(self, source: str, env_content: str) -> dict[str, str]:
        if source == self.ct:
            names = ("invokeai_host_valid", "invokeai_env_value", "invokeai_config_host", "invokeai_config_port", "invokeai_probe_host")
            fallback = 'INVOKEAI_DEFAULT_HOST="127.0.0.1"\nINVOKEAI_DEFAULT_PORT="18122"\n'
            host_expr, port_expr = "$(invokeai_config_host)", "$(invokeai_config_port)"
        else:
            names = ("invokeai_host_valid", "invokeai_env_value", "invokeai_env_host", "invokeai_env_port", "invokeai_probe_host")
            fallback = 'INVOKEAI_HOST="127.0.0.1"\nINVOKEAI_PORT="18122"\n'
            host_expr, port_expr = "$(invokeai_env_host)", "$(invokeai_env_port)"
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "invokeai.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nINVOKEAI_ENV_FILE="{env_file}"\n'
                + fallback
                + f'printf "host=%s\\n" "{host_expr}"\n'
                + f'printf "port=%s\\n" "{port_expr}"\n'
                + f'printf "probe=%s\\n" "$(invokeai_probe_host {host_expr})"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)

    def test_env_config_parse_and_fallback(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                self.assertEqual(
                    self._run_config_helpers(source, "INVOKEAI_HOST=127.0.0.1\nINVOKEAI_PORT=18122\n"),
                    {"host": "127.0.0.1", "port": "18122", "probe": "127.0.0.1"},
                )
                self.assertEqual(
                    self._run_config_helpers(source, "INVOKEAI_HOST=0.0.0.0\nINVOKEAI_PORT=9090\n"),
                    {"host": "0.0.0.0", "port": "9090", "probe": "127.0.0.1"},
                )
                self.assertEqual(
                    self._run_config_helpers(source, "INVOKEAI_HOST=::1\nINVOKEAI_PORT=abc\n"),
                    {"host": "::1", "port": "18122", "probe": "::1"},
                )

    def test_health_probe_urls_and_bounds(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18122/api/v1/app/version"),
            ("0.0.0.0", "http://127.0.0.1:18122/api/v1/app/version"),
            ("localhost", "http://127.0.0.1:18122/api/v1/app/version"),
            ("192.168.31.10", "192.168.31.10:18122/api/v1/app/version"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            if name == "ct":
                names = ("invokeai_host_valid", "invokeai_env_value", "invokeai_config_host", "invokeai_config_port", "invokeai_probe_host", "invokeai_health_once", "invokeai_wait_for_health")
                fallback = 'INVOKEAI_DEFAULT_HOST="127.0.0.1"\nINVOKEAI_DEFAULT_PORT="18122"\n'
            else:
                names = ("invokeai_host_valid", "invokeai_env_value", "invokeai_env_host", "invokeai_env_port", "invokeai_probe_host", "invokeai_health_once", "invokeai_wait_for_health")
                fallback = 'INVOKEAI_HOST="127.0.0.1"\nINVOKEAI_PORT="18122"\n'
            helpers = "\n".join(_extract_function(source, fn) for fn in names)
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "invokeai.env"
                        env_file.write_text(f"INVOKEAI_HOST={bind}\nINVOKEAI_PORT=18122\n", encoding="utf-8")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nINVOKEAI_ENV_FILE="{env_file}"\n'
                            + fallback
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf "%s\\n" "$@" >> "$curl_args_file"; printf \'{"version":"7.0.0"}\\n200\'; }\n'
                            + "invokeai_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text(encoding="utf-8").splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("5", args)
                    self.assertIn("--connect-timeout", args)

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

    def test_ct_and_native_uv_installer_contracts(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('NSAPP="invokeai"', self.ct)
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("uv venv --python 3.12", self.installer)
        self.assertIn('--torch-backend="$INVOKEAI_TORCH_BACKEND"', self.installer)
        self.assertIn("ExecStart=/usr/local/bin/invokeai-web", self.installer)
        self.assertIn("invokeai-setup --quiet", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("invokeai", app_display="InvokeAI") as sb:
            root = sb.rootfs_path("opt/invokeai")
            venv = root / "var" / "invokeai" / "cpu" / "venv"
            (venv / "bin").mkdir(parents=True, exist_ok=True)
            (venv / "orig").touch()
            (root / "version.txt").write_text("6.9.0\n", encoding="utf-8")
            (root / "invokeai.env").write_text(
                f"INVOKEAI_HOST=127.0.0.1\nINVOKEAI_PORT=18122\nINVOKEAI_VAR={root / 'var' / 'invokeai'}\nINVOKEAI_TORCH_BACKEND=cpu\n",
                encoding="utf-8",
            )
            web_bin = sb.bin_dir / "invokeai-web"
            setup_bin = sb.bin_dir / "invokeai-setup"
            for b in (web_bin, setup_bin):
                b.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                b.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/invokeai": str(root),
                    "/usr/local/bin/invokeai-web": str(web_bin),
                    "/usr/local/bin/invokeai-setup": str(setup_bin),
                },
            )
            helpers = "\n".join(
                [
                    f'INVOKEAI_ROOT_DIR="{root}"',
                    f'INVOKEAI_ENV_FILE="{root / "invokeai.env"}"',
                    f'INVOKEAI_VAR_DIR="{root / "var" / "invokeai"}"',
                    'INVOKEAI_DEFAULT_HOST="127.0.0.1"',
                    'INVOKEAI_DEFAULT_PORT="18122"',
                    'INVOKEAI_DEFAULT_BACKEND="cpu"',
                    'INVOKEAI_DEFAULT_VERSION="7.0.0"',
                    _extract_function(self.ct, "invokeai_env_value"),
                    _extract_function(self.ct, "invokeai_backend_valid"),
                    _extract_function(self.ct, "invokeai_config_backend"),
                    'invokeai_resolve_version() { echo "${MOCK_VER:-7.0.0}"; }',
                    "invokeai_stage_venv() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  local vnext="${INVOKEAI_VAR_DIR}/${2}/venv.next"',
                    '  mkdir -p "${vnext}/bin"; touch "${vnext}/staged"',
                    "  return 0",
                    "}",
                    'invokeai_run_setup() { [[ "${SETUP_FAIL:-0}" != "1" ]]; }',
                    'invokeai_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "invokeai_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "7.0.0"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "7.0.0")
            self.assertTrue((venv / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("6.9.0\n", encoding="utf-8")
            (venv / "staged").unlink()
            (venv / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "7.0.0"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((venv / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "7.0.0"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "6.9.0")
            self.assertTrue((venv / "orig").exists())

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "invokeai")
        self.assertEqual(self.meta["interface_port"], 18122)
        self.assertEqual(self.meta["config_path"], "/opt/invokeai/invokeai.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/invokeai.sh")


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the native 13 Foot Ladder (13ft) LXC migration."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "13-footladder-install.sh"
CT = REPO_ROOT / "ct" / "13-footladder.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "13-footladder.json"


def _extract_function(text: str, name: str) -> str:
    match = re.search(rf"^{re.escape(name)}\(\) \{{\n.*?^\}}\n", text, re.M | re.S)
    if not match:
        raise AssertionError(f"function {name}() not found")
    return match.group(0)


class ThirteenFootladderInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_validators_and_probe(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, fn)
            for fn in (
                "thirteen_footladder_host_valid",
                "thirteen_footladder_port_valid",
                "thirteen_footladder_version_valid",
                "thirteen_footladder_env_value",
                "thirteen_footladder_config_host",
                "thirteen_footladder_config_port",
                "thirteen_footladder_probe_host",
                "thirteen_footladder_health_once",
                "thirteen_footladder_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "13ft.env"
            env_file.write_text("THIRTEEN_FOOTLADDER_HOST=0.0.0.0\nTHIRTEEN_FOOTLADDER_PORT=18156\n", encoding="utf-8")
            args_file = Path(td) / "curl_args"
            script = (
                'msg_error() { :; }\n'
                + helpers
                + f'\nTHIRTEEN_FOOTLADDER_ENV_FILE="{env_file}"\n'
                + 'THIRTEEN_FOOTLADDER_DEFAULT_HOST="127.0.0.1"\nTHIRTEEN_FOOTLADDER_DEFAULT_PORT="18156"\n'
                + 'thirteen_footladder_host_valid "127.0.0.1" || exit 1\n'
                + 'if thirteen_footladder_host_valid "bad host"; then exit 1; fi\n'
                + 'thirteen_footladder_port_valid P 18156 || exit 1\n'
                + 'if thirteen_footladder_port_valid P 70000; then exit 1; fi\n'
                + 'thirteen_footladder_version_valid 0.5.0 || exit 1\n'
                + 'if thirteen_footladder_version_valid latest; then exit 1; fi\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "<html>13ft Ladder</html>\\n200"; }}\n'
                + "thirteen_footladder_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("http://127.0.0.1:18156/", args)
            self.assertIn("--max-time", args)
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

    def test_native_uv_installer_contracts(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertTrue(lines[1].startswith('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'))
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('NSAPP="13-footladder"', self.ct)
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.installer)
        self.assertIn("wasi-master/13ft", self.installer)
        self.assertIn("gunicorn", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/thirteen-footladder", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("13-footladder", app_display="13 Foot Ladder") as sb:
            root = sb.rootfs_path("opt/thirteen-footladder")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("0.4.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "thirteen-footladder"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/thirteen-footladder": str(root),
                    "/usr/local/bin/thirteen-footladder": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'THIRTEEN_FOOTLADDER_ROOT="{root}"',
                    'THIRTEEN_FOOTLADDER_DEFAULT_VERSION="0.5.0"',
                    'thirteen_footladder_resolve_version() { echo "${MOCK_VER:-0.5.0}"; }',
                    "thirteen_footladder_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${THIRTEEN_FOOTLADDER_ROOT}/app.next" "${THIRTEEN_FOOTLADDER_ROOT}/.venv.next/bin"',
                    '  touch "${THIRTEEN_FOOTLADDER_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'thirteen_footladder_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "thirteen_footladder_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "0.5.0"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "0.5.0")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("0.4.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "0.5.0"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "0.5.0"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "0.4.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "13-footladder")
        self.assertEqual(self.meta["interface_port"], 18156)
        self.assertEqual(self.meta["config_path"], "/opt/thirteen-footladder/thirteen-footladder.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/13-footladder.sh")


if __name__ == "__main__":
    unittest.main()

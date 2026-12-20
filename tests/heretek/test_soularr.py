#!/usr/bin/env python3
"""Regression tests for the native Soularr LXC migration."""

from __future__ import annotations

import json
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "soularr-install.sh"
CT = REPO_ROOT / "ct" / "soularr.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "soularr.json"


def _extract_function(text: str, name: str) -> str:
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


class SoularrInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_loopback_host_port_and_version_validation(self) -> None:
        fns = "\n".join(
            _extract_function(self.installer, fn)
            for fn in ("soularr_host_valid", "soularr_port_valid", "soularr_version_valid")
        )
        script = (
            fns
            + '\nfor h in 127.0.0.1 127.0.0.2 localhost ::1 "[::1]"; do soularr_host_valid "$h" || exit 1; done\n'
            + 'for h in 0.0.0.0 192.168.31.10 example.com 127.0.0.256 ""; do if soularr_host_valid "$h"; then exit 1; fi; done\n'
            + 'for p in 1 18047 65535; do soularr_port_valid "$p" || exit 1; done\n'
            + 'for p in 0 65536 abc 00080 ""; do if soularr_port_valid "$p"; then exit 1; fi; done\n'
            + 'for v in 1.2.3 v1.2.3 1.2.3-rc1; do soularr_version_valid "$v" || exit 1; done\n'
            + 'for v in latest 1..2 ../1.2.3 ""; do if soularr_version_valid "$v"; then exit 1; fi; done\n'
            + "echo OK\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("OK", proc.stdout)

    def test_seed_env_and_config_preserve_existing_and_set_mode600(self) -> None:
        fns = "\n".join(
            _extract_function(self.installer, fn)
            for fn in ("soularr_seed_env", "soularr_seed_config")
        )
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sample = tmp / "sample.ini"
            sample.write_text("[Lidarr]\napi_key = X\n", encoding="utf-8")
            var_dir = tmp / "var"
            env_file = tmp / "soularr.env"
            cfg_file = var_dir / "config.ini"
            script = (
                "msg_info() { :; }\nmsg_ok() { :; }\nmsg_error() { echo \"$*\" >&2; }\n"
                + fns
                + f'\nSOULARR_ENV_FILE="{env_file}"\n'
                + f'SOULARR_VAR_DIR="{var_dir}"\n'
                + f'SOULARR_CONFIG_FILE="{cfg_file}"\n'
                + f'SOULARR_SAMPLE_CONFIG="{sample}"\n'
                + 'SOULARR_HOST="127.0.0.1"\nSOULARR_PORT="18047"\n'
                + "soularr_seed_env\nsoularr_seed_config\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(cfg_file.stat().st_mode), 0o600)
            self.assertNotIn("api_key", env_file.read_text(encoding="utf-8").lower())

            cfg_file.write_text("[Lidarr]\napi_key = SECRET\n", encoding="utf-8")
            cfg_file.chmod(0o644)
            proc2 = self.run_bash(script)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(stat.S_IMODE(cfg_file.stat().st_mode), 0o600)
            self.assertIn("SECRET", cfg_file.read_text(encoding="utf-8"))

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
        self.assertIn('NSAPP="soularr"', self.ct)
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("mrusse/soularr", self.installer)
        self.assertIn("flask waitress", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/soularr", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("soularr", app_display="Soularr") as sb:
            root = sb.rootfs_path("opt/soularr")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("1.2.2\n", encoding="utf-8")
            launcher = sb.bin_dir / "soularr"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/soularr": str(root),
                    "/usr/local/bin/soularr": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'SOULARR_ROOT="{root}"',
                    'SOULARR_DEFAULT_VERSION="1.2.3"',
                    'soularr_resolve_version() { echo "${MOCK_VER:-1.2.3}"; }',
                    "soularr_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${SOULARR_ROOT}/app.next" "${SOULARR_ROOT}/.venv.next/bin"',
                    '  touch "${SOULARR_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'soularr_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "soularr_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "1.2.3"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "1.2.3")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("1.2.2\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "1.2.3"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "1.2.3"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "1.2.2")
            self.assertTrue((root / "app" / "orig").exists())

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "soularr")
        self.assertIsNone(self.meta["interface_port"])
        self.assertEqual(self.meta["config_path"], "/opt/soularr/var/soularr/config.ini")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/soularr.sh")


if __name__ == "__main__":
    unittest.main()

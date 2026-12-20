#!/usr/bin/env python3
"""Regression tests for the native TimeTracker LXC migration."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "timetracker-install.sh"
CT = REPO_ROOT / "ct" / "timetracker.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "timetracker.json"


def _extract_function(text: str, name: str) -> str:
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


class TimeTrackerInstallerTests(unittest.TestCase):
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
                "timetracker_host_valid",
                "timetracker_port_valid",
                "timetracker_version_valid",
                "timetracker_env_value",
                "timetracker_config_port",
                "timetracker_health_once",
                "timetracker_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "timetracker.env"
            env_file.write_text("PORT=18060\n", encoding="utf-8")
            args_file = Path(td) / "curl_args"
            script = (
                'msg_error() { :; }\n'
                + helpers
                + f'\nTIMETRACKER_ENV_FILE="{env_file}"\n'
                + 'TIMETRACKER_DEFAULT_PORT="18060"\n'
                + 'for h in 127.0.0.1 localhost; do timetracker_host_valid "$h" || exit 1; done\n'
                + 'for h in 0.0.0.0 192.168.1.5 ""; do if timetracker_host_valid "$h"; then exit 1; fi; done\n'
                + 'timetracker_port_valid P 18060 || exit 1\n'
                + 'if timetracker_port_valid P 99999; then exit 1; fi\n'
                + 'timetracker_version_valid 5.24.0 || exit 1\n'
                + 'if timetracker_version_valid latest; then exit 1; fi\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "200"; }}\n'
                + "timetracker_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("http://127.0.0.1:18060/_ready", args)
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

    def test_native_installer_contracts(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertTrue(lines[1].startswith('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'))
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('NSAPP="timetracker"', self.ct)
        self.assertIn('NODE_VERSION="22" setup_nodejs', self.installer)
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.installer)
        self.assertIn("DRYTRIX/TimeTracker", self.installer)
        self.assertIn("tesseract-ocr", self.installer)
        self.assertIn("SECRET_KEY", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/timetracker", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("timetracker", app_display="TimeTracker") as sb:
            root = sb.rootfs_path("opt/timetracker")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("5.23.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "timetracker"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/timetracker": str(root),
                    "/usr/local/bin/timetracker": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'TIMETRACKER_ROOT="{root}"',
                    'TIMETRACKER_DEFAULT_VERSION="5.24.0"',
                    'timetracker_resolve_version() { echo "${MOCK_VER:-5.24.0}"; }',
                    "timetracker_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${TIMETRACKER_ROOT}/app.next" "${TIMETRACKER_ROOT}/.venv.next/bin"',
                    '  touch "${TIMETRACKER_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'timetracker_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "timetracker_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "5.24.0"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "5.24.0")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("5.23.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "5.24.0"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "5.24.0"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "5.23.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_launcher_exports_app_pythonpath(self) -> None:
        marker = 'cat >>"${TIMETRACKER_ROOT}/bin/timetracker"'
        self.assertIn(marker, self.installer)
        launcher = self.installer[self.installer.index(marker):]
        export_line = (
            'export PYTHONPATH="${TIMETRACKER_ROOT}/app${PYTHONPATH:+:${PYTHONPATH}}"'
        )
        self.assertIn(export_line, launcher)
        self.assertLess(
            launcher.index(export_line),
            launcher.index('"${TIMETRACKER_ROOT}/app/docker/start-fixed.py"'),
        )

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "timetracker")
        self.assertEqual(self.meta["interface_port"], 18060)
        self.assertEqual(self.meta["config_path"], "/opt/timetracker/timetracker.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/timetracker.sh")


if __name__ == "__main__":
    unittest.main()

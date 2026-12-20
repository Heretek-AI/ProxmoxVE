#!/usr/bin/env python3
"""Regression tests for the native JellyPlex-Watched LXC migration."""

from __future__ import annotations

import json
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "jellyplex-watched-install.sh"
CT = REPO_ROOT / "ct" / "jellyplex-watched.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "jellyplex-watched.json"


def _extract_function(text: str, name: str) -> str:
    match = re.search(rf"^{re.escape(name)}\(\) \{{\n.*?^\}}\n", text, re.M | re.S)
    if not match:
        raise AssertionError(f"function {name}() not found")
    return match.group(0)


class JellyplexWatchedInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_ct_header_nsapp_and_resources(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('NSAPP="jellyplex-watched"', self.ct)
        self.assertIn('var_cpu="${var_cpu:-1}"', self.ct)
        self.assertIn('var_ram="${var_ram:-512}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)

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

    def test_seed_config_preserves_existing_and_sets_modes(self) -> None:
        fn = _extract_function(self.installer, "jellyplex_watched_seed_config")
        stub = '\nmsg_error() { printf \'ERR:%s\\n\' "$*" >&2; }\n'
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sample = tmp / "sample.yaml"
            sample.write_text("dryrun: true\nPLEX_TOKEN_HERE\n", encoding="utf-8")
            config_dir = tmp / "state" / "jellyplex-watched"
            config_file = config_dir / "config.yaml"

            proc = self.run_bash(
                fn + stub + f'jellyplex_watched_seed_config "{sample}" "{config_dir}" "{config_file}"'
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(config_file.read_text(encoding="utf-8"), "dryrun: true\nPLEX_TOKEN_HERE\n")
            self.assertEqual(stat.S_IMODE(config_file.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(config_dir.stat().st_mode), 0o700)

            operator_text = "dryrun: false\n# operator edited\n"
            config_file.write_text(operator_text, encoding="utf-8")
            config_file.chmod(0o644)
            proc2 = self.run_bash(
                fn + stub + f'jellyplex_watched_seed_config "{sample}" "{config_dir}" "{config_file}"'
            )
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(config_file.read_text(encoding="utf-8"), operator_text)
            self.assertEqual(stat.S_IMODE(config_file.stat().st_mode), 0o600)

    def test_seed_config_missing_sample_fails_closed(self) -> None:
        fn = _extract_function(self.installer, "jellyplex_watched_seed_config")
        stub = '\nmsg_error() { printf \'ERR:%s\\n\' "$*" >&2; }\n'
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            proc = self.run_bash(
                fn
                + stub
                + f'jellyplex_watched_seed_config "{tmp / "missing.yaml"}" "{tmp / "state"}" "{tmp / "state" / "config.yaml"}"'
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("Sample config not found", proc.stderr)

    def test_process_probe_accepts_stable_service_pid(self) -> None:
        fn = _extract_function(self.installer, "jellyplex_watched_wait_for_running")
        with tempfile.TemporaryDirectory() as td:
            config = Path(td) / "config.yaml"
            config.write_text("dryrun: true\n", encoding="utf-8")
            script = (
                fn
                + '\nmsg_error() { printf \'ERR:%s\\n\' "$*" >&2; }\n'
                + "sleep() { :; }\n"
                + "journalctl() { return 1; }\n"
                + "systemctl() {\n"
                + '  case "$1" in\n'
                + "  is-active) return 0 ;;\n"
                + '  show) printf \'%s\\n\' "$FAKE_PID" ;;\n'
                + "  *) return 1 ;;\n"
                + "  esac\n"
                + "}\n"
                + "bash -c 'exec -a \"/opt/jellyplex-watched/app/app/main.py\" sleep 30' &\n"
                + "fake_pid=$!\n"
                + "export FAKE_PID=$fake_pid\n"
                + f'JELLYPLEX_WATCHED_CONFIG_FILE="{config}"\n'
                + "if jellyplex_watched_wait_for_running; then rc=0; else rc=1; fi\n"
                + 'kill "$fake_pid" 2>/dev/null || true\n'
                + 'wait "$fake_pid" 2>/dev/null || true\n'
                + 'exit "$rc"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_native_uv_installer_and_service(self) -> None:
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.installer)
        self.assertIn("luigi311/JellyPlex-Watched", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/jellyplex-watched", self.installer)
        self.assertIn("Environment=YAML_FILE=${JELLYPLEX_WATCHED_CONFIG_FILE}", self.installer)
        self.assertIn("UMask=0077", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("jellyplex-watched", app_display="JellyPlex-Watched") as sb:
            root = sb.rootfs_path("opt/jellyplex-watched")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("9.0.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "jellyplex-watched"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/jellyplex-watched": str(root),
                    "/usr/local/bin/jellyplex-watched": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'JELLYPLEX_WATCHED_ROOT="{root}"',
                    'JELLYPLEX_WATCHED_DEFAULT_VERSION="9.1.0"',
                    'jellyplex_watched_resolve_version() { echo "${MOCK_VER:-9.1.0}"; }',
                    "jellyplex_watched_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${JELLYPLEX_WATCHED_ROOT}/app.next" "${JELLYPLEX_WATCHED_ROOT}/.venv.next/bin"',
                    '  touch "${JELLYPLEX_WATCHED_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'jellyplex_watched_wait_for_running() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "jellyplex_watched_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "9.1.0"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "9.1.0")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("9.0.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "9.1.0"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "9.1.0"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "9.0.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "jellyplex-watched")
        self.assertIsNone(self.meta["interface_port"])
        self.assertEqual(self.meta["config_path"], "/opt/jellyplex-watched/var/jellyplex-watched/config.yaml")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/jellyplex-watched.sh")


if __name__ == "__main__":
    unittest.main()

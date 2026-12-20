#!/usr/bin/env python3
"""Regression tests for the native Web OpenDroneMap (WebODM) LXC migration."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "web-opendronemap-install.sh"
CT = REPO_ROOT / "ct" / "web-opendronemap.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "web-opendronemap.json"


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


class WebOpenDroneMapInstallerTests(unittest.TestCase):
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
                "webodm_host_valid",
                "webodm_port_valid",
                "webodm_env_value",
                "webodm_config_host",
                "webodm_config_port",
                "webodm_probe_host",
                "webodm_health_once",
                "webodm_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "webodm.env"
            env_file.write_text("WEBODM_HOST=0.0.0.0\nWEBODM_PORT=18145\n", encoding="utf-8")
            args_file = Path(td) / "curl_args"
            script = (
                'msg_error() { :; }\n'
                + helpers
                + f'\nWEBODM_ENV_FILE="{env_file}"\n'
                + 'WEBODM_DEFAULT_HOST="127.0.0.1"\nWEBODM_DEFAULT_PORT="18145"\n'
                + 'for h in 127.0.0.1 0.0.0.0 localhost 192.168.1.5; do webodm_host_valid "$h" || exit 1; done\n'
                + 'for h in 10.0.0.256 "bad host" ""; do if webodm_host_valid "$h"; then exit 1; fi; done\n'
                + 'webodm_port_valid P 18145 || exit 1\n'
                + 'if webodm_port_valid P 99999; then exit 1; fi\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "302"; }}\n'
                + "webodm_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("http://127.0.0.1:18145/", args)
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
        self.assertIn('NSAPP="web-opendronemap"', self.ct)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('PYTHON_VERSION="3.14" setup_uv', self.installer)
        self.assertIn('PG_VERSION="18" setup_postgresql', self.installer)
        self.assertIn("WebODM/WebODM", self.installer)
        self.assertIn("gdal-bin", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/web-opendronemap start", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("web-opendronemap", app_display="Web OpenDroneMap") as sb:
            root = sb.rootfs_path("opt/web-opendronemap")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("4.1.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "web-opendronemap"
            launcher.write_text(
                '#!/usr/bin/env bash\n'
                'if [[ "$1" == "migrate" && "${MIGRATE_FAIL:-0}" == "1" ]]; then exit 1; fi\n'
                'exit 0\n',
                encoding="utf-8",
            )
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/web-opendronemap": str(root),
                    "/usr/local/bin/web-opendronemap": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'WEBODM_ROOT="{root}"',
                    'WEBODM_DEFAULT_VERSION="4.1.1"',
                    'webodm_resolve_version() { echo "${MOCK_VER:-4.1.1}"; }',
                    "webodm_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${WEBODM_ROOT}/app.next" "${WEBODM_ROOT}/.venv.next/bin"',
                    '  touch "${WEBODM_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'webodm_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "webodm_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "4.1.1"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "4.1.1")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("4.1.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "4.1.1"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "4.1.1"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "4.1.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "web-opendronemap")
        self.assertEqual(self.meta["interface_port"], 18145)
        self.assertEqual(self.meta["config_path"], "/opt/web-opendronemap/web-opendronemap.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/web-opendronemap.sh")


if __name__ == "__main__":
    unittest.main()

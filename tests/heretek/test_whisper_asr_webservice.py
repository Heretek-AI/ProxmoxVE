#!/usr/bin/env python3
"""Regression tests for the native Whisper ASR Webservice LXC migration."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "whisper-asr-webservice-install.sh"
CT = REPO_ROOT / "ct" / "whisper-asr-webservice.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "whisper-asr-webservice.json"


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


class WhisperAsrWebserviceInstallerTests(unittest.TestCase):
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
                "whisper_asr_host_valid",
                "whisper_asr_port_valid",
                "whisper_asr_env_value",
                "whisper_asr_config_host",
                "whisper_asr_config_port",
                "whisper_asr_probe_host",
                "whisper_asr_health_once",
                "whisper_asr_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "whisper.env"
            env_file.write_text("WHISPER_ASR_HOST=0.0.0.0\nWHISPER_ASR_PORT=18046\n", encoding="utf-8")
            args_file = Path(td) / "curl_args"
            script = (
                'msg_error() { :; }\n'
                + helpers
                + f'\nWHISPER_ASR_ENV_FILE="{env_file}"\n'
                + 'WHISPER_ASR_DEFAULT_HOST="127.0.0.1"\nWHISPER_ASR_DEFAULT_PORT="18046"\n'
                + 'for h in 127.0.0.1 0.0.0.0 localhost 192.168.1.5; do whisper_asr_host_valid "$h" || exit 1; done\n'
                + 'for h in 10.0.0.256 "bad host" ""; do if whisper_asr_host_valid "$h"; then exit 1; fi; done\n'
                + 'whisper_asr_port_valid P 18046 || exit 1\n'
                + 'if whisper_asr_port_valid P 99999; then exit 1; fi\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf \'{{"status":"ok"}}\\n200\'; }}\n'
                + "whisper_asr_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("http://127.0.0.1:18046/health", args)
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
        self.assertIn('NSAPP="whisper-asr-webservice"', self.ct)
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("ahmetoner/whisper-asr-webservice", self.installer)
        self.assertIn("uv sync --locked --no-build --no-default-groups --group cpu --python 3.12", self.installer)
        self.assertIn("uv sync --locked --no-build --no-default-groups --group cpu --python 3.12", self.ct)
        self.assertNotIn("--no-install-project", self.installer)
        self.assertNotIn("--no-install-project", self.ct)
        self.assertIn("ExecStart=/usr/local/bin/whisper-asr-webservice", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("whisper-asr-webservice", app_display="Whisper ASR Webservice") as sb:
            root = sb.rootfs_path("opt/whisper-asr-webservice")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("2.0.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "whisper-asr-webservice"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/whisper-asr-webservice": str(root),
                    "/usr/local/bin/whisper-asr-webservice": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'WHISPER_ASR_ROOT="{root}"',
                    'WHISPER_ASR_DEFAULT_VERSION="2.0.1"',
                    'whisper_asr_resolve_version() { echo "${MOCK_VER:-2.0.1}"; }',
                    "whisper_asr_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${WHISPER_ASR_ROOT}/app.next" "${WHISPER_ASR_ROOT}/.venv.next/bin"',
                    '  touch "${WHISPER_ASR_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'whisper_asr_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "whisper_asr_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "2.0.1"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "2.0.1")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("2.0.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "2.0.1"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "2.0.1"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "2.0.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "whisper-asr-webservice")
        self.assertEqual(self.meta["interface_port"], 18046)
        self.assertEqual(self.meta["config_path"], "/opt/whisper-asr-webservice/whisper-asr-webservice.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/whisper-asr-webservice.sh")


if __name__ == "__main__":
    unittest.main()

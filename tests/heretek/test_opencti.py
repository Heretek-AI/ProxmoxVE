#!/usr/bin/env python3
"""Regression tests for the native OpenCTI LXC migration."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "opencti-install.sh"
CT = REPO_ROOT / "ct" / "opencti.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "opencti.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    pattern = re.compile(rf"^(?:function\s+)?{re.escape(name)}\s*\(\)\s*\{{")
    start = next((i for i, line in enumerate(lines) if pattern.match(line)), None)
    if start is None:
        raise AssertionError(f"function {name} not found")
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class OpenCTIInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_port_base_url_and_version_validators(self) -> None:
        fns = "\n".join(
            _extract_function(self.installer, name)
            for name in ("opencti_port_valid", "opencti_base_url_valid", "opencti_version_valid")
        )
        script = (
            'msg_error() { :; }\n'
            + fns
            + '\nfor p in 1 80 18143 65535; do opencti_port_valid P "$p" || exit 1; done\n'
            + 'for p in 0 65536 abc -1 "" 18446744073709551617; do if opencti_port_valid P "$p"; then exit 1; fi; done\n'
            + 'for u in http://127.0.0.1:18143 https://opencti.example.com https://opencti.example.com:8443; do opencti_base_url_valid "$u" || exit 1; done\n'
            + 'for u in https://opencti.example.com/path ftp://opencti.example.com "" https://bad:99999; do if opencti_base_url_valid "$u"; then exit 1; fi; done\n'
            + 'opencti_version_valid 7.261215.0 || exit 1\n'
            + 'for v in latest "" "../7.0" "a/b"; do if opencti_version_valid "$v"; then exit 1; fi; done\n'
            + "echo OK\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("OK", proc.stdout)

    def test_env_port_bounded_and_fallback(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, name) for name in ("opencti_env_value", "opencti_env_port")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "opencti.env"
            script = (
                helpers
                + '\nOPENCTI_DEFAULT_PORT="18143"\n'
                + f'OPENCTI_ENV_FILE="{env_file}"\n'
                + 'printf "%s\\n" "$(opencti_env_port)"\n'
            )
            for content, expected in (
                ("APP__PORT=8080\n", "8080"),
                ("APP__PORT=06543\n", "6543"),
                ("APP__PORT=18446744073709551617\n", "18143"),
                ("APP__PORT=0\n", "18143"),
                ("APP__PORT=abc\n", "18143"),
            ):
                env_file.write_text(content, encoding="utf-8")
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout.strip(), expected)

    def test_seed_env_mode600_secrets_and_preservation(self) -> None:
        fn = _extract_function(self.installer, "opencti_seed_env")
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            env_file = tmp / "opt" / "opencti.env"
            creds_file = tmp / "root-creds.txt"
            script = (
                "msg_info() { :; }\nmsg_ok() { :; }\n"
                + fn
                + f'\nOPENCTI_ENV_FILE="{env_file}"\n'
                + f'OPENCTI_CREDS_FILE="{creds_file}"\n'
                + 'OPENCTI_PORT="18143"\n'
                + 'OPENCTI_BASE_URL="http://127.0.0.1:18143"\n'
                + f'OPENCTI_VAR_DIR="{tmp / "var"}"\n'
                + 'OPENCTI_ADMIN_EMAIL_DEFAULT="admin@opencti.local"\n'
                + "opencti_seed_env\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(creds_file.stat().st_mode & 0o777, 0o600)
            content = env_file.read_text(encoding="utf-8")
            self.assertIn("APP__ENCRYPTION_KEY=", content)
            self.assertIn("APP__HEALTH_ACCESS_KEY=", content)
            self.assertIn("REDIS__PASSWORD=", content)
            self.assertIn("RABBITMQ__PASSWORD=", content)
            self.assertIn("MINIO__SECRET_KEY=", content)
            self.run_bash(script)
            self.assertEqual(env_file.read_text(encoding="utf-8"), content)

    def test_health_probe_bounded(self) -> None:
        fn = (
            _extract_function(self.installer, "opencti_env_value")
            + "\n"
            + _extract_function(self.installer, "opencti_health_once")
        )
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            env_file = tmp / "opencti.env"
            env_file.write_text("APP__HEALTH_ACCESS_KEY=healthkey123\n", encoding="utf-8")
            args_file = tmp / "curl.args"
            script = (
                fn
                + f'\nOPENCTI_ENV_FILE="{env_file}"\n'
                + f'curl() {{ printf "%s\\n" "$*" > "{args_file}"; printf \'{{"status":"success"}}\\n200\'; }}\n'
                + "opencti_health_once 18143\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("--max-time 5", args)
            self.assertIn("--connect-timeout 2", args)
            self.assertIn("/health?health_access_key=healthkey123", args)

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
        self.assertIn('NSAPP="opencti"', self.ct)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.installer)
        self.assertIn("6a2454ed0c9b58fba15aac8967d56c140aafaa81f05c4a9dcd2fb2f4e49b8b40", self.installer)
        self.assertIn("node-calls-python", self.installer)
        self.assertIn("opentelemetry-exporter-prometheus==0.56b0", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/opencti", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/opencti-worker", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("opencti", app_display="OpenCTI") as sb:
            root = sb.rootfs_path("opt/opencti")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "opencti.env").write_text("", encoding="utf-8")
            (root / "version.txt").write_text("7.261214.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "opencti"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/opencti": str(root),
                    "/usr/local/bin/opencti": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'OPENCTI_ROOT="{root}"',
                    'OPENCTI_DEFAULT_VERSION="7.261215.0"',
                    'opencti_resolve_version() { echo "${MOCK_VER:-7.261215.0}"; }',
                    "opencti_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${OPENCTI_ROOT}/app.next" "${OPENCTI_ROOT}/.venv.next/bin" "${OPENCTI_ROOT}/.venv311.next/bin"', 
                    '  touch "${OPENCTI_ROOT}/app.next/staged"',
                    '  if [[ "${LAUNCHER_FAIL:-0}" == "1" ]]; then printf "# staged launcher\n" >"${OPENCTI_ROOT}/bin.opencti.next"; fi',
                    "  return 0",
                    "}",
                    'opencti_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "opencti_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "7.261215.0"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "7.261215.0")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("7.261214.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "7.261215.0"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            # Launcher-install failure must roll back to the previous
            # launcher and restart services (not strand them stopped).
            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("7.261214.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink(missing_ok=True)
            (root / "app" / "orig").touch()
            (root / "bin").mkdir(parents=True, exist_ok=True)
            (root / "bin" / "opencti").write_text("# old launcher\n", encoding="utf-8")
            (root / "bin.opencti.next").write_text("# new launcher\n", encoding="utf-8")
            # Make the launcher destination unwritable so mv -f fails
            (root / "bin").chmod(0o555)
            try:
                res_launcher_fail = sb.run(
                    driver, env_extra={"MOCK_VER": "7.261215.0", "LAUNCHER_FAIL": "1"}
                )
            finally:
                (root / "bin").chmod(0o755)
            self.assertNotEqual(res_launcher_fail.returncode, 0)
            self.assertEqual(
                (root / "bin" / "opencti").read_text(encoding="utf-8"), "# old launcher\n"
            )
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "7.261215.0"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "7.261214.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_release_layout_paths_match_bundled_tree(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(source=name):
                self.assertIn("opencti-platform/opencti-graphql", text)
                self.assertNotIn("app/opencti-graphql", text)
                self.assertNotIn("opencti-worker/src", text)
        self.assertIn("exec node build/back.mjs", self.installer)
        self.assertIn("uv python install 3.11", self.installer)
        self.assertIn("uv python install 3.11", self.ct)
        self.assertIn("python311-shim", self.installer)
        self.assertIn("python311-shim", self.ct)
        self.assertIn("APP__PYTHON_EXECUTION_VENV", self.installer)
        self.assertIn(".venv311", self.installer)
        self.assertIn(".venv311", self.ct)
        self.assertNotIn("node-gyp.js rebuild", self.installer)
        self.assertNotIn("node-gyp.js rebuild", self.ct)
        # updater must regenerate the launcher or the 3.11 wiring never
        # reaches the restarted service (and rollback must restore it)
        self.assertIn("bin.opencti.next", self.ct)
        self.assertIn("bin.opencti.previous", self.ct)
        self.assertIn("mv -f", self.ct)
        # staging must reject launcher write/chmod failures, and any swap
        # failure must roll back instead of stranding stopped services
        self.assertIn("opencti_rollback_and_probe || true", self.ct)
        self.assertIn('cd "${OPENCTI_ROOT}/app/worker"', self.installer)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "opencti")
        self.assertEqual(self.meta["interface_port"], 18143)
        self.assertEqual(self.meta["config_path"], "/opt/opencti/opencti.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/opencti.sh")


if __name__ == "__main__":
    unittest.main()

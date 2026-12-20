#!/usr/bin/env python3
"""Regression tests for the native SurfSense LXC migration."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "surfsense-install.sh"
CT = REPO_ROOT / "ct" / "surfsense.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "surfsense.json"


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


class SurfsenseInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_validators(self) -> None:
        fns = "\n".join(
            _extract_function(self.installer, name)
            for name in ("surfsense_host_valid", "surfsense_port_valid", "surfsense_allowed_hosts_valid")
        )
        script = (
            'msg_error() { :; }\n'
            + fns
            + '\nfor h in 127.0.0.1 127.0.0.2 0.0.0.0 localhost 192.168.31.10; do surfsense_host_valid "$h" || exit 1; done\n'
            + 'for h in 10.0.0.256 example.com "host name" ::1 ""; do if surfsense_host_valid "$h"; then exit 1; fi; done\n'
            + 'for p in 18142 1 65535; do surfsense_port_valid P "$p" || exit 1; done\n'
            + 'for p in 0 65536 abc "" 18x; do if surfsense_port_valid P "$p"; then exit 1; fi; done\n'
            + 'for a in "" "surfsense.example.com" "surfsense.lan,192.168.1.20"; do surfsense_allowed_hosts_valid "$a" || exit 1; done\n'
            + 'for a in "has space" "a;b" "http://x.com" "a,,b" "a/b"; do if surfsense_allowed_hosts_valid "$a"; then exit 1; fi; done\n'
            + "echo OK\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("OK", proc.stdout)

    def test_env_helpers_and_probe(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, fn)
            for fn in (
                "surfsense_host_valid",
                "surfsense_env_value",
                "surfsense_config_host",
                "surfsense_config_port",
                "surfsense_probe_host",
                "surfsense_health_once",
                "surfsense_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "surfsense.env"
            env_file.write_text("SURFSENSE_HOST=0.0.0.0\nSURFSENSE_PORT=18142\n", encoding="utf-8")
            args_file = Path(td) / "curl_args"
            script = (
                helpers
                + f'\nSURFSENSE_ENV_FILE="{env_file}"\n'
                + 'SURFSENSE_DEFAULT_HOST="127.0.0.1"\nSURFSENSE_DEFAULT_PORT="18142"\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf \'{{"status":"ok"}}\\n200\'; }}\n'
                + "surfsense_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("http://127.0.0.1:18142/api/health", args)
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
        self.assertIn('NSAPP="surfsense"', self.ct)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("MODSetter/SurfSense", self.installer)
        self.assertIn("caddy", self.installer)
        self.assertIn("SURFSENSE_LOCAL_SECRET", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/surfsense", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("surfsense", app_display="SurfSense") as sb:
            root = sb.rootfs_path("opt/surfsense")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / "version.txt").write_text("2.3.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "surfsense"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/surfsense": str(root),
                    "/usr/local/bin/surfsense": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'SURFSENSE_ROOT="{root}"',
                    'SURFSENSE_DEFAULT_VERSION="2.4.0"',
                    'surfsense_resolve_version() { echo "${MOCK_VER:-2.4.0}"; }',
                    "surfsense_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${SURFSENSE_ROOT}/app.next"',
                    '  touch "${SURFSENSE_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'surfsense_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "surfsense_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "2.4.0"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "2.4.0")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("2.3.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "2.4.0"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "2.4.0"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "2.3.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_caddy_site_is_port_only_http_with_bind(self) -> None:
        self.assertIn("http://:${SURFSENSE_PORT} {", self.installer)
        self.assertIn("bind ${SURFSENSE_HOST}", self.installer)
        self.assertNotIn("${SURFSENSE_HOST}:${SURFSENSE_PORT} {", self.installer)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "surfsense")
        self.assertEqual(self.meta["interface_port"], 18142)
        self.assertEqual(self.meta["config_path"], "/opt/surfsense/surfsense.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/surfsense.sh")


if __name__ == "__main__":
    unittest.main()

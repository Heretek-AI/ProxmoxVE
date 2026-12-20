#!/usr/bin/env python3
"""Regression tests for the native Tryton LXC migration."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "tryton-install.sh"
CT = REPO_ROOT / "ct" / "tryton.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "tryton.json"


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


class TrytonInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_bind_port_config_listen_and_probe(self) -> None:
        helpers = "\n".join(
            _extract_function(self.ct, fn)
            for fn in (
                "tryton_bind_valid",
                "tryton_port_valid",
                "tryton_config_listen",
                "tryton_probe_host",
                "tryton_health_once",
                "tryton_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            conf = Path(td) / "trytond.conf"
            conf.write_text("[web]\nlisten = 0.0.0.0:18062\n", encoding="utf-8")
            args_file = Path(td) / "curl_args"
            script = (
                'msg_error() { :; }\n'
                + helpers
                + f'\nTRYTON_CONFIG_FILE="{conf}"\n'
                + 'TRYTON_DEFAULT_HOST="127.0.0.1"\nTRYTON_DEFAULT_PORT="18062"\n'
                + 'for h in 127.0.0.1 0.0.0.0 localhost 192.168.1.5; do tryton_bind_valid "$h" || exit 1; done\n'
                + 'for h in 10.0.0.256 "bad host" ""; do if tryton_bind_valid "$h"; then exit 1; fi; done\n'
                + 'tryton_port_valid P 18062 || exit 1\n'
                + 'if tryton_port_valid P 99999; then exit 1; fi\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "200"; }}\n'
                + "tryton_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("http://127.0.0.1:18062/", args)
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
        self.assertIn('NSAPP="tryton"', self.ct)
        self.assertIn('NODE_VERSION="22" setup_nodejs', self.installer)
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.installer)
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn("trytond[postgresql]", self.installer)
        self.assertIn("tryton-sao-", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/trytond", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("tryton", app_display="Tryton") as sb:
            root = sb.rootfs_path("opt/tryton")
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "sao").mkdir(parents=True, exist_ok=True)
            (root / "sao" / "orig").touch()
            (root / "version.txt").write_text("8.2.4\n", encoding="utf-8")
            launcher = sb.bin_dir / "trytond"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/tryton": str(root),
                    "/usr/local/bin/trytond": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'TRYTON_ROOT="{root}"',
                    'TRYTON_DEFAULT_VERSION="8.2.5"',
                    'tryton_resolve_version() { echo "${MOCK_VER:-8.2.5}"; }',
                    "tryton_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${TRYTON_ROOT}/sao.next" "${TRYTON_ROOT}/.venv.next/bin"',
                    '  touch "${TRYTON_ROOT}/sao.next/staged"',
                    "  return 0",
                    "}",
                    'tryton_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "tryton_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "8.2.5"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "8.2.5")
            self.assertTrue((root / "sao" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("8.2.4\n", encoding="utf-8")
            (root / "sao" / "staged").unlink()
            (root / "sao" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "8.2.5"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "sao" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "8.2.5"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "8.2.4")
            self.assertTrue((root / "sao" / "orig").exists())

    def test_recovery_preserves_administrator_and_applies_recreated_password(self) -> None:
        self.assertIn("--administrator --email admin@example.com", self.installer)
        self.assertIn('admin_args+=(--password)', self.installer)
        gated = self.installer.index('if [[ "$pass_recreated" == "1" ]]')
        password_arg = self.installer.index('admin_args+=(--password)')
        invocation = self.installer.index('/usr/local/bin/trytond-admin "${admin_args[@]}"')
        self.assertLess(gated, password_arg)
        self.assertLess(password_arg, invocation)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "tryton")
        self.assertEqual(self.meta["interface_port"], 18062)
        self.assertEqual(self.meta["config_path"], "/opt/tryton/tryton.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/tryton.sh")


if __name__ == "__main__":
    unittest.main()

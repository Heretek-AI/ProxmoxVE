#!/usr/bin/env python3
"""Regression tests for the native Psono LXC migration."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "psono-install.sh"
CT = REPO_ROOT / "ct" / "psono.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "psono.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}(")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0 and "{" in "\n".join(out):
            break
    return "\n".join(out)


class PsonoInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_env_parser_last_value_wins_and_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in ("psono_env_value", "psono_env_host", "psono_env_port", "psono_probe_host")
                )
                with tempfile.TemporaryDirectory() as td:
                    env_file = Path(td) / "psono.env"
                    env_file.write_text(
                        "PSONO_HOST=10.0.0.1\nPSONO_HOST=127.0.0.2\nPSONO_PORT=19999\nPSONO_PORT=18116\n",
                        encoding="utf-8",
                    )
                    script = (
                        helpers
                        + f'\nPSONO_ENV_FILE="{env_file}"\n'
                        + 'PSONO_DEFAULT_HOST="127.0.0.1"\nPSONO_DEFAULT_PORT="18115"\n'
                        + 'PSONO_HOST="127.0.0.1"\nPSONO_PORT="18115"\n'
                        + 'printf "host=%s\\nport=%s\\nprobe=%s\\n" "$(psono_env_host)" "$(psono_env_port)" "$(psono_probe_host "$(psono_env_host)")"\n'
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    out = dict(line.split("=", 1) for line in proc.stdout.splitlines() if "=" in line)
                    self.assertEqual(out, {"host": "127.0.0.2", "port": "18116", "probe": "127.0.0.2"})

    def test_host_and_port_validation(self) -> None:
        script = (
            'msg_error() { :; }\n'
            + _extract_function(self.installer, "psono_host_valid")
            + "\n"
            + _extract_function(self.installer, "psono_port_valid")
            + '\nfor h in 127.0.0.1 0.0.0.0 localhost 192.168.31.10; do psono_host_valid "$h" || exit 1; done\n'
            + 'for h in 10.0.0.256 example.com "host name" ::1 ""; do if psono_host_valid "$h"; then exit 1; fi; done\n'
            + 'for p in 1 80 18115 65535; do psono_port_valid P "$p" || exit 1; done\n'
            + 'for p in 0 65536 abc -1 ""; do if psono_port_valid P "$p"; then exit 1; fi; done\n'
            + "echo OK\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("OK", proc.stdout)

    def test_seed_settings_mode600_and_preserves_existing(self) -> None:
        fn = _extract_function(self.installer, "psono_seed_settings")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sample = tmp / "sample.yaml"
            sample.write_text("HOST_URL: 'http://old'\nALLOWED_DOMAINS: ['old']\n", encoding="utf-8")
            target = tmp / ".psono_server" / "settings.yaml"
            proc = self.run_bash(fn + f'\npsono_seed_settings "{sample}" "{target}" "http://127.0.0.1:18115"\n')
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertIn("HOST_URL: 'http://127.0.0.1:18115'", target.read_text(encoding="utf-8"))

            target.write_text("# custom\nHOST_URL: 'https://vault.lan'\n", encoding="utf-8")
            target.chmod(0o644)
            proc2 = self.run_bash(fn + f'\npsono_seed_settings "{sample}" "{target}" "http://127.0.0.1:18115"\n')
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertIn("https://vault.lan", target.read_text(encoding="utf-8"))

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
        self.assertIn('NSAPP="psono"', self.ct)
        self.assertIn('PYTHON_VERSION="3.14" setup_uv', self.installer)
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn("pgcrypto,ltree", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/psono start", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("psono", app_display="Psono") as sb:
            root = sb.rootfs_path("opt/psono")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("7.5.15\n", encoding="utf-8")
            launcher = sb.bin_dir / "psono"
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
                    "/opt/psono": str(root),
                    "/usr/local/bin/psono": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'PSONO_ROOT="{root}"',
                    'PSONO_DEFAULT_VERSION="7.5.16"',
                    'psono_resolve_version() { echo "${MOCK_VER:-7.5.16}"; }',
                    "psono_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${PSONO_ROOT}/app.next" "${PSONO_ROOT}/.venv.next/bin"',
                    '  touch "${PSONO_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'psono_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "psono_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "7.5.16"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "7.5.16")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("7.5.15\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "7.5.16"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_mig_fail = sb.run(driver, env_extra={"MIGRATE_FAIL": "1", "MOCK_VER": "7.5.16"})
            self.assertNotEqual(res_mig_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "7.5.15")
            self.assertTrue((root / "app" / "orig").exists())

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "psono")
        self.assertEqual(self.meta["interface_port"], 18115)
        self.assertEqual(self.meta["config_path"], "/opt/psono/psono.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/psono.sh")


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the native WYGIWYH LXC migration."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.heretek._updater_harness import UpdaterSandbox, extract_update_function

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "wygiwyh-install.sh"
CT = REPO_ROOT / "ct" / "wygiwyh.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "wygiwyh.json"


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


class WygiwyhInstallerTests(unittest.TestCase):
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
                "wygiwyh_host_valid",
                "wygiwyh_port_valid",
                "wygiwyh_env_value",
                "wygiwyh_config_host",
                "wygiwyh_config_port",
                "wygiwyh_probe_host",
                "wygiwyh_health_once",
                "wygiwyh_wait_for_health",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "wygiwyh.env"
            env_file.write_text("WYGIWYH_HOST=0.0.0.0\nWYGIWYH_PORT=18116\n", encoding="utf-8")
            args_file = Path(td) / "curl_args"
            script = (
                'msg_error() { :; }\n'
                + helpers
                + f'\nWYGIWYH_ENV_FILE="{env_file}"\n'
                + 'WYGIWYH_DEFAULT_HOST="127.0.0.1"\nWYGIWYH_DEFAULT_PORT="18116"\n'
                + 'for h in 127.0.0.1 0.0.0.0 localhost 192.168.1.5; do wygiwyh_host_valid "$h" || exit 1; done\n'
                + 'for h in 10.0.0.256 "bad host" ""; do if wygiwyh_host_valid "$h"; then exit 1; fi; done\n'
                + 'wygiwyh_port_valid P 18116 || exit 1\n'
                + 'if wygiwyh_port_valid P 99999; then exit 1; fi\n'
                + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; printf "<title>WYGIWYH</title>\\n200"; }}\n'
                + "wygiwyh_wait_for_health\n"
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            args = args_file.read_text(encoding="utf-8")
            self.assertIn("http://127.0.0.1:18116/login/", args)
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
        self.assertIn('NSAPP="wygiwyh"', self.ct)
        self.assertIn('NODE_VERSION="22" setup_nodejs', self.installer)
        self.assertIn('PYTHON_VERSION="3.14" setup_uv', self.installer)
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn("eitchtee/WYGIWYH", self.installer)
        self.assertIn("procrastinate worker", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/wygiwyh", self.installer)

    def test_updater_staging_and_rollback(self) -> None:
        update_src = extract_update_function(self.ct)
        with UpdaterSandbox("wygiwyh", app_display="WYGIWYH") as sb:
            root = sb.rootfs_path("opt/wygiwyh")
            (root / "app").mkdir(parents=True, exist_ok=True)
            (root / "app" / "orig").touch()
            (root / ".venv" / "bin").mkdir(parents=True, exist_ok=True)
            (root / "version.txt").write_text("0.27.0\n", encoding="utf-8")
            launcher = sb.bin_dir / "wygiwyh"
            launcher.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            launcher.chmod(0o755)

            rewritten = sb.rewrite(
                update_src,
                extra={
                    "/opt/wygiwyh": str(root),
                    "/usr/local/bin/wygiwyh": str(launcher),
                },
            )
            helpers = "\n".join(
                [
                    f'WYGIWYH_ROOT="{root}"',
                    'WYGIWYH_DEFAULT_VERSION="0.28.0"',
                    'wygiwyh_resolve_version() { echo "${MOCK_VER:-0.28.0}"; }',
                    "wygiwyh_stage_release() {",
                    '  [[ "${STAGE_FAIL:-0}" == "1" ]] && return 1',
                    '  mkdir -p "${WYGIWYH_ROOT}/app.next" "${WYGIWYH_ROOT}/.venv.next/bin"',
                    '  touch "${WYGIWYH_ROOT}/app.next/staged"',
                    "  return 0",
                    "}",
                    'wygiwyh_wait_for_health() { [[ "${PROBE_FAIL:-0}" != "1" ]]; }',
                    _extract_function(self.ct, "wygiwyh_rollback_and_probe"),
                ]
            )
            driver = sb.write_driver(rewritten, preamble=sb.preamble(helpers))

            res = sb.run(driver, env_extra={"MOCK_VER": "0.28.0"})
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "0.28.0")
            self.assertTrue((root / "app" / "staged").exists())

            sb.log_file.write_text("", encoding="utf-8")
            (root / "version.txt").write_text("0.27.0\n", encoding="utf-8")
            (root / "app" / "staged").unlink()
            (root / "app" / "orig").touch()
            res_stage_fail = sb.run(driver, env_extra={"STAGE_FAIL": "1", "MOCK_VER": "0.28.0"})
            self.assertNotEqual(res_stage_fail.returncode, 0)
            sb.assert_no_calls("systemctl stop")
            self.assertTrue((root / "app" / "orig").exists())

            sb.log_file.write_text("", encoding="utf-8")
            res_probe_fail = sb.run(driver, env_extra={"PROBE_FAIL": "1", "MOCK_VER": "0.28.0"})
            self.assertNotEqual(res_probe_fail.returncode, 0)
            self.assertEqual((root / "version.txt").read_text(encoding="utf-8").strip(), "0.27.0")
            self.assertTrue((root / "app" / "orig").exists())

    def test_frontend_build_caps_node_heap(self) -> None:
        # Installer: textual order matches execution order.
        self.assertIn("--max-old-space-size=768", self.installer)
        self.assertIn('wygiwyh_operator_node_options="${NODE_OPTIONS:-}"', self.installer)
        self.assertLess(
            self.installer.index('wygiwyh_operator_node_options="${NODE_OPTIONS:-}"'),
            self.installer.index("setup_nodejs"),
        )
        # CT updater: follow calls update_script -> setup_nodejs -> stage.
        # The capture must happen at update_script entry, before either path
        # can run setup_nodejs, and the stage builder must consume it.
        self.assertIn("--max-old-space-size=768", self.ct)
        capture = 'local wygiwyh_operator_node_options="${NODE_OPTIONS:-}"'
        self.assertIn(capture, self.ct)
        update_body = self.ct[self.ct.index("function update_script()"):]
        self.assertLess(update_body.index(capture), update_body.index("setup_nodejs"))
        # setup_nodejs appends its own --max-old-space-size to NODE_OPTIONS;
        # the build must strip it or Node keeps the last (larger) flag.
        # Behavioral check: execute each script's own option-processing
        # assignments and assert the exact resulting NODE_OPTIONS.
        cases = [
            ("", "--max-old-space-size=768"),
            ("--max-old-space-size=1536", "--max-old-space-size=768"),
            (
                "--max-old-space-size=4096 --enable-source-maps",
                "--enable-source-maps --max-old-space-size=768",
            ),
            (
                "--foo --max-old-space-size 2048 --bar",
                "--foo --bar --max-old-space-size=768",
            ),
            (
                '--require="/opt/node  hooks/preload.cjs" --max-old-space-size=4096',
                '--require="/opt/node  hooks/preload.cjs" --max-old-space-size=768',
            ),
            (
                '--require="/opt/node\\"  hooks/preload.cjs" --max-old-space-size=4096',
                '--require="/opt/node\\"  hooks/preload.cjs" --max-old-space-size=768',
            ),
            (
                "--require=/opt/o'neil/a.cjs --require=\"/opt/o'neil  hooks/b.cjs\" --max-old-space-size=4096",
                "--require=/opt/o'neil/a.cjs --require=\"/opt/o'neil  hooks/b.cjs\" --max-old-space-size=768",
            ),
            (
                "--require=/opt/node\thooks/preload.cjs --max-old-space-size=4096",
                "--require=/opt/node\thooks/preload.cjs --max-old-space-size=768",
            ),
        ]
        for name, text in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(source=name):
                start = text.index("wygiwyh_toks=()")
                end = text.index("\n", text.index("export NODE_OPTIONS=", start)) + 1
                snippet = text[start:end]
                for given, expected in cases:
                    quoted = "'" + given.replace("'", "'\\''") + "'"
                    script = (
                        f'wygiwyh_operator_node_options={quoted}\n'
                        + snippet
                        + 'printf "%s\n" "${NODE_OPTIONS:-}"\n'
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(proc.stdout.strip(), expected)
                # A bare heap flag followed by another option must fail
                # loudly instead of silently consuming that option.
                for name, text in (("ct", self.ct), ("install", self.installer)):
                    with self.subTest(source=name, case="missing-heap-value"):
                        start = text.index("wygiwyh_toks=()")
                        end = text.index("\n", text.index("export NODE_OPTIONS=", start)) + 1
                        snippet = text[start:end]
                        given = "--max-old-space-size --require=/opt/a.cjs"
                        quoted = "'" + given.replace("'", "'\\''") + "'"
                        script = (
                            f'wygiwyh_operator_node_options={quoted}\n'
                            + snippet
                            + 'printf "%s\n" "${NODE_OPTIONS:-}"\n'
                        )
                        proc = self.run_bash(script)
                        self.assertNotEqual(proc.returncode, 0)
                        self.assertIn("requires a numeric value", proc.stderr)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "wygiwyh")
        self.assertEqual(self.meta["interface_port"], 18116)
        self.assertEqual(self.meta["config_path"], "/opt/wygiwyh/wygiwyh.env")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/wygiwyh.sh")


if __name__ == "__main__":
    unittest.main()

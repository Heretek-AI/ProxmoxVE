#!/usr/bin/env python3
"""Regression tests for the native Nutify LXC settings helpers."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "nutify-install.sh"
CT = REPO_ROOT / "ct" / "nutify.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "nutify.json"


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


class NutifySettingsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_settings_value_strips_inline_comments_and_uses_env_var_dir(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in ("nutify_env_value", "nutify_settings_value")
                )
                with tempfile.TemporaryDirectory() as td:
                    tmp = Path(td)
                    default_var = tmp / "var" / "nutify"
                    relocated = tmp / "relocated"
                    for var_dir, port in ((default_var, "18039"), (relocated, "18040")):
                        cfg = var_dir / "app" / "config"
                        cfg.mkdir(parents=True)
                        (cfg / "settings.txt").write_text(
                            f"# Nutify settings\nSERVER_PORT = {port} # custom port\n",
                            encoding="utf-8",
                        )
                    env_file = tmp / "nutify.env"
                    env_file.write_text(
                        f"NUTIFY_VAR={default_var}\nNUTIFY_VAR={relocated}\n",
                        encoding="utf-8",
                    )
                    script = (
                        helpers
                        + f'\nNUTIFY_ENV_FILE="{env_file}"\n'
                        + f'NUTIFY_VAR_DIR="{default_var}"\n'
                        + 'nutify_settings_value "SERVER_PORT"\n'
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(proc.stdout.strip(), "18040")

    def test_env_value_matches_sourced_launcher_semantics(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            with self.subTest(source=name):
                fn = _extract_function(source, "nutify_env_value")
                with tempfile.TemporaryDirectory() as td:
                    env_file = Path(td) / "nutify.env"
                    env_file.write_text(
                        "NUTIFY_VAR=/opt/nutify/var/nutify # retained state\n"
                        "export NUTIFY_VAR=/mnt/nutify\n"
                        "OTHER=#foo\n"
                        'QUOTED="a # b"\n',
                        encoding="utf-8",
                    )
                    script = (
                        fn
                        + f'\nNUTIFY_ENV_FILE="{env_file}"\n'
                        + 'for k in NUTIFY_VAR OTHER QUOTED; do printf "%s=" "$k";'
                        + ' nutify_env_value "$k" || echo MISSING; done\n'
                    )
                    proc = self.run_bash(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(
                        proc.stdout.splitlines(),
                        ["NUTIFY_VAR=/mnt/nutify", "OTHER=#foo", "QUOTED=a # b"],
                    )

    def test_update_rejects_legacy_tap_layout(self) -> None:
        self.assertIn("readlink -f /usr/local/bin/nutify", self.ct)
        self.assertIn("legacy tap layout that cannot be migrated in place", self.ct)
        guard = self.ct.index("readlink -f /usr/local/bin/nutify")
        staging = self.ct.index("Staging ${APP} ${version} before stopping service")
        self.assertLess(guard, staging)

    def test_launcher_seeds_settings_path_once_with_native_ssl_paths(self) -> None:
        self.assertIn('! -e "${NUTIFY_VAR}/config/settings_path.txt"', self.installer)
        self.assertIn("SSL_CERT = ${NUTIFY_VAR}/app/ssl/", self.installer)
        self.assertIn("SSL_KEY = ${NUTIFY_VAR}/app/ssl/", self.installer)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "nutify")
        self.assertEqual(self.meta["install_methods"][0]["script"], "ct/nutify.sh")


if __name__ == "__main__":
    unittest.main()

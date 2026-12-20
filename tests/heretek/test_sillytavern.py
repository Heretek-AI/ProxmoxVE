#!/usr/bin/env python3
"""Regression tests for the native SillyTavern LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "sillytavern-install.sh"
CT = REPO_ROOT / "ct" / "sillytavern.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "sillytavern.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    if name == "update_script":
        end = next(i for i in range(start, len(lines)) if lines[i] == "start")
        return "\n".join(lines[start:end])
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class SillyTavernInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_no_tap_pkg_dependencies(self) -> None:
        for text in (self.installer, self.ct, META.read_text(encoding="utf-8")):
            self.assertNotIn("tap-pkg.func", text)
            self.assertNotIn("tap_pkg_", text)
            self.assertNotIn("homebrew-tap", text)

    def test_render_config_and_credentials(self) -> None:
        fn = _extract_function(self.installer, "sillytavern_render_config")
        with tempfile.TemporaryDirectory() as tmp:
            tpl = Path(tmp) / "tpl.yaml"
            out = Path(tmp) / "config.yaml"
            tpl.write_text('ipv4: __SILLYTAVERN_BIND__\nport: __SILLYTAVERN_PORT__\npassword: "__SILLYTAVERN_PASSWORD__"\n', encoding="utf-8")
            res = self.run_bash(
                'SILLYTAVERN_DEFAULT_HOST="127.0.0.1"\n'
                + fn
                + f'\nsillytavern_render_config "{tpl}" "{out}" localhost 18134 deadbeef\n'
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(out.stat().st_mode & 0o777, 0o600)
            content = out.read_text(encoding="utf-8")
            self.assertIn("ipv4: 127.0.0.1", content)
            self.assertNotIn("__SILLYTAVERN_", content)

    def test_config_bind_strips_yaml_quotes(self) -> None:
        fn = _extract_function(self.installer, "sillytavern_config_bind")
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "config.yaml"
            for raw, expected in (
                ('ipv4: "192.168.1.10"\n', "192.168.1.10"),
                ("ipv4: '192.168.1.11'\n", "192.168.1.11"),
                ("ipv4: 192.168.1.12\n", "192.168.1.12"),
            ):
                cfg.write_text(raw, encoding="utf-8")
                res = self.run_bash(
                    f'SILLYTAVERN_CONFIG_FILE="{cfg}"\nSILLYTAVERN_HOST="127.0.0.1"\n'
                    + fn
                    + "\nsillytavern_config_bind\n"
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(res.stdout.strip(), expected)

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="sillytavern"', self.ct)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("https://api.github.com/repos/SillyTavern/SillyTavern/releases/latest", self.installer)
        self.assertIn("sillytavern_patch_and_prepare", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("sillytavern_rollback_and_probe", updater)
        self.assertIn("sillytavern_wait_for_health", updater)
        self.assertGreater(updater.index("systemctl restart sillytavern"), updater.index("build-lib.js"))
        self.assertGreater(updater.index("sillytavern_wait_for_health"), updater.index("systemctl restart sillytavern"))
        self.assertGreater(updater.index('>"$SILLYTAVERN_VERSION_FILE"'), updater.index("sillytavern_wait_for_health"))

    def test_secrets_not_logged(self) -> None:
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("password", "pass"):
                    self.assertNotIn(f"${var}", line, line)
                    self.assertNotIn(f"${{{var}", line, line)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "sillytavern")
        self.assertEqual(self.meta["interface_port"], 18134)
        self.assertEqual(self.meta["config_path"], "/opt/sillytavern/config/config.yaml")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (2, 2048, 8))


if __name__ == "__main__":
    unittest.main()

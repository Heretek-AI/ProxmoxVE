#!/usr/bin/env python3
"""Regression tests for the native Immich Power Tools LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "immich-power-tools-install.sh"
CT = REPO_ROOT / "ct" / "immich-power-tools.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "immich-power-tools.json"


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


class ImmichPowerToolsInstallerTests(unittest.TestCase):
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

    def test_validators_and_env_seeding(self) -> None:
        fn = _extract_function(self.installer, "immich_power_tools_host_valid")
        script = fn + '\nfor h in 127.0.0.1 0.0.0.0 localhost 10.0.0.256 ""; do if immich_power_tools_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi; done\n'
        res = self.run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("OK 127.0.0.1", res.stdout)
        self.assertIn("BAD 10.0.0.256", res.stdout)

        ensure_fn = _extract_function(self.installer, "immich_power_tools_ensure_env")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "ipt"
            state = root / "var" / "immich-power-tools"
            env_file = root / "immich-power-tools.env"
            res = self.run_bash(
                f'IMMICH_POWER_TOOLS_DIR="{root}"\nIMMICH_POWER_TOOLS_STATE_DIR="{state}"\nIMMICH_POWER_TOOLS_ENV_FILE="{env_file}"\n'
                + 'IMMICH_POWER_TOOLS_HOST="127.0.0.1"\nIMMICH_POWER_TOOLS_PORT="18058"\n'
                + ensure_fn
                + '\nimmich_power_tools_ensure_env "super-secret"\n'
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertIn("JWT_SECRET=super-secret", env_file.read_text(encoding="utf-8"))

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="immich-power-tools"', self.ct)
        self.assertIn('NODE_VERSION="22" setup_nodejs', self.installer)
        self.assertIn("https://bun.sh/install", self.installer)
        self.assertIn("https://api.github.com/repos/immich-power-tools/immich-power-tools/releases/latest", self.installer)
        self.assertIn("immich_power_tools_patch_source", self.installer)
        self.assertIn("ProtectSystem=full", self.installer)
        self.assertNotIn("ProtectSystem=strict", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("immich_power_tools_rollback_and_probe", updater)
        self.assertIn("immich_power_tools_wait_for_health", updater)
        self.assertGreater(updater.index("systemctl restart immich-power-tools"), updater.index("npm run build"))
        self.assertGreater(updater.index("immich_power_tools_wait_for_health"), updater.index("systemctl restart immich-power-tools"))
        self.assertGreater(updater.index('>"$IMMICH_POWER_TOOLS_VERSION_FILE"'), updater.index("immich_power_tools_wait_for_health"))

    def test_secrets_not_logged(self) -> None:
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("jwt_secret", line, line)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "immich-power-tools")
        self.assertEqual(self.meta["interface_port"], 18058)
        self.assertEqual(self.meta["config_path"], "/opt/immich-power-tools/immich-power-tools.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (2, 4096, 16))


if __name__ == "__main__":
    unittest.main()

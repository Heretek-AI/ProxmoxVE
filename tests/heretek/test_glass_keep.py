#!/usr/bin/env python3
"""Regression tests for the native Glass Keep LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "glass-keep-install.sh"
CT = REPO_ROOT / "ct" / "glass-keep.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "glass-keep.json"


def _extract_function(text: str, name: str) -> str:
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class GlassKeepInstallerTests(unittest.TestCase):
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
        fn = _extract_function(self.installer, "glass_keep_host_valid")
        script = fn + '\nfor h in 127.0.0.1 0.0.0.0 localhost 10.0.0.256 ""; do if glass_keep_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi; done\n'
        res = self.run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("OK 127.0.0.1", res.stdout)
        self.assertIn("BAD 10.0.0.256", res.stdout)

        seed_fns = "\n".join(_extract_function(self.installer, n) for n in ("glass_keep_env_value", "glass_keep_write_creds_from_env", "glass_keep_seed_env"))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "gk"
            state = root / "state"
            env_file = root / "glass-keep.env"
            creds_file = Path(tmp) / "creds.txt"
            res = self.run_bash(
                "set -euo pipefail\n"
                f'GLASS_KEEP_DIR="{root}"\nGLASS_KEEP_STATE_DIR="{state}"\nGLASS_KEEP_ENV_FILE="{env_file}"\nGLASS_KEEP_CREDS_FILE="{creds_file}"\nGLASS_KEEP_HOST="127.0.0.1"\nGLASS_KEEP_PORT="18065"\n'
                + seed_fns
                + "\nglass_keep_seed_env\n"
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(env_file.stat().st_mode & 0o777, 0o600)
            self.assertEqual(creds_file.stat().st_mode & 0o777, 0o600)
            env_text = env_file.read_text(encoding="utf-8")
            creds_text = creds_file.read_text(encoding="utf-8")
            jwt_match = re.search(r"^JWT_SECRET=([0-9a-f]{64})$", env_text, re.M)
            password_match = re.search(r"^INITIAL_ADMIN_PASSWORD=([0-9a-f]{32})$", env_text, re.M)
            self.assertIsNotNone(jwt_match)
            self.assertIsNotNone(password_match)
            self.assertIn(f"JWT_SECRET={jwt_match.group(1)}", creds_text)
            self.assertIn(f"INITIAL_ADMIN_PASSWORD={password_match.group(1)}", creds_text)

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="glass-keep"', self.ct)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("https://api.github.com/repos/nikunjsingh93/react-glass-keep/releases/latest", self.installer)
        self.assertIn("glass_keep_patch_server", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("glass_keep_rollback_and_probe", updater)
        self.assertIn("glass_keep_wait_for_health", updater)
        self.assertGreater(updater.index("systemctl restart glass-keep"), updater.index("npm prune --omit=dev"))
        self.assertGreater(updater.index("glass_keep_wait_for_health"), updater.index("systemctl restart glass-keep"))
        self.assertGreater(updater.index('>"$GLASS_KEEP_VERSION_FILE"'), updater.index("glass_keep_wait_for_health"))

    def test_secrets_not_logged(self) -> None:
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("jwt_secret", "admin_password", "JWT_SECRET=", "INITIAL_ADMIN_PASSWORD="):
                    self.assertNotIn(var, line, line)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "glass-keep")
        self.assertEqual(self.meta["interface_port"], 18065)
        self.assertEqual(self.meta["config_path"], "/opt/glass-keep/glass-keep.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (2, 2048, 8))


if __name__ == "__main__":
    unittest.main()

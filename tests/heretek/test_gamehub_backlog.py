#!/usr/bin/env python3
"""Regression tests for the native GameHub Backlog LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "gamehub-backlog-install.sh"
CT = REPO_ROOT / "ct" / "gamehub-backlog.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "gamehub-backlog.json"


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


class GamehubBacklogInstallerTests(unittest.TestCase):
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

    def test_validators_and_health_helpers(self) -> None:
        fn = _extract_function(self.installer, "gamehub_backlog_host_valid")
        script = fn + '\nfor h in 127.0.0.1 0.0.0.0 localhost 10.0.0.256 ""; do if gamehub_backlog_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi; done\n'
        res = self.run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("OK 127.0.0.1", res.stdout)
        self.assertIn("BAD 10.0.0.256", res.stdout)

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="gamehub-backlog"', self.ct)
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('NODE_VERSION="24" setup_nodejs', self.installer)
        self.assertIn("https://api.github.com/repos/goncalojbsousa/gamehub-backlog/commits/", self.installer)
        self.assertIn("gamehub_backlog_patch_source", self.installer)
        self.assertIn("nodemailer", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("gamehub_backlog_rollback_and_probe", updater)
        self.assertIn("gamehub_backlog_run_migrate", updater)
        self.assertIn("gamehub_backlog_wait_for_health", updater)
        self.assertGreater(updater.index("systemctl start gamehub-backlog"), updater.index("npm run build"))
        self.assertGreater(updater.index("gamehub_backlog_wait_for_health"), updater.index("systemctl start gamehub-backlog"))
        self.assertGreater(updater.index('>"$GAMEHUB_BACKLOG_VERSION_FILE"'), updater.index("gamehub_backlog_wait_for_health"))

    def test_secrets_not_logged(self) -> None:
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("db_password", "auth_secret", "auth_salt", "database_url"):
                    self.assertNotIn(var, line, line)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "gamehub-backlog")
        self.assertEqual(self.meta["interface_port"], 18048)
        self.assertEqual(self.meta["config_path"], "/opt/gamehub-backlog/gamehub-backlog.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (2, 4096, 12))


if __name__ == "__main__":
    unittest.main()

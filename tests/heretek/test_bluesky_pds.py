#!/usr/bin/env python3
"""Regression tests for the native Bluesky PDS LXC installer."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "bluesky-pds-install.sh"
CT = REPO_ROOT / "ct" / "bluesky-pds.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "bluesky-pds.json"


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


class BlueskyPdsInstallerTests(unittest.TestCase):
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

    def test_env_port_helper(self) -> None:
        fn = _extract_function(self.ct, "bluesky_pds_health_port")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "bluesky-pds.env"
            env_file.write_text("PDS_PORT=19000\n", encoding="utf-8")
            res = self.run_bash(
                f'BLUESKY_PDS_ENV_FILE="{env_file}"\n'
                + fn
                + "\nbluesky_pds_health_port\n"
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), "19000")

            env_file.write_text("PDS_PORT=99999\n", encoding="utf-8")
            res = self.run_bash(
                f'BLUESKY_PDS_ENV_FILE="{env_file}"\n'
                + fn
                + "\nbluesky_pds_health_port\n"
            )
            self.assertEqual(res.stdout.strip(), "18017")

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="bluesky-pds"', self.ct)
        self.assertIn("export var_bluesky_pds_hostname=", self.ct)
        self.assertIn(
            'NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs', self.installer
        )
        self.assertIn(
            "https://api.github.com/repos/bluesky-social/pds/tags?per_page=1",
            self.installer,
        )
        self.assertIn(
            "https://api.github.com/repos/bluesky-social/pds/tags?per_page=1",
            self.ct,
        )
        self.assertNotIn(
            "https://api.github.com/repos/bluesky-social/pds/releases/latest",
            self.ct,
        )
        self.assertIn("pnpm install --production --frozen-lockfile", self.installer)

        updater = _extract_function(self.ct, "update_script")
        self.assertIn("bluesky_pds_rollback_and_probe", updater)
        self.assertIn("bluesky_pds_wait_for_health", updater)
        self.assertGreater(
            updater.index("systemctl restart bluesky-pds"),
            updater.index("pnpm install"),
        )
        self.assertGreater(
            updater.index("bluesky_pds_wait_for_health"),
            updater.index("systemctl restart bluesky-pds"),
        )
        self.assertGreater(
            updater.index('>"$BLUESKY_PDS_VERSION_FILE"'),
            updater.index("bluesky_pds_wait_for_health"),
        )

    def test_resolve_tag_uses_latest_tag_when_no_github_release_exists(self) -> None:
        fn = _extract_function(self.installer, "bluesky_pds_resolve_tag")
        script = (
            "BLUESKY_PDS_VERSION=latest\n"
            'curl() { case "$*" in *"/tags?per_page=1"*) '
            "printf '%s\\n' '[{\"name\":\"v0.4.7001\"}]' ;; *) return 22 ;; esac; }\n"
            + fn
            + "\nbluesky_pds_resolve_tag\n"
        )
        res = self.run_bash(script)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "v0.4.7001")

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertGreaterEqual(self.installer.count("openssl rand -hex 32"), 3)
        self.assertIn('chmod 600 "$BLUESKY_PDS_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$BLUESKY_PDS_CREDS_FILE"', self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in (
                    "jwt_secret",
                    "plc_key",
                    "admin_password",
                    "ops_admin_password",
                ):
                    self.assertNotIn(var, line, line)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "bluesky-pds")
        self.assertEqual(self.meta["interface_port"], 18017)
        self.assertEqual(self.meta["config_path"], "/opt/bluesky-pds/bluesky-pds.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (1, 2048, 16))


if __name__ == "__main__":
    unittest.main()

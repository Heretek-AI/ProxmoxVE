#!/usr/bin/env python3
"""Regression tests for the native Claper LXC installer.

Covers the contract the installer and updater must keep:
  * ct/claper.sh first three lines stay fixed and NSAPP is pinned to claper,
  * native installation fetches ClaperCo/Claper from GitHub, installs
    OTP 28.0.1 + Elixir 1.18.4 + Node.js 22 and builds a native Phoenix
    release without tap-pkg or libssl4 hacks,
  * PostgreSQL 16 is provisioned, secrets live only in mode-0600 files
    and are never printed, and claper migrate/seed run before startup,
  * lockstep env/probe/validator helpers behave identically between ct
    and install scripts,
  * native updater stages and builds before stop, migrates before restart,
    records version after probe, and rolls back on failure.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "claper-install.sh"
CT = REPO_ROOT / "ct" / "claper.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "claper.json"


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


class ClaperInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_ct_bootstrap_slug_and_resources(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text().splitlines()[:3]
        self.assertEqual(self.ct.splitlines()[:3], ztnet)
        self.assertIn('APP="Claper"', self.ct)
        self.assertIn('NSAPP="claper"', self.ct)
        self.assertGreater(self.ct.index('NSAPP="claper"'), self.ct.index("\nvariables\n"))
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_claper_host=", self.ct)
        self.assertIn("export var_claper_port=", self.ct)
        self.assertIn("export var_claper_base_url=", self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)

    def test_no_tap_pkg_banner_or_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("tap_pkg", text, name)
            self.assertNotIn("tap-pkg", text, name)
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
            self.assertNotIn("libcrypto.so.4", text, name)
            self.assertNotIn("libssl4", text, name)

    def test_lockstep_helpers_match_scripts(self) -> None:
        for fn in (
            "claper_host_valid",
            "claper_port_valid",
            "claper_env_value",
            "claper_config_host",
            "claper_config_port",
            "claper_probe_host",
            "claper_probe_url",
            "claper_health_once",
            "claper_wait_for_health",
            "claper_run_migrate",
        ):
            self.assertEqual(
                _extract_function(self.ct, fn),
                _extract_function(self.installer, fn),
                fn,
            )

    def test_validators_and_version_pin_guards(self) -> None:
        fn_host = _extract_function(self.installer, "claper_host_valid")
        fn_port = _extract_function(self.installer, "claper_port_valid")
        fn_ver = _extract_function(self.installer, "claper_version_valid")
        fn_url = _extract_function(self.installer, "claper_base_url_valid")
        script = (
            fn_host
            + "\n"
            + fn_port
            + "\n"
            + fn_ver
            + "\n"
            + fn_url
            + '\nfor h in 127.0.0.1 0.0.0.0 :: ::1 192.168.1.5; do claper_host_valid "$h" || exit 1; done'
            + '\nfor h in example.com 256.0.0.1 ""; do if claper_host_valid "$h"; then exit 2; fi; done'
            + '\nfor p in 1 18041 65535; do claper_port_valid "$p" || exit 3; done'
            + '\nfor p in 0 65536 abc ""; do if claper_port_valid "$p"; then exit 4; fi; done'
            + '\nfor v in latest 3.3.0; do claper_version_valid "$v" || exit 5; done'
            + '\nif claper_version_valid "../bad"; then exit 6; fi'
            + '\nfor u in "http://127.0.0.1:18041" "https://claper.example.com"; do claper_base_url_valid "$u" || exit 7; done'
            + '\nfor u in "ftp://bad" "https://claper.example.com/"; do if claper_base_url_valid "$u"; then exit 8; fi; done\n'
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_env_parsing_and_probe_urls(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, fn)
            for fn in (
                "claper_host_valid",
                "claper_port_valid",
                "claper_env_value",
                "claper_config_host",
                "claper_config_port",
                "claper_probe_host",
                "claper_probe_url",
            )
        )
        for content, expected_url in (
            ("LISTEN_IP=127.0.0.1\nPORT=18041\n", "http://127.0.0.1:18041/"),
            ("LISTEN_IP=0.0.0.0\nPORT=18041\n", "http://127.0.0.1:18041/"),
            ("LISTEN_IP=::1\nPORT=18041\n", "[::1]:18041/"),
            ("LISTEN_IP=192.168.1.20\nPORT=19000\n", "192.168.1.20:19000/"),
            ("LISTEN_IP=bad host\nPORT=abc\n", "http://127.0.0.1:18041/"),
        ):
            with self.subTest(content=content):
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "claper.env"
                    env_file.write_text(content)
                    proc = self.run_bash(
                        helpers
                        + f'\nCLAPER_ENV_FILE="{env_file}"\nCLAPER_HOST="127.0.0.1"\nCLAPER_PORT="18041"\nclaper_probe_url\n'
                    )
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(proc.stdout.strip(), expected_url)

    def test_health_once_requires_http_200(self) -> None:
        fn = _extract_function(self.installer, "claper_health_once")
        for code, expected in (("200", 0), ("302", 1), ("500", 1), ("", 1)):
            with self.subTest(code=code):
                proc = self.run_bash(
                    fn
                    + f'\ncurl() {{ printf "%s" "{code}"; }}\nclaper_health_once "http://127.0.0.1:18041/"\n'
                )
                self.assertEqual(proc.returncode, expected)

    def test_write_env_file_content_and_modes(self) -> None:
        fn = _extract_function(self.installer, "claper_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "claper" / "claper.env"
            var_dir = Path(tmp) / "var"
            proc = self.run_bash(
                fn
                + f'\nCLAPER_ENV_FILE="{env_file}"\n'
                + f'CLAPER_VAR_DIR="{var_dir}"\n'
                + 'CLAPER_HOST="127.0.0.1"\nCLAPER_PORT="18041"\n'
                + 'CLAPER_BASE_URL="http://127.0.0.1:18041"\n'
                + 'claper_write_env_file "dbpass123" "secretkey123"\n'
                + 'stat -c %a "$CLAPER_ENV_FILE"\n'
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "600")
            body = env_file.read_text()
            self.assertIn("DATABASE_URL=postgres://claper:dbpass123@127.0.0.1:5432/claper", body)
            self.assertIn("SECRET_KEY_BASE=secretkey123", body)
            self.assertIn("LISTEN_IP=127.0.0.1", body)
            self.assertIn("PORT=18041", body)
            self.assertIn("BASE_URL=http://127.0.0.1:18041", body)
            self.assertIn(f"PRESENTATION_STORAGE_DIR={var_dir}", body)
            self.assertIn("PRESENTATION_STORAGE=local", body)

    def test_native_github_elixir_install_and_tools(self) -> None:
        self.assertIn('CLAPER_REPO="ClaperCo/Claper"', self.installer)
        self.assertIn("api.github.com/repos/${CLAPER_REPO}/releases/latest", self.installer)
        self.assertIn("https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/OTP-", self.installer)
        self.assertIn("https://github.com/elixir-lang/elixir/releases/download/v", self.installer)
        self.assertNotIn("https://elixir-lang.org/install.sh", self.installer)
        self.assertIn("elixir@1.18.4", self.installer)
        self.assertIn("otp@28.0.1", self.installer)
        self.assertIn('NODE_VERSION="22" setup_nodejs', self.installer)
        self.assertIn("mix assets.deploy", self.installer)
        self.assertIn("mix release --overwrite", self.installer)
        self.assertIn("ghostscript", self.installer)
        self.assertIn("imagemagick", self.installer)
        self.assertIn("libreoffice-impress", self.installer)
        self.assertIn("claper_write_launcher", self.installer)
        self.assertIn("/usr/local/bin/claper", self.installer)

    def test_postgres_provisioning_and_secret_isolation(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="claper" PG_DB_USER="claper"', self.installer)
        self.assertIn('chmod 600 "$CLAPER_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$CLAPER_CREDS_FILE"', self.installer)
        self.assertIn("Existing ${CLAPER_ENV_FILE} preserved; secrets not regenerated", self.installer)
        secret_vars = ("claper_db_password", "claper_secret_key_base", "PG_DB_PASS", "ops_secret_key_base")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_migrate_seed_and_service_wiring(self) -> None:
        self.assertIn("claper_run_migrate", self.installer)
        self.assertIn("claper_run_seed", self.installer)
        self.assertIn("Claper.Release.migrate", self.installer)
        self.assertIn("Claper.Release.seeds", self.installer)
        self.assertIn("Environment=CLAPER_ENV_FILE=${CLAPER_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/claper", self.installer)
        self.assertIn("systemctl enable -q claper", self.installer)
        self.assertLess(
            self.installer.index("claper_run_seed"),
            self.installer.index("systemctl enable -q claper"),
        )

    def test_ct_update_stages_before_stop_and_rolls_back(self) -> None:
        update = _extract_function(self.ct, "update_script")
        self.assertIn("mix release --overwrite", update)
        self.assertLess(update.index("curl -fsSL"), update.index("systemctl stop claper"))
        self.assertLess(update.index("systemctl stop claper"), update.index("claper_run_migrate"))
        self.assertLess(update.index("claper_run_migrate"), update.index("systemctl restart claper"))
        self.assertLess(update.index("claper_wait_for_health"), update.index('>"$CLAPER_VERSION_FILE"'))
        self.assertIn("claper_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("claper_wait_for_health"), 3)

    def test_catalog_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "claper")
        self.assertEqual(self.meta["name"], "Claper")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18041)
        self.assertEqual(self.meta["config_path"], "/opt/claper/claper.env")
        self.assertEqual(self.meta["default_credentials"]["username"], "admin@claper.co")
        self.assertEqual(self.meta["default_credentials"]["password"], "claper")
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/claper.sh")
        self.assertEqual(method["resources"], {"cpu": 2, "ram": 4096, "hdd": 20, "os": "Debian", "version": "13"})


    def test_debian_toolchain_and_update_failure_propagation(self) -> None:
        update = _extract_function(self.ct, "update_script")
        self.assertIn("mix assets.deploy || exit 1", update)
        self.assertIn("mix release --overwrite || exit 1", update)
        self.assertGreater(
            update.index("s|^CLAPER_VERSION="),
            update.index("if claper_wait_for_health; then"),
        )

if __name__ == "__main__":
    unittest.main()

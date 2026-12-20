#!/usr/bin/env python3
"""Regression tests for the native MISP LXC installer.

Covers the contract the installer and updater must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned,
  * native installation clones MISP/MISP with submodules from GitHub,
    installs production PHP dependencies via Composer, provisions
    PostgreSQL 16 + Redis + PHP 8.3 extensions without tap-pkg,
  * the mode-0600 env file at /opt/misp/misp.env holds MISP_DB_*,
    MISP_HOST/MISP_PORT, MISP_HOME and MISP_SETTING_* values; an
    existing env file is preserved and secrets are never regenerated,
  * install and update gate on a bounded GET /users/login probe and
    the native updater stages before stop, records version after probe,
    and rolls back on failure,
  * bind validation accepts only loopback/localhost/IPv4 addresses, and
    the login probe uses loopback/scheme-less URLs.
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
INSTALLER = REPO_ROOT / "install" / "misp-install.sh"
CT = REPO_ROOT / "ct" / "misp.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "misp.json"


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


class MispInstallerTests(unittest.TestCase):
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

    def test_bind_validation(self) -> None:
        fn = _extract_function(self.installer, "misp_bind_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.1",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r b; do\n"
            '  if misp_bind_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
            "done\n"
        )
        proc = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(valid + invalid) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for bind in valid:
            self.assertIn(f"OK {bind}", lines)
        for bind in invalid:
            self.assertIn(f"BAD {bind}", lines)

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "misp_env_value",
                "misp_config_host",
                "misp_config_port",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "misp.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nMISP_ENV_FILE="{env_file}"\n'
                + 'MISP_PORT="18141"\n'
                + 'printf "host=%s\\n" "$(misp_config_host)"\n'
                + 'printf "port=%s\\n" "$(misp_config_port)"\n'
                + 'printf "dbname=%s\\n" "$(misp_env_value MISP_DB_NAME)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        out = {}
        for line in result.stdout.splitlines():
            if "=" in line:
                key, value = line.split("=", 1)
                out[key] = value
        return out

    def test_env_parse_defaults_and_values(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "MISP_HOST=127.0.0.1\nMISP_PORT=18141\nMISP_DB_NAME=misp\n"
                )
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18141")
                self.assertEqual(out["dbname"], "misp")
        out = self._run_env_helpers(
            self.installer, "MISP_HOST=192.168.31.10\nMISP_PORT=18099\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["port"], "18099")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "MISP_HOST=not a host\nMISP_PORT=abc\n",
            "MISP_HOST=\nMISP_PORT=99999\n",
            "MISP_HOST=127.0.0.1\nMISP_PORT=0\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18141")

    def test_port_validation_decimal_and_bounded(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content, expected in (
                ("MISP_HOST=127.0.0.1\nMISP_PORT=0100000\n", "18141"),
                ("MISP_HOST=127.0.0.1\nMISP_PORT=08141\n", "8141"),
                ("MISP_HOST=127.0.0.1\nMISP_PORT=99999\n", "18141"),
                ("MISP_HOST=127.0.0.1\nMISP_PORT=0\n", "18141"),
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], expected)
        self.assertIn('[[ ! "$MISP_PORT" =~ ^[0-9]{1,5}$ ]]', self.installer)
        self.assertIn("MISP_PORT=$((10#$MISP_PORT))", self.installer)

    def test_wait_for_login_probe_urls_and_bounds(self) -> None:
        cases = (
            ("127.0.0.1", "18141", "http://127.0.0.1:18141/users/login", True),
            ("0.0.0.0", "18141", "http://127.0.0.1:18141/users/login", True),
            ("localhost", "18141", "http://127.0.0.1:18141/users/login", True),
            ("192.168.31.10", "18141", "192.168.31.10:18141/users/login", False),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "misp_env_value",
                    "misp_config_host",
                    "misp_config_port",
                    "misp_wait_for_login",
                )
            )
            for host, port, expected, is_loopback in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "misp.env"
                        env_file.write_text(f"MISP_HOST={host}\nMISP_PORT={port}\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nMISP_ENV_FILE="{env_file}"\n'
                            + f'MISP_PORT="{port}"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '200'; }\n"
                            + "misp_wait_for_login\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertIn("--proto", args)
                    if not is_loopback:
                        self.assertFalse(
                            any(arg.startswith("http://") for arg in args), args
                        )

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="misp"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_misp_host=", self.ct)
        self.assertIn("export var_misp_port=", self.ct)
        self.assertIn("export var_misp_base_url=", self.ct)

    def test_no_tap_pkg_banner_or_local_paths(self) -> None:
        home_path = re.compile(r"/(?:home|Users)/[A-Za-z0-9._-]+")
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
            self.assertIsNone(home_path.search(text), name)
            self.assertNotIn("file:///", text, name)

    def test_native_github_clone_and_composer_install(self) -> None:
        self.assertIn('MISP_REPO="MISP/MISP"', self.installer)
        self.assertIn("--recurse-submodules", self.installer)
        self.assertIn("setup_composer", self.installer)
        self.assertIn("composer.phar", self.installer)
        self.assertIn("misp_write_runtime_files", self.installer)
        self.assertIn("/usr/local/bin/misp", self.installer)

    def test_ct_update_stages_before_stop_and_rolls_back(self) -> None:
        self.assertIn('MISP_REPO="MISP/MISP"', self.ct)
        self.assertIn("misp_resolve_latest_version", self.ct)
        self.assertIn("--recurse-submodules", self.ct)
        update = _extract_function(self.ct, "update_script")
        self.assertLess(
            update.index("git clone"),
            update.index("systemctl stop misp"),
        )
        self.assertIn("misp_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("misp_wait_for_login"), 3)
        self.assertLess(
            update.index("if misp_wait_for_login; then"),
            update.index('>"$MISP_VERSION_FILE"'),
        )

    def test_postgresql16_core_helpers_schema_and_redis(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="misp"', self.installer)
        self.assertIn('PG_DB_USER="misp"', self.installer)
        self.assertIn('PG_DB_PASS="$misp_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$MISP_CREDS_FILE"', self.installer)
        self.assertIn("/root/misp-credentials.txt", self.installer)
        self.assertIn("POSTGRESQL.sql", self.installer)
        self.assertIn("redis-server", self.installer)
        self.assertIn("php-redis", self.installer)
        self.assertIn("php-pgsql", self.installer)
        self.assertIn("ON_ERROR_STOP=1", self.installer)
        self.assertIn("MISP_SETTING_MISP__background_jobs=false", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -hex 24", self.installer)
        self.assertIn('chmod 600 "$MISP_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$MISP_CREDS_FILE"', self.installer)
        self.assertIn(
            "Existing ${MISP_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        secret_vars = (
            "misp_db_password",
            "misp_admin_password",
            "misp_security_salt",
            "misp_admin_authkey",
            "PG_DB_PASS",
            "MISP_DB_PASSWORD",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)
        self.assertNotIn("echo $misp_admin_password", self.installer)
        self.assertNotIn("printf '%s\\n' \"$misp_admin_password\"", self.installer)
        self.assertIn(">/dev/null 2>&1", self.installer)

    def test_config_path_stable_outside_src(self) -> None:
        self.assertIn('MISP_ENV_FILE="/opt/misp/misp.env"', self.installer)
        self.assertIn('MISP_ENV_FILE="/opt/misp/misp.env"', self.ct)
        self.assertIn('MISP_HOME_DIR="/opt/misp/var/misp"', self.installer)
        self.assertIn('${MISP_SHARE_DIR}/POSTGRESQL.sql', self.installer)

    def test_admin_initialized_and_password_forced_change(self) -> None:
        self.assertIn("misp cake User init", self.installer)
        self.assertIn("misp cake User change_pw admin@admin.test", self.installer)
        self.assertIn("admin@admin.test", self.installer)
        self.assertIn("ADMIN_USERNAME=admin@admin.test", self.installer)
        self.assertIn("ADMIN_PASSWORD=", self.installer)
        self.assertIn("ADMIN_API_KEY=", self.installer)
        self.assertIn("openssl rand -hex 24", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${MISP_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/misp", self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("redis-server.service", self.installer)
        self.assertIn("systemctl enable -q misp", self.installer)
        self.assertIn("systemctl restart misp", self.installer)

    def test_bounded_login_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/users/login", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("misp_wait_for_login", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertNotIn('"http://${host}', text, name)

    def test_update_failure_rolls_back_and_migrates_before_restart(self) -> None:
        self.assertIn("misp_rollback_and_probe()", self.ct)
        self.assertIn("misp_with_env /usr/local/bin/misp migrate", self.ct)
        update = _extract_function(self.ct, "update_script")
        self.assertLess(
            update.index("misp_with_env /usr/local/bin/misp migrate"),
            update.index("systemctl restart misp"),
        )

    def test_admin_initialization_tracked_separately_from_env(self) -> None:
        self.assertIn("MISP_ADMIN_STATE_FILE", self.installer)
        self.assertIn("MISP_ADMIN_PASSWORD_FILE", self.installer)
        self.assertIn("MISP_ADMIN_AUTHKEY_FILE", self.installer)
        self.assertNotIn("misp_env_fresh", self.installer)
        self.assertIn('if [[ "$misp_admin_stage" != "complete" ]]', self.installer)
        self.assertIn("printf 'pending\\n' >\"$MISP_ADMIN_STATE_FILE\"", self.installer)
        self.assertIn(
            "printf 'user_initialized\\n' >\"$MISP_ADMIN_STATE_FILE\"",
            self.installer,
        )
        self.assertIn(
            "printf 'password_changed\\n' >\"$MISP_ADMIN_STATE_FILE\"",
            self.installer,
        )
        self.assertIn(
            "printf 'complete\\n' >\"$MISP_ADMIN_STATE_FILE\"", self.installer
        )

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "misp")
        self.assertEqual(self.meta["name"], "MISP")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18141)
        self.assertEqual(self.meta["config_path"], "/opt/misp/misp.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertIn(6, self.meta["categories"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/misp.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("admin@admin.test", notes)
        self.assertIn("/root/misp-credentials.txt", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("18141", notes)
        self.assertIn("PostgreSQL 16", notes)
        self.assertIn("Redis", notes)
        self.assertIn("background_jobs", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("AGPL-3.0-only", notes)


    def test_quoted_env_values_and_deployed_app_rollback(self) -> None:
        self.assertIn('val="${val:1:${#val}-2}"', self.ct)
        self.assertIn('val="${val:1:${#val}-2}"', self.installer)
        self.assertIn(".admin-password", self.installer)
        self.assertIn(".admin-authkey", self.installer)
        self.assertIn("app.bak", self.ct)
        update = _extract_function(self.ct, "update_script")
        self.assertLess(
            update.index("Backing up deployed"),
            update.index("systemctl stop misp"),
        )
        self.assertGreater(
            update.index("s|^MISP_VERSION="),
            update.index("if misp_wait_for_login; then"),
        )

if __name__ == "__main__":
    unittest.main()

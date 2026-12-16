#!/usr/bin/env python3
"""Regression tests for the farmOS LXC installer (issue #426).

Covers the contract the installer must keep:
  * the ct script's first three lines stay byte-identical to the template
    and NSAPP is pinned so ``variables()`` cannot derive a different slug,
  * installation consumes the homebrew-tap standalone ``farmos`` package
    through ``tap_pkg_install`` with an exact version pin (3.5.13, matching
    the formula/pkg registry) and the per-package ``farmos-latest`` release
    base, failing closed until the artifact is published,
  * PHP 8.3 FPM + nginx are provisioned (setup_php plus the bare php-fpm
    symlink the relocated launcher resolves from PATH) and PostgreSQL 16
    runs in the container via core setup_postgresql/setup_postgresql_db,
  * the PostgreSQL password and Drupal hash_salt are generated once into
    the mode-0600 env file and an existing env file is preserved; the
    settings.php reads secrets via getenv() and the one-time
    ``farmos drush site:install farm`` creates the admin account with a
    generated password stored only in the mode-0600 root credentials file,
  * the systemd service runs as the unprivileged farmos user, reads only
    FARMOS_ENV_FILE, and a bounded GET /user/login HTTP 200 probe gates
    install and update, with drush updatedb and rollback on failure,
  * host/port validation and env parsing helpers behave correctly.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "farmos-install.sh"
CT = REPO_ROOT / "ct" / "farmos.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "farmos.json"
ZTNET = REPO_ROOT / "ct" / "ztnet.sh"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith((f"{name}() {{", f"function {name}() {{"))
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class FarmosInstallerTests(unittest.TestCase):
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

    # --- behavioral: host / port validators --------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "farmos_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "127.0.0.1/32",
            "example.com",
            "host name",
            "1.2.3",
            "1.2.3.4.5",
            "::1",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if farmos_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = 'msg_error() { echo "$*" >&2; }\n' + _extract_function(
            self.installer, "farmos_port_valid"
        )
        valid = ["1", "80", "18130", "65535"]
        invalid = ["", "abc", "0", "65536", "18130x", "-1"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if farmos_port_valid TEST_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    # --- behavioral: env parsing + probe ------------------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "farmos_env_value",
                "farmos_env_host",
                "farmos_env_port",
                "farmos_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / "farmos.env"
            env.write_text(env_content)
            script = (
                helpers
                + f'\nFARMOS_ENV_FILE="{env}"\n'
                + 'printf "host=%s\\n" "$(farmos_env_host)"\n'
                + 'printf "port=%s\\n" "$(farmos_env_port)"\n'
                + 'printf "probe=%s\\n" "$(farmos_probe_host "$(farmos_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "FARMOS_HOST=127.0.0.1\nFARMOS_PORT=18130\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18130", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "FARMOS_HOST=0.0.0.0\nFARMOS_PORT=18131\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "18131")
                out = self._run_env_helpers(
                    source, "FARMOS_HOST=192.168.31.10\nFARMOS_PORT=18132\n"
                )
                self.assertEqual(out["probe"], "192.168.31.10")
                self.assertEqual(out["port"], "18132")

    def test_env_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "FARMOS_PORT=abc\n",
                "FARMOS_PORT=99999\n",
                "FARMOS_PORT=0\n",
                "FARMOS_HOST=not a host\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18130")
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_health_probe_bounded_and_uses_login_url(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "farmos_env_value",
                    "farmos_env_host",
                    "farmos_env_port",
                    "farmos_probe_host",
                    "farmos_wait_for_health",
                )
            )
            with tempfile.TemporaryDirectory() as tmp:
                env = Path(tmp) / "farmos.env"
                env.write_text("FARMOS_HOST=127.0.0.1\nFARMOS_PORT=18130\n")
                args_file = Path(tmp) / "curl_args"
                script = (
                    'msg_error() { echo "$*" >&2; }\n'
                    + helpers
                    + f'\nFARMOS_ENV_FILE="{env}"\n'
                    + f'curl() {{ printf \'%s\\n\' "$@" > "{args_file}"; printf "200"; }}\n'
                    + "farmos_wait_for_health\n"
                )
                result = self.run_bash(script)
                self.assertEqual(result.returncode, 0, result.stderr)
                args = args_file.read_text()
            with self.subTest(source=name):
                self.assertIn("http://127.0.0.1:18130/user/login", args)
                self.assertIn("--proto", args)
                self.assertIn("--max-time", args)
                self.assertIn("--connect-timeout", args)

    # --- structural: ct header / pairing ------------------------------

    def test_ct_first_three_lines_match_template(self) -> None:
        self.assertEqual(self.ct.splitlines()[:3], ZTNET.read_text().splitlines()[:3])

    def test_ct_pins_nsapp_and_exports_var_overrides(self) -> None:
        self.assertIn('NSAPP="farmos"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_farmos_host=", self.ct)
        self.assertIn("export var_farmos_port=", self.ct)
        self.assertIn('APP="farmOS"', self.ct)

    # --- structural: installer dependencies and tap package -----------

    def test_tap_install_pinned_and_fails_closed(self) -> None:
        self.assertIn('FARMOS_VERSION="${FARMOS_VERSION:-3.5.13}"', self.installer)
        self.assertIn(
            'tap_pkg_install farmos "$FARMOS_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("farmos-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=farmos", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )

    def test_php83_nginx_and_postgres16(self) -> None:
        self.assertIn('PHP_VERSION="8.3" PHP_FPM="YES" setup_php', self.installer)
        self.assertIn("apt-get install -y nginx", self.installer)
        self.assertIn('ln -sf "$PHP_FPM_BIN" /usr/local/bin/php-fpm', self.installer)
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="farmos"', self.installer)
        self.assertIn('PG_DB_USER="farmos"', self.installer)
        self.assertIn('PG_DB_PASS="$farmos_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$FARMOS_DB_CREDS_FILE"', self.installer)

    def test_secrets_generated_once_mode600_and_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -hex 16", self.installer)
        self.assertIn(
            'chmod 600 "$FARMOS_ENV_FILE" "$FARMOS_CREDS_FILE"', self.installer
        )
        self.assertIn('chmod 600 "$FARMOS_DB_CREDS_FILE"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        secret_vars = (
            "farmos_db_password",
            "farmos_hash_salt",
            "farmos_admin_password",
            "PG_DB_PASS",
        )
        for line in self.installer.splitlines():
            if re.search(r"\b(msg_info|msg_ok|msg_error|msg_warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_settings_php_uses_env_and_site_install_once(self) -> None:
        self.assertIn(
            'FARMOS_SETTINGS_PHP="${FARMOS_VAR_DIR}/sites/default/settings.php"',
            self.installer,
        )
        self.assertIn("getenv('FARMOS_DB_PASSWORD')", self.installer)
        self.assertIn("getenv('FARMOS_HASH_SALT')", self.installer)
        self.assertIn("drush site:install farm -y", self.installer)
        self.assertIn("--account-name=admin", self.installer)
        self.assertIn("--account-pass=", self.installer)
        self.assertIn("FARMOS_INSTALLED_MARKER", self.installer)
        self.assertIn('chmod 600 "$FARMOS_SETTINGS_PHP"', self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("User=farmos", self.installer)
        self.assertIn("Group=farmos", self.installer)
        self.assertIn("Environment=FARMOS_ENV_FILE=${FARMOS_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/farmos", self.installer)
        self.assertIn(
            "ln -sf /opt/farmos/current/bin/farmos /usr/local/bin/farmos",
            self.installer,
        )
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q farmos", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_login_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/user/login", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("farmos_wait_for_health", text, name)
            self.assertNotIn('"http://${host}', text, name)

    def test_update_pins_exact_version_and_orders_download_before_stop(self) -> None:
        self.assertIn("farmos-latest", self.ct)
        self.assertIn('local version="3.5.13"', self.ct)
        self.assertIn('tap_pkg_update farmos "$version"', self.ct)
        body = _extract_function(self.ct, "update_script")
        self.assertIn("current_before", body)
        self.assertIn("current_after", body)
        self.assertIn("Tap update failed before activation", body)
        self.assertIn("systemctl stop farmos", body)
        self.assertIn("farmos_run_updatedb", body)
        self.assertLess(
            body.index("tap_pkg_update farmos"), body.index("systemctl stop farmos")
        )
        self.assertGreaterEqual(body.count("farmos_wait_for_health"), 1)
        self.assertGreaterEqual(body.count("farmos_rollback_and_probe"), 3)

    def test_rollback_helper_restarts_and_probes(self) -> None:
        body = _extract_function(self.ct, "farmos_rollback_and_probe")
        self.assertIn("tap_pkg_rollback farmos", body)
        self.assertIn(
            "ln -sf /opt/farmos/current/bin/farmos /usr/local/bin/farmos", body
        )
        self.assertIn("systemctl restart farmos", body)
        self.assertIn("farmos_wait_for_health", body)

    def test_rollback_helper_behavior(self) -> None:
        fn = _extract_function(self.ct, "farmos_rollback_and_probe")
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "calls.log"
            script = (
                'msg_error() { printf \'msg_error %s\\n\' "$*" >> "$LOG"; }\n'
                'msg_ok() { printf \'msg_ok %s\\n\' "$*" >> "$LOG"; }\n'
                'tap_pkg_rollback() { printf \'rollback %s\\n\' "$*" >> "$LOG"; return 0; }\n'
                'ln() { printf \'ln %s\\n\' "$*" >> "$LOG"; }\n'
                'systemctl() { printf \'systemctl %s\\n\' "$*" >> "$LOG"; }\n'
                "farmos_wait_for_health() { printf 'probe\\n' >> \"$LOG\"; return 0; }\n"
                + fn
                + "\nfarmos_rollback_and_probe\n"
            )
            proc = subprocess.run(
                ["bash", "-c", script],
                env={"LOG": str(log), "PATH": "/usr/bin:/bin"},
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = log.read_text().splitlines()
        self.assertEqual(lines[0], "rollback farmos")
        self.assertIn(
            "ln -sf /opt/farmos/current/bin/farmos /usr/local/bin/farmos", lines[1]
        )
        self.assertEqual(lines[2], "systemctl restart farmos")
        self.assertEqual(lines[3], "probe")
        self.assertIn("Rolled back to the previous", lines[4])

    def test_rollback_failure_behavior(self) -> None:
        fn = _extract_function(self.ct, "farmos_rollback_and_probe")
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "calls.log"
            script = (
                'msg_error() { printf \'msg_error %s\\n\' "$*" >> "$LOG"; }\n'
                'msg_ok() { printf \'msg_ok %s\\n\' "$*" >> "$LOG"; }\n'
                'tap_pkg_rollback() { printf \'rollback %s\\n\' "$*" >> "$LOG"; return 1; }\n'
                'ln() { printf \'ln %s\\n\' "$*" >> "$LOG"; }\n'
                'systemctl() { printf \'systemctl %s\\n\' "$*" >> "$LOG"; }\n'
                "farmos_wait_for_health() { printf 'probe\\n' >> \"$LOG\"; return 0; }\n"
                + fn
                + "\nfarmos_rollback_and_probe\n"
            )
            proc = subprocess.run(
                ["bash", "-c", script],
                env={"LOG": str(log), "PATH": "/usr/bin:/bin"},
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = log.read_text().splitlines()
        self.assertEqual(lines[0], "rollback farmos")
        self.assertTrue(lines[1].startswith("msg_error Rollback failed"))
        self.assertNotIn("systemctl restart farmos", lines)
        self.assertNotIn("probe", lines)

    def test_updatedb_runs_as_service_user_through_launcher(self) -> None:
        body = _extract_function(self.ct, "farmos_run_updatedb")
        self.assertIn("runuser -u farmos --", body)
        self.assertIn('FARMOS_ENV_FILE="$FARMOS_ENV_FILE"', body)
        self.assertIn("/usr/local/bin/farmos drush updatedb -y", body)

    def test_no_machine_local_paths_or_wait_n(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)
            self.assertNotIn("wait -n", text, name)
            self.assertNotIn("agent:ready", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "farmos")
        self.assertEqual(self.meta["name"], "farmOS")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18130)
        self.assertEqual(self.meta["config_path"], "/opt/farmos/farmos.env")
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["categories"], [25])
        self.assertEqual(self.meta["default_credentials"]["username"], "admin")
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/farmos.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for expected in (
            "PostgreSQL 16",
            "drush site:install farm",
            "drush updatedb",
            "farmos-latest",
            "0600",
            "127.0.0.1:18130",
            "plain HTTP",
            "TLS reverse proxy",
            "GEOS",
            "farmos-credentials.txt",
        ):
            self.assertIn(expected, notes)


if __name__ == "__main__":
    unittest.main()

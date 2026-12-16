#!/usr/bin/env python3
"""Regression tests for the WYGIWYH LXC installer (issue #466).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so variables() cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    tap_pkg_install wygiwyh with a pin variable (default 0.28.0) and
    the per-package wygiwyh-latest release base, failing closed until
    the artifact is published,
  * CPython 3.14 is provisioned via setup_uv and PostgreSQL 16 via the
    core helpers with a generated wygiwyh database/user password stored
    only in mode-0600 files and never printed; an existing env file is
    preserved, never regenerated over,
  * the env file and operator credentials copy are written mode 0600
    with the generated admin account, and the credentials copy is
    recoverable from a preserved env file without printing values,
  * install and update gate on a bounded GET /login/ probe and the
    update rolls back when restart or the probe fails,
  * host/port validation accepts loopback/wildcard/localhost/IPv4 only
    and the service binds loopback 127.0.0.1:18116 by default.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "wygiwyh-install.sh"
CT = REPO_ROOT / "ct" / "wygiwyh.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "wygiwyh.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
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
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- behavioral: host / port validators ---------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "wygiwyh_host_valid")
        valid = ["127.0.0.1", "0.0.0.0", "localhost", "192.168.31.10", "10.0.0.1"]
        invalid = [
            "example.com",
            "https://127.0.0.1",
            "127.0.0.1/path",
            "127.0.0.256",
            "999.0.0.1",
            "127.0.0",
            "1.2.3.4.5",
            "host name",
            "::1",
            "",
        ]
        script = (
            fn
            + "\nwhile IFS= read -r h; do\n"
            + '  if wygiwyh_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            + "done <<'HOSTS'\n"
            + "\n".join(valid + invalid)
            + "\nHOSTS\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "wygiwyh_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + fn
            + "\n"
            + "\n".join(
                f'if wygiwyh_port_valid TEST "{port}"; then echo "OK {port}"; else echo "BAD {port}"; fi'
                for port in ["1", "18116", "65535", "0", "65536", "abc", ""]
            )
            + "\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in ("1", "18116", "65535"):
            self.assertIn(f"OK {port}", lines)
        for port in ("0", "65536", "abc", ""):
            self.assertIn(f"BAD {port}", lines)
        self.assertIn("Invalid TEST value", proc.stderr)
        self.assertIn("out of range", proc.stderr)

    # --- behavioral: env parsing + probe host (installer & ct) --------

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "wygiwyh_env_value",
                "wygiwyh_env_host",
                "wygiwyh_env_port",
                "wygiwyh_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "wygiwyh.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nWYGIWYH_ENV_FILE="{env_file}"\n'
                + 'WYGIWYH_DEFAULT_HOST="127.0.0.1"\n'
                + 'WYGIWYH_DEFAULT_PORT="18116"\n'
                + 'printf "host=%s\\n" "$(wygiwyh_env_host)"\n'
                + 'printf "port=%s\\n" "$(wygiwyh_env_port)"\n'
                + 'printf "probe=%s\\n" "$(wygiwyh_probe_host "$(wygiwyh_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_defaults(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "WYGIWYH_HOST=127.0.0.1\nWYGIWYH_PORT=18116\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18116", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_lan_and_malformed(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source, "WYGIWYH_HOST=0.0.0.0\nWYGIWYH_PORT=18117\n"
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "18117")
                out = self._run_config_helpers(
                    source, "WYGIWYH_HOST=192.168.31.10\nWYGIWYH_PORT=443\n"
                )
                self.assertEqual(out["probe"], "192.168.31.10")
                for content in (
                    "WYGIWYH_HOST=bad host\nWYGIWYH_PORT=abc\n",
                    "WYGIWYH_PORT=99999\n",
                    "WYGIWYH_PORT=0\n",
                    "",
                ):
                    with self.subTest(content=content):
                        out = self._run_config_helpers(source, content)
                        self.assertEqual(out["host"], "127.0.0.1")
                        self.assertEqual(out["port"], "18116")

    # --- behavioral: bounded health probe -----------------------------

    def _run_health(self, source: str, curl_body: str, env_content: str) -> tuple:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "wygiwyh_env_value",
                "wygiwyh_env_host",
                "wygiwyh_env_port",
                "wygiwyh_probe_host",
                "wygiwyh_health_once",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "wygiwyh.env"
            env_file.write_text(env_content)
            args_file = Path(tmp) / "curl_args"
            script = (
                helpers
                + f'\nWYGIWYH_ENV_FILE="{env_file}"\n'
                + 'WYGIWYH_DEFAULT_HOST="127.0.0.1"\n'
                + 'WYGIWYH_DEFAULT_PORT="18116"\n'
                + f'curl_args_file="{args_file}"\n'
                + "curl() {\n"
                + '  printf \'%s\\n\' "$@" >> "$curl_args_file"\n'
                + f"  {curl_body}\n"
                + "}\n"
                + 'probe_host="$(wygiwyh_probe_host "$(wygiwyh_env_host)")"\n'
                + 'probe_url="http://${probe_host}:$(wygiwyh_env_port)/login/"\n'
                + 'if wygiwyh_health_once "$probe_url"; then echo "HEALTH_OK"; else echo "HEALTH_BAD"; fi\n'
            )
            result = self.run_bash(script)
            args = args_file.read_text().splitlines() if args_file.exists() else []
        return result, args

    def test_health_probe_checks_status_and_wygiwyh_marker(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                env_content = "WYGIWYH_HOST=0.0.0.0\nWYGIWYH_PORT=18116\n"
                result, args = self._run_health(
                    source,
                    "printf '<html><title>Login :: WYGIWYH</title></html>\\n200'",
                    env_content,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("HEALTH_OK", result.stdout)
                self.assertIn("http://127.0.0.1:18116/login/", args)
                self.assertIn("--proto", args)
                self.assertIn("=http", args)
                self.assertIn("--proto-redir", args)
                self.assertIn("--connect-timeout", args)
                self.assertIn("--max-time", args)

                result, _ = self._run_health(
                    source,
                    "printf '<html><title>Login :: WYGIWYH</title></html>\\n500'",
                    env_content,
                )
                self.assertIn("HEALTH_BAD", result.stdout)
                result, _ = self._run_health(
                    source,
                    "printf '<html><title>Other app</title></html>\\n200'",
                    env_content,
                )
                self.assertIn("HEALTH_BAD", result.stdout)

    def test_wait_for_health_uses_loopback_and_succeeds(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "wygiwyh_env_value",
                    "wygiwyh_env_host",
                    "wygiwyh_env_port",
                    "wygiwyh_probe_host",
                    "wygiwyh_health_once",
                    "wygiwyh_wait_for_health",
                )
            )
            with tempfile.TemporaryDirectory() as tmp:
                env_file = Path(tmp) / "wygiwyh.env"
                env_file.write_text("WYGIWYH_HOST=0.0.0.0\nWYGIWYH_PORT=18116\n")
                args_file = Path(tmp) / "args"
                script = (
                    helpers
                    + f'\nWYGIWYH_ENV_FILE="{env_file}"\n'
                    + 'WYGIWYH_DEFAULT_HOST="127.0.0.1"\n'
                    + 'WYGIWYH_DEFAULT_PORT="18116"\n'
                    + "curl() {\n"
                    + '  printf \'%s\\n\' "$@" >> "'
                    + str(args_file)
                    + '"\n'
                    + "  printf '<title>Login :: WYGIWYH</title>\\n200'\n"
                    + "}\n"
                    + "wygiwyh_wait_for_health && echo WAIT_OK\n"
                )
                result = self.run_bash(script)
                curl_args = (
                    args_file.read_text().splitlines() if args_file.exists() else []
                )
            with self.subTest(source=name):
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("WAIT_OK", result.stdout)
                self.assertIn("http://127.0.0.1:18116/login/", curl_args)

    # --- behavioral: env/credentials file writing ---------------------

    def _run_writers(
        self,
        env_content: str = "",
        pre_creds: str = "",
        public_url: str = "https://finance.example.com",
    ) -> tuple[str, str, int, int, str]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "wygiwyh_env_value",
                "wygiwyh_write_env_file",
                "wygiwyh_write_creds_file",
                "wygiwyh_seed_creds_from_env",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "wygiwyh.env"
            creds_file = Path(tmp) / "wygiwyh-credentials.txt"
            if env_content:
                env_file.write_text(env_content)
                env_file.chmod(0o600)
            if pre_creds:
                creds_file.write_text(pre_creds)
                creds_file.chmod(0o600)
            script = (
                "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                + helpers
                + f'\nWYGIWYH_ENV_FILE="{env_file}"\n'
                + f'WYGIWYH_CREDS_FILE="{creds_file}"\n'
                + 'WYGIWYH_HOST="127.0.0.1"\n'
                + 'WYGIWYH_PORT="18116"\n'
                + f'WYGIWYH_VAR_DIR="/opt/wygiwyh/var/wygiwyh"\n'
                + 'if [[ -z "$WYGIWYH_PREEXISTING_ENV" ]]; then\n'
                + f'  out="$(wygiwyh_write_env_file "secretkey123" "dbpass456" "adminpass789" "{public_url}")"\n'
                + '  printf "WRITE_OUT=%s\\n" "$out"\n'
                + "fi\n"
                + 'if [[ ! -s "$WYGIWYH_CREDS_FILE" ]]; then\n'
                + '  ( umask 077; : >"$WYGIWYH_CREDS_FILE" )\n'
                + "  wygiwyh_seed_creds_from_env && echo SEEDED_FROM_ENV || echo SEED_FAILED\n"
                + "fi\n"
                + 'printf "ENV_MODE=%s\\n" "$(stat -c %a "$WYGIWYH_ENV_FILE")"\n'
                + 'printf "CREDS_MODE=%s\\n" "$(stat -c %a "$WYGIWYH_CREDS_FILE")"\n'
                + 'cat "$WYGIWYH_ENV_FILE"\n'
                + "printf '%s\\n' '---CREDS---'\n"
                + 'cat "$WYGIWYH_CREDS_FILE"\n'
            )
            env = dict(os.environ)
            env.pop("WYGIWYH_PREEXISTING_ENV", None)
            if env_content:
                env["WYGIWYH_PREEXISTING_ENV"] = "1"
            result = subprocess.run(
                ["bash", "-c", script],
                capture_output=True,
                text=True,
                timeout=60,
                env=env,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            return (
                result.stdout,
                result.stderr,
                int(re.search(r"ENV_MODE=(\d+)", result.stdout).group(1)),
                int(re.search(r"CREDS_MODE=(\d+)", result.stdout).group(1)),
                result.stdout,
            )

    def test_env_and_creds_written_mode_600_with_https_flag(self) -> None:
        out, err, env_mode, creds_mode, _ = self._run_writers()
        self.assertEqual(env_mode, 600)
        self.assertEqual(creds_mode, 600)
        self.assertIn("WRITE_OUT=\n", out)
        self.assertIn("SECRET_KEY=secretkey123", out)
        self.assertIn("SQL_DATABASE=wygiwyh", out)
        self.assertIn("SQL_USER=wygiwyh", out)
        self.assertIn("SQL_PASSWORD=dbpass456", out)
        self.assertIn("SQL_HOST=127.0.0.1", out)
        self.assertIn("SQL_PORT=5432", out)
        self.assertIn("WYGIWYH_HOST=127.0.0.1", out)
        self.assertIn("WYGIWYH_PORT=18116", out)
        self.assertIn("WYGIWYH_VAR=/opt/wygiwyh/var/wygiwyh", out)
        self.assertIn("URL=https://finance.example.com", out)
        self.assertIn("HTTPS_ENABLED=true", out)
        self.assertIn("ADMIN_EMAIL=admin@wygiwyh.local", out)
        self.assertIn("ADMIN_PASSWORD=adminpass789", out)
        creds_part = out.split("---CREDS---", 1)[1]
        self.assertIn("ADMIN_EMAIL=admin@wygiwyh.local", creds_part)
        self.assertIn("ADMIN_PASSWORD=adminpass789", creds_part)
        self.assertIn("SQL_PASSWORD=dbpass456", creds_part)
        self.assertIn("SECRET_KEY=secretkey123", creds_part)
        self.assertEqual(err, "")

    def test_loopback_url_sets_https_false(self) -> None:
        out, _, _, _, _ = self._run_writers(public_url="http://127.0.0.1:18116")
        self.assertIn("URL=http://127.0.0.1:18116", out)
        self.assertIn("HTTPS_ENABLED=false", out)

    def test_creds_copy_appends_and_recovers_from_preserved_env(self) -> None:
        out, err, env_mode, creds_mode, _ = self._run_writers(
            env_content=(
                "SECRET_KEY=preserved-secret\n"
                "SQL_PASSWORD=preserved-db\n"
                "ADMIN_PASSWORD=preserved-admin\n"
                "URL=https://finance.example.com\n"
                "WYGIWYH_HOST=127.0.0.1\n"
                "WYGIWYH_PORT=18116\n"
            )
        )
        self.assertEqual(env_mode, 600)
        self.assertEqual(creds_mode, 600)
        self.assertIn("SEEDED_FROM_ENV", out)
        creds_part = out.split("---CREDS---", 1)[1]
        self.assertIn("ADMIN_PASSWORD=preserved-admin", creds_part)
        self.assertIn("SQL_PASSWORD=preserved-db", creds_part)
        self.assertIn("SECRET_KEY=preserved-secret", creds_part)
        self.assertEqual(err, "")

    def test_creds_recovery_fails_closed_on_missing_key(self) -> None:
        out, err, _, _, _ = self._run_writers(
            env_content="SECRET_KEY=only-secret\nWYGIWYH_HOST=127.0.0.1\n"
        )
        self.assertIn("SEED_FAILED", out)
        self.assertIn("is missing SECRET_KEY, SQL_PASSWORD", err)
        self.assertNotIn("only-secret", err)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_overrides(self) -> None:
        self.assertIn('NSAPP="wygiwyh"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_wygiwyh_host=", self.ct)
        self.assertIn("export var_wygiwyh_port=", self.ct)
        self.assertIn("export var_wygiwyh_url=", self.ct)
        self.assertIn('APP="WYGIWYH"', self.ct)

    def test_no_agent_ready_or_banner_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_no_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('WYGIWYH_VERSION="${WYGIWYH_VERSION:-0.28.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install wygiwyh "$WYGIWYH_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("wygiwyh-latest", self.installer)
        self.assertIn("TAP_RELEASE_BASE", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=wygiwyh", self.installer)
        self.assertIn(
            "CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)",
            self.installer,
        )

    def test_ct_update_uses_per_package_latest_base_and_pin(self) -> None:
        self.assertIn("wygiwyh-latest", self.ct)
        self.assertIn('local version="0.28.0"', self.ct)
        self.assertIn('tap_pkg_update wygiwyh "$version"', self.ct)
        self.assertIn("python3.14", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("wygiwyh_rollback_and_probe", self.ct)
        self.assertGreaterEqual(self.ct.count("wygiwyh_wait_for_health"), 3)

    def test_cpython314_and_postgresql16_core_helpers(self) -> None:
        self.assertIn('PYTHON_VERSION="3.14" setup_uv', self.installer)
        self.assertIn("uv python find 3.14", self.installer)
        self.assertIn(
            'ln -sf "$wygiwyh_python_bin" /usr/local/bin/python3.14', self.installer
        )
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="wygiwyh" PG_DB_USER="wygiwyh"', self.installer)
        self.assertIn('PG_DB_PASS="$wygiwyh_db_password"', self.installer)
        self.assertIn(
            'PG_DB_CREDS_FILE="$WYGIWYH_CREDS_FILE" setup_postgresql_db', self.installer
        )
        self.assertIn("/root/wygiwyh-credentials.txt", self.installer)
        self.assertIn("libpq5", self.installer)
        self.assertIn("zstd", self.installer)

    def test_launcher_python_path_checked_after_install(self) -> None:
        self.assertIn("wygiwyh_launcher_python", self.installer)
        self.assertIn("WYGIWYH_PYTHON", self.installer)
        self.assertIn(
            "the standalone package is not relocated for this host", self.installer
        )
        self.assertIn("not on PATH", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -hex 16", self.installer)
        self.assertIn('chmod 600 "$WYGIWYH_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$WYGIWYH_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("preserved; secrets not regenerated", self.installer)
        self.assertRegex(
            self.installer,
            r'if \[\[ -s "\$WYGIWYH_ENV_FILE" \]\]; then',
        )
        secret_vars = (
            "wygiwyh_secret_key",
            "wygiwyh_db_password",
            "wygiwyh_admin_password",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)
        self.assertNotIn('echo "$wygiwyh_secret_key', self.installer)
        self.assertNotIn('echo "$wygiwyh_db_password', self.installer)
        self.assertNotIn('echo "$wygiwyh_admin_password', self.installer)

    def test_env_file_stable_and_has_required_settings(self) -> None:
        self.assertIn(
            'readonly WYGIWYH_ENV_FILE="/opt/wygiwyh/wygiwyh.env"', self.installer
        )
        self.assertIn('readonly WYGIWYH_ENV_FILE="/opt/wygiwyh/wygiwyh.env"', self.ct)
        self.assertIn('readonly WYGIWYH_APP_DIR="/opt/wygiwyh"', self.installer)
        self.assertIn(
            'readonly WYGIWYH_VAR_DIR="/opt/wygiwyh/var/wygiwyh"', self.installer
        )
        for key in (
            "SECRET_KEY=",
            "SQL_DATABASE=wygiwyh",
            "SQL_USER=wygiwyh",
            "SQL_PASSWORD=",
            "SQL_HOST=127.0.0.1",
            "SQL_PORT=5432",
            "WYGIWYH_HOST=",
            "WYGIWYH_PORT=",
            "WYGIWYH_VAR=",
            "URL=",
            "DJANGO_ALLOWED_HOSTS=localhost 127.0.0.1",
            "HTTPS_ENABLED=",
            "ADMIN_EMAIL=admin@wygiwyh.local",
            "ADMIN_PASSWORD=",
        ):
            self.assertIn(f"printf '{key}", self.installer)
        self.assertIn("wygiwyh_seed_creds_from_env", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${WYGIWYH_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/wygiwyh", self.installer)
        self.assertIn(
            "ln -sf /opt/wygiwyh/current/bin/wygiwyh /usr/local/bin/wygiwyh",
            self.installer,
        )
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q wygiwyh", self.installer)
        self.assertIn("systemctl restart wygiwyh", self.installer)
        self.assertIn("UMask=0077", self.installer)

    def test_bounded_login_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/login/", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("wygiwyh_wait_for_health", text, name)
            self.assertIn("wygiwyh_health_once", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertNotIn('"http://${host}', text, name)

    def test_footer_scheme_less_and_honest(self) -> None:
        self.assertNotIn("http://${IP}", self.ct)
        self.assertIn("${IP}:18116", self.ct)
        self.assertIn("AGPL-3.0-only", self.ct)
        self.assertIn("wygiwyh-credentials.txt", self.ct)
        self.assertIn("wygiwyh-latest", self.ct)
        self.assertIn("plain HTTP", self.ct)
        self.assertIn("TLS reverse proxy", self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "wygiwyh")
        self.assertEqual(self.meta["name"], "WYGIWYH")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18116)
        self.assertEqual(self.meta["config_path"], "/opt/wygiwyh/wygiwyh.env")
        self.assertEqual(self.meta["categories"], [23])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(
            self.meta["documentation"], "https://github.com/eitchtee/WYGIWYH"
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/wygiwyh.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("admin@wygiwyh.local", notes)
        self.assertIn("/root/wygiwyh-credentials.txt", notes)
        self.assertIn("PostgreSQL 16", notes)
        self.assertIn("CPython 3.14", notes)
        self.assertIn("127.0.0.1:18116", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("HTTPS_ENABLED=true", notes)
        self.assertIn("0.28.0", notes)
        self.assertIn("wygiwyh-latest", notes)
        self.assertIn("fail closed", notes)
        self.assertIn("AGPL-3.0-only", notes)
        self.assertIn("/opt/wygiwyh/var/wygiwyh", notes)


if __name__ == "__main__":
    unittest.main()

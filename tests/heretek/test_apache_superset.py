#!/usr/bin/env python3
"""Regression tests for the Apache Superset LXC installer (issue #436).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install apache-superset`` with a pinned exact version
    (default 6.1.0, matching Formula/apache-superset.rb and
    pkg/packages.json) and the per-package release base, failing closed
    until the artifact is published,
  * CPython 3.12 is provisioned via setup_uv (the packaged wheels are
    cp312 builds), PostgreSQL 17 is provisioned through the core
    helpers with a generated ``superset`` database/user password stored
    only in mode-0600 files, Redis is installed from apt, and secrets
    are never printed,
  * the editable Python config at
    /opt/apache-superset/var/apache-superset/superset_config.py is
    seeded from the packaged sample only if absent (placeholder
    SECRET_KEY / database password patched, mode 0600), the service env
    file at /opt/apache-superset/apache-superset.env is likewise
    preserved across reinstalls, and existing files are never
    regenerated over,
  * install and update gate on a bounded loopback GET /health probe
    and the update rolls back when migration, init, restart, or probe
    fails,
  * host/port validation accepts only loopback/wildcard/localhost or
    valid dotted-quad IPv4 addresses and ports 1-65535.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "apache-superset-install.sh"
CT = REPO_ROOT / "ct" / "apache-superset.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "apache-superset.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose bodies contain nested blocks and template strings intact.
    """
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


class ApacheSupersetInstallerTests(unittest.TestCase):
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
        fn = _extract_function(self.installer, "apache_superset_host_valid")
        valid = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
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
            '  if apache_superset_host_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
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
            if host == "":
                continue
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "apache_superset_port_valid")
        valid = ["1", "18126", "65535"]
        invalid = ["0", "65536", "-1", "abc", "18126x", " 18126"]
        script = (
            "msg_error() { :; }\n"
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if apache_superset_port_valid TEST "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
                "done\n"
            )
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

    # --- behavioral: env parsing + probe host (installer & ct) --------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "apache_superset_env_value",
                "apache_superset_env_host",
                "apache_superset_env_port",
                "apache_superset_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "apache-superset.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nAPACHE_SUPERSET_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(apache_superset_env_host)"\n'
                + 'printf "port=%s\\n" "$(apache_superset_env_port)"\n'
                + 'printf "probe=%s\\n" "$(apache_superset_probe_host "$(apache_superset_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_loopback_wildcard_and_lan(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=127.0.0.1\nSUPERSET_PORT=18126\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18126", "probe": "127.0.0.1"}
                )
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=0.0.0.0\nSUPERSET_PORT=18000\n",
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["port"], "18000")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=192.168.31.10\nSUPERSET_PORT=18126\n",
                )
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "SUPERSET_BIND_ADDRESS=bad host\nSUPERSET_PORT=99999\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18126", "probe": "127.0.0.1"}
                )
                out = self._run_env_helpers(source, "")
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18126", "probe": "127.0.0.1"}
                )

    # --- behavioral: bounded /health probe ----------------------------

    def test_health_probe_is_bounded_and_checks_200_ok(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, fn)
                    for fn in (
                        "apache_superset_env_value",
                        "apache_superset_env_host",
                        "apache_superset_env_port",
                        "apache_superset_probe_host",
                        "apache_superset_health_once",
                        "apache_superset_wait_for_health",
                    )
                )
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "env"
                    env_file.write_text(
                        "SUPERSET_BIND_ADDRESS=127.0.0.1\nSUPERSET_PORT=18126\n",
                        encoding="utf-8",
                    )
                    args_file = Path(tmp) / "curl_args"
                    script = (
                        helpers
                        + f'\nAPACHE_SUPERSET_ENV_FILE="{env_file}"\n'
                        + f'curl_args_file="{args_file}"\n'
                        + 'curl() { printf "%s\\n" "$@" >>"$curl_args_file"; printf "OK\\n200"; }\n'
                        + "apache_superset_wait_for_health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    args = args_file.read_text().splitlines()
                self.assertIn("http://127.0.0.1:18126/health", args)
                self.assertIn("--proto", args)
                self.assertIn("=http", args)
                self.assertIn("--connect-timeout", args)
                self.assertIn("2", args)
                self.assertIn("--max-time", args)
                self.assertIn("5", args)
                self.assertIn("--max-time", args)

    def test_health_once_rejects_non_200_or_non_ok(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = _extract_function(source, "apache_superset_health_once")
                for payload, expected in (
                    ("OK\\n200", 0),
                    ("ERR\\n500", 1),
                    ("nope\\n200", 1),
                ):
                    script = (
                        helpers
                        + '\ncurl() { printf "%b" "'
                        + payload
                        + '"; }\n'
                        + "apache_superset_health_once http://127.0.0.1:18126/health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, expected, result.stderr)

    # --- behavioral: config / env seeding & preservation --------------

    _SAMPLE_CONFIG = (
        'SECRET_KEY = "CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET"\n'
        "SQLALCHEMY_DATABASE_URI = (\n"
        '    "postgresql+psycopg2://superset:CHANGE_ME@127.0.0.1:5432/superset"\n'
        ")\n"
        "CACHE_CONFIG = {}\n"
    )

    def test_seed_config_patches_placeholders_mode600_and_preserves_existing(
        self,
    ) -> None:
        fn = _extract_function(self.installer, "apache_superset_seed_config")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sample = root / "sample.py"
            sample.write_text(self._SAMPLE_CONFIG, encoding="utf-8")
            dest = root / "var" / "superset_config.py"
            script = (
                fn
                + f'\napache_superset_seed_config "{sample}" "{dest}" "test-secret-key" "test-db-pass"\n'
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            content = dest.read_text(encoding="utf-8")
            self.assertIn('SECRET_KEY = "test-secret-key"', content)
            self.assertIn(
                "postgresql+psycopg2://superset:test-db-pass@127.0.0.1:5432/superset",
                content,
            )
            self.assertNotIn("CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET", content)
            self.assertNotIn("CHANGE_ME@127.0.0.1:5432/superset", content)
            self.assertIn("CACHE_CONFIG = {}", content)
            self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o600)

            # Existing config is preserved (return 2) and secrets are not
            # regenerated over it, even when different values are passed.
            second = self.run_bash(
                fn
                + f'\napache_superset_seed_config "{sample}" "{dest}" "new-secret" "new-pass"\n'
            )
            self.assertEqual(second.returncode, 2, second.stderr)
            preserved = dest.read_text(encoding="utf-8")
            self.assertIn('SECRET_KEY = "test-secret-key"', preserved)
            self.assertNotIn("new-secret", preserved)
            self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o600)

    def test_seed_config_fails_on_missing_sample_or_surviving_placeholder(self) -> None:
        fn = _extract_function(self.installer, "apache_superset_seed_config")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dest = root / "var" / "config.py"
            missing = root / "missing.py"
            script = (
                fn + f'\napache_superset_seed_config "{missing}" "{dest}" "s" "p"\n'
            )
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(dest.exists())

            bad_sample = root / "bad.py"
            bad_sample.write_text(
                'SECRET_KEY="CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET"\n',
                encoding="utf-8",
            )
            script = (
                fn + f'\napache_superset_seed_config "{bad_sample}" "{dest}" "s" "p"\n'
            )
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET", dest.read_text())

    def test_seed_env_file_mode600_and_preserves_existing(self) -> None:
        fn = _extract_function(self.installer, "apache_superset_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_file = root / "apache-superset.env"
            script = (
                fn
                + f'\napache_superset_seed_env_file "{env_file}" "/opt/apache-superset/var/apache-superset" "/opt/apache-superset/var/apache-superset/superset_config.py" "127.0.0.1" "18126"\n'
            )
            first = self.run_bash(script)
            self.assertEqual(first.returncode, 0, first.stderr)
            content = env_file.read_text(encoding="utf-8")
            self.assertIn(
                "SUPERSET_VAR=/opt/apache-superset/var/apache-superset", content
            )
            self.assertIn(
                "SUPERSET_HOME=/opt/apache-superset/var/apache-superset", content
            )
            self.assertIn(
                "SUPERSET_CONFIG_PATH=/opt/apache-superset/var/apache-superset/superset_config.py",
                content,
            )
            self.assertIn("SUPERSET_BIND_ADDRESS=127.0.0.1", content)
            self.assertIn("SUPERSET_PORT=18126", content)
            self.assertIn("SUPERSET_ENV=production", content)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

            env_file.chmod(0o644)
            second = self.run_bash(
                fn
                + f'\napache_superset_seed_env_file "{env_file}" "/other/var" "/other/config.py" "0.0.0.0" "19999"\n'
            )
            self.assertEqual(second.returncode, 2, second.stderr)
            preserved = env_file.read_text(encoding="utf-8")
            self.assertIn("SUPERSET_BIND_ADDRESS=127.0.0.1", preserved)
            self.assertIn("SUPERSET_PORT=18126", preserved)
            self.assertNotIn("0.0.0.0", preserved)
            self.assertNotIn("19999", preserved)
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('APP="Apache Superset"', self.ct)
        self.assertIn('NSAPP="apache-superset"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_apache_superset_host=", self.ct)
        self.assertIn("export var_apache_superset_port=", self.ct)
        self.assertIn('var_cpu="${var_cpu:-4}"', self.ct)
        self.assertIn('var_ram="${var_ram:-4096}"', self.ct)
        self.assertIn('var_disk="${var_disk:-20}"', self.ct)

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

    def test_installer_community_contract_and_dependencies(self) -> None:
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        for cmd in (
            "color",
            "verb_ip6",
            "catch_errors",
            "setting_up_container",
            "network_check",
            "update_os",
        ):
            self.assertIn(cmd, self.installer)
        deps = self.installer.split("apt install -y")[1].split("msg_ok")[0]
        for pkg in ("ca-certificates", "curl", "jq", "openssl", "redis-server", "zstd"):
            self.assertIn(pkg, deps)

    def test_tap_install_with_exact_pin_and_release_base(self) -> None:
        self.assertIn(
            'APACHE_SUPERSET_VERSION="${APACHE_SUPERSET_VERSION:-6.1.0}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install apache-superset "$APACHE_SUPERSET_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("apache-superset-latest", self.installer)
        self.assertIn("apache-superset-latest", self.ct)
        self.assertIn("tap_pkg_update apache-superset", self.ct)
        self.assertIn('local version="6.1.0"', self.ct)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=apache-superset", self.installer)
        # "latest" is rejected for the exact version pin.
        self.assertIn('"$APACHE_SUPERSET_VERSION" == "latest"', self.installer)
        self.assertIn("releases-shaped manifest", self.ct)

    def test_cpython312_postgres17_redis_and_core_helpers(self) -> None:
        self.assertIn('PYTHON_VERSION="3.12" setup_uv', self.installer)
        self.assertIn("python3.12", self.installer)
        self.assertIn("command -v python3.12", self.ct)
        self.assertIn('PG_VERSION="17" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="superset"', self.installer)
        self.assertIn('PG_DB_USER="superset"', self.installer)
        self.assertIn('PG_DB_PASS="$apache_superset_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$APACHE_SUPERSET_CREDS_FILE"', self.installer)
        self.assertIn("/root/apache-superset-credentials.txt", self.installer)
        self.assertIn("systemctl enable -q --now redis-server", self.installer)
        self.assertIn("systemctl enable -q apache-superset", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -base64 42", self.installer)
        self.assertIn("openssl rand -hex 16", self.installer)
        for path_var in (
            "APACHE_SUPERSET_CONFIG_FILE",
            "APACHE_SUPERSET_ENV_FILE",
            "APACHE_SUPERSET_CREDS_FILE",
        ):
            self.assertIn(f'chmod 600 "${path_var}"', self.installer)
            self.assertNotIn(f"chmod 600 ${path_var}", self.installer)
        # Existing config/env preserved, secrets never regenerated over.
        for message in (
            "Existing ${APACHE_SUPERSET_CONFIG_FILE} preserved; secrets not regenerated",
            "Existing ${APACHE_SUPERSET_ENV_FILE} preserved; bind/port and service environment not rewritten",
        ):
            self.assertIn(message, self.installer)
        # No msg_* line may interpolate a secret value.
        secret_vars = (
            "apache_superset_db_password",
            "apache_superset_secret_key",
            "apache_superset_admin_password",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)
        # Secrets live only in mode-0600 files, never the systemd unit.
        unit = self.installer.split(
            "cat <<EOF >/etc/systemd/system/apache-superset.service"
        )[1]
        unit = unit.split("\nEOF", 1)[0]
        self.assertIn("EnvironmentFile=${APACHE_SUPERSET_ENV_FILE}", unit)
        for var in secret_vars + ("SECRET_KEY", "SQLALCHEMY_DATABASE_URI"):
            self.assertNotIn(var, unit)

    def test_stable_paths_outside_keg(self) -> None:
        self.assertIn(
            'APACHE_SUPERSET_VAR_DIR="/opt/apache-superset/var/apache-superset"',
            self.installer,
        )
        self.assertIn(
            'APACHE_SUPERSET_VAR_DIR="/opt/apache-superset/var/apache-superset"',
            self.ct,
        )
        self.assertIn(
            'APACHE_SUPERSET_CONFIG_FILE="${APACHE_SUPERSET_VAR_DIR}/superset_config.py"',
            self.installer,
        )
        self.assertIn(
            'APACHE_SUPERSET_CONFIG_FILE="${APACHE_SUPERSET_VAR_DIR}/superset_config.py"',
            self.ct,
        )
        self.assertIn(
            'APACHE_SUPERSET_ENV_FILE="/opt/apache-superset/apache-superset.env"',
            self.installer,
        )
        self.assertIn(
            'APACHE_SUPERSET_ENV_FILE="/opt/apache-superset/apache-superset.env"',
            self.ct,
        )
        self.assertIn(
            "/opt/apache-superset/current/share/apache-superset/superset_config.py.sample",
            self.installer,
        )

    def test_service_wiring_and_initialization(self) -> None:
        self.assertIn("EnvironmentFile=${APACHE_SUPERSET_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/apache-superset", self.installer)
        self.assertIn("WorkingDirectory=${APACHE_SUPERSET_VAR_DIR}", self.installer)
        self.assertIn(
            "ln -sf /opt/apache-superset/current/bin/apache-superset /usr/local/bin/apache-superset",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/apache-superset/current/bin/apache-superset /usr/local/bin/apache-superset",
            self.ct,
        )
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("redis-server.service", self.installer)
        for command in (
            "apache_superset_run_cli db upgrade",
            "apache_superset_run_cli init",
        ):
            self.assertIn(command, self.installer)
            self.assertIn(command, self.ct)
        self.assertIn("fab create-admin", self.installer)
        self.assertIn("--username admin", self.installer)
        self.assertIn('--password "$apache_superset_admin_password"', self.installer)
        self.assertIn("apache_superset_seeded_config", self.installer)
        self.assertIn("systemctl enable -q apache-superset", self.installer)
        self.assertIn("systemctl restart apache-superset", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_health_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("apache_superset_wait_for_health", text, name)
            self.assertIn("--proto '=http'", text, name)
            self.assertIn("--proto-redir '=http'", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("--max-time 5", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback apache-superset", self.ct)
        self.assertIn("apache_superset_rollback_and_probe", self.ct)
        self.assertIn("apache_superset_wait_for_health", self.ct)
        self.assertGreaterEqual(self.ct.count("apache_superset_wait_for_health"), 3)
        self.assertIn("python_minor", self.ct)
        self.assertIn("requires CPython 3.12", self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "apache-superset")
        self.assertEqual(self.meta["name"], "Apache Superset")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18126)
        self.assertEqual(
            self.meta["config_path"],
            "/opt/apache-superset/var/apache-superset/superset_config.py",
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/apache-superset.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("first run", notes.lower())
        self.assertIn("admin", notes.lower())
        self.assertIn("PostgreSQL 17", notes)
        self.assertIn("Redis", notes)
        self.assertIn("18126", notes)
        self.assertIn("plain HTTP", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("SECRET_KEY", notes)
        self.assertIn("6.1.0", notes)
        self.assertIn("releases-shaped manifest", notes)
        self.assertIn("roll", notes.lower())
        self.assertIn("Apache-2.0", notes)
        self.assertIn("/root/apache-superset-credentials.txt", notes)
        for note in self.meta["notes"]:
            self.assertIn(note["type"], {"info", "warning", "danger", "success"})


if __name__ == "__main__":
    unittest.main()

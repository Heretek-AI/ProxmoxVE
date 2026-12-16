#!/usr/bin/env python3
"""Regression tests for the MantisBT LXC installer (issue #319).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install mantisbt`` with a pin variable (default 2.29.0,
    the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * nginx and PHP 8.4 (8.1-8.5 supported) with the required extensions
    plus MariaDB are provisioned through the core helpers; the packaged
    launcher's PATH tools are checked before enabling the service,
  * the editable site config lives at the stable path
    ``/opt/mantisbt/var/mantisbt/config/config_inc.php`` outside the tap
    keg, is seeded from the packaged sample (or builtin fallback),
    holds a generated database password and crypto master salt in mode
    0600, and never overwrites an existing config,
  * the runtime env file ``/opt/mantisbt/mantisbt.env`` is mode 0600,
    seeded once, and preserved across reinstalls,
  * install and update gate on a bounded frontend probe and the update
    rolls back (conditionally) when activation, restart, or the probe
    fails,
  * host validation accepts only loopback/wildcard/localhost/IPv4 and
    port validation enforces 1-65535.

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
INSTALLER = REPO_ROOT / "install" / "mantisbt-install.sh"
CT = REPO_ROOT / "ct" / "mantisbt.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "mantisbt.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose heredoc template contains a column-0 ``}`` intact.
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


class MantisBTInstallerTests(unittest.TestCase):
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
        fn = _extract_function(self.installer, "mantisbt_host_valid")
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
            "\nwhile IFS= read -r h; do\n"
            '  if mantisbt_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "mantisbt_port_valid")
        script = (
            "msg_error() { :; }\n"
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if mantisbt_port_valid MANTISBT_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        valid = ["1", "18059", "65535"]
        invalid = ["0", "65536", "abc", "", "12.5", "-1"]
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
                "mantisbt_env_value",
                "mantisbt_env_host",
                "mantisbt_env_port",
                "mantisbt_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / "mantisbt.env"
            env.write_text(env_content)
            script = (
                helpers
                + f'\nMANTISBT_ENV_FILE="{env}"\n'
                + 'MANTISBT_DEFAULT_HOST="127.0.0.1"\n'
                + 'MANTISBT_DEFAULT_PORT="18059"\n'
                + 'printf "host=%s\\n" "$(mantisbt_env_host)"\n'
                + 'printf "port=%s\\n" "$(mantisbt_env_port)"\n'
                + 'printf "probe=%s\\n" "$(mantisbt_probe_host "$(mantisbt_env_host)")"\n'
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
                    source,
                    "MANTISBT_HOST=127.0.0.1\nMANTISBT_PORT=18059\nMANTISBT_VAR=/opt/mantisbt/var/mantisbt\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18059", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_env_helpers(
            self.installer, "MANTISBT_HOST=0.0.0.0\nMANTISBT_PORT=8536\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")
        self.assertEqual(out["port"], "8536")
        out = self._run_env_helpers(
            self.installer, "MANTISBT_HOST=192.168.31.10\nMANTISBT_PORT=18059\n"
        )
        self.assertEqual(out["probe"], "192.168.31.10")
        out = self._run_env_helpers(
            self.installer, "MANTISBT_HOST=localhost\nMANTISBT_PORT=18059\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "MANTISBT_PORT=abc\n",
            "MANTISBT_PORT=99999\n",
            "MANTISBT_PORT=0\n",
            "MANTISBT_HOST=not a host\nMANTISBT_PORT=18059\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18059")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: probe -------------------------------------------

    def test_probe_once_accepts_normal_http_and_rejects_errors(self) -> None:
        fn = _extract_function(self.installer, "mantisbt_probe_once")
        for code, expected in (
            ("200", 0),
            ("301", 0),
            ("302", 0),
            ("303", 0),
            ("307", 0),
            ("308", 0),
            ("404", 1),
            ("500", 1),
            ("000", 1),
            ("", 1),
        ):
            with self.subTest(code=code):
                script = (
                    f"PROBE_CODE='{code}'\n"
                    "curl() { printf '%s' \"$PROBE_CODE\"; }\n"
                    + fn
                    + '\nmantisbt_probe_once "http://127.0.0.1:18059/"\n'
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, expected, proc.stderr)

    def test_wait_for_probe_urls(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18059/"),
            ("0.0.0.0", "http://127.0.0.1:18059/"),
            ("localhost", "http://127.0.0.1:18059/"),
            ("192.168.31.10", "192.168.31.10:18059/"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${host}', source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "mantisbt_env_value",
                    "mantisbt_env_host",
                    "mantisbt_env_port",
                    "mantisbt_probe_host",
                    "mantisbt_probe_once",
                    "mantisbt_wait_for_probe",
                )
            )
            for host, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env = Path(tmp) / "mantisbt.env"
                        env.write_text(f"MANTISBT_HOST={host}\nMANTISBT_PORT=18059\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            helpers
                            + f'\nMANTISBT_ENV_FILE="{env}"\n'
                            + 'MANTISBT_DEFAULT_HOST="127.0.0.1"\n'
                            + 'MANTISBT_DEFAULT_PORT="18059"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '200'; }\n"
                            + "mantisbt_wait_for_probe\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- behavioral: config seeding -----------------------------------

    _SAMPLE = """<?php
# MantisBT sample config
$g_hostname      = 'localhost';
$g_db_username   = 'mantisdbuser';
$g_db_password   = '';
$g_database_name = 'bugtracker';
$g_db_type       = 'mysqli';
$g_crypto_master_salt = '';
$g_allow_signup = ON;
"""

    def _run_seed(
        self, sample_content: str | None, existing: str | None = None
    ) -> tuple[str, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("mantisbt_patch_config", "mantisbt_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            var_dir = Path(tmp) / "var" / "mantisbt"
            config = var_dir / "config" / "config_inc.php"
            if existing is not None:
                config.parent.mkdir(parents=True)
                config.write_text(existing)
                config.chmod(0o600)
            samples = []
            if sample_content is not None:
                sample = Path(tmp) / "sample.php"
                sample.write_text(sample_content)
                samples.append(f'"{sample}"')
            sample_arg = "(" + " ".join(samples) + ")"
            script = (
                helpers
                + f'\nMANTISBT_CONFIG_FILE="{config}"\n'
                + f'MANTISBT_CONFIG_DIR="{config.parent}"\n'
                + f'MANTISBT_VAR_DIR="{var_dir}"\n'
                + f"MANTISBT_SAMPLE_CONFIGS={sample_arg}\n"
                + 'MANTISBT_DB_USER="mantisbt"\n'
                + 'MANTISBT_DB_NAME="mantisbt"\n'
                + 'mantisbt_seed_config "deadbeefcafe1234" "feedfacecafebeef"\n'
                + 'cat "$MANTISBT_CONFIG_FILE"\n'
                + 'stat -c %a "$MANTISBT_CONFIG_FILE"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            mode = int(lines[-1], 8)
            return "\n".join(lines[:-1]), mode

    def test_seed_from_sample_patches_and_keeps_other_lines(self) -> None:
        content, mode = self._run_seed(self._SAMPLE)
        self.assertIn("$g_db_username   = 'mantisbt';", content)
        self.assertIn("$g_db_password   = 'deadbeefcafe1234';", content)
        self.assertIn("$g_database_name = 'mantisbt';", content)
        self.assertIn("$g_db_type       = 'mysqli';", content)
        self.assertIn("$g_crypto_master_salt = 'feedfacecafebeef';", content)
        self.assertNotIn("mantisdbuser", content)
        self.assertNotIn("bugtracker", content)
        self.assertNotIn("$g_db_password   = '';", content)
        self.assertIn("$g_allow_signup = ON;", content)
        self.assertIn("# MantisBT sample config", content)
        self.assertEqual(mode, 0o600)

    def test_seed_without_sample_uses_builtin_template(self) -> None:
        content, mode = self._run_seed(None)
        self.assertIn("$g_hostname      = 'localhost';", content)
        self.assertIn("$g_db_username   = 'mantisbt';", content)
        self.assertIn("$g_db_password   = 'deadbeefcafe1234';", content)
        self.assertIn("$g_database_name = 'mantisbt';", content)
        self.assertIn("$g_db_type       = 'mysqli';", content)
        self.assertIn("$g_crypto_master_salt = 'feedfacecafebeef';", content)
        self.assertEqual(mode, 0o600)

    def test_seed_preserves_existing_config_and_secrets(self) -> None:
        existing = "<?php\n$g_db_password = 'original-secret';\n"
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("mantisbt_patch_config", "mantisbt_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            var_dir = Path(tmp) / "var"
            config = var_dir / "config" / "config_inc.php"
            config.parent.mkdir(parents=True)
            config.write_text(existing)
            config.chmod(0o600)
            script = (
                helpers
                + f'\nMANTISBT_CONFIG_FILE="{config}"\n'
                + f'MANTISBT_CONFIG_DIR="{config.parent}"\n'
                + f'MANTISBT_VAR_DIR="{var_dir}"\n'
                + "MANTISBT_SAMPLE_CONFIGS=()\n"
                + 'MANTISBT_DB_USER="mantisbt"\n'
                + 'MANTISBT_DB_NAME="mantisbt"\n'
                + 'mantisbt_seed_config "new-secret" "new-salt"\n'
                + 'cat "$MANTISBT_CONFIG_FILE"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout, existing)
            self.assertEqual(config.read_text(), existing)
            self.assertEqual(config.stat().st_mode & 0o777, 0o600)

    # --- behavioral: env file seeding ---------------------------------

    def test_seed_env_file_mode_and_preservation(self) -> None:
        fn = _extract_function(self.installer, "mantisbt_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / "mantisbt" / "mantisbt.env"
            script = (
                fn
                + f'\nMANTISBT_ENV_FILE="{env}"\n'
                + 'MANTISBT_HOST="127.0.0.1"\n'
                + 'MANTISBT_PORT="18059"\n'
                + 'MANTISBT_VAR_DIR="/opt/mantisbt/var/mantisbt"\n'
                + "mantisbt_seed_env_file\n"
                + 'stat -c %a "$MANTISBT_ENV_FILE"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "600")
            content = env.read_text()
            self.assertIn("MANTISBT_HOST=127.0.0.1", content)
            self.assertIn("MANTISBT_PORT=18059", content)
            self.assertIn("MANTISBT_VAR=/opt/mantisbt/var/mantisbt", content)
            # A second seed with different values must preserve the file.
            script2 = (
                fn
                + f'\nMANTISBT_ENV_FILE="{env}"\n'
                + 'MANTISBT_HOST="192.168.31.10"\n'
                + 'MANTISBT_PORT="9999"\n'
                + 'MANTISBT_VAR_DIR="/tmp/other"\n'
                + "mantisbt_seed_env_file\n"
                + 'cat "$MANTISBT_ENV_FILE"\n'
            )
            proc2 = self.run_bash(script2)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(proc2.stdout, content)

    # --- behavioral: PHP modules + launcher tool check ----------------

    def test_php_modules_check(self) -> None:
        fn = _extract_function(self.installer, "mantisbt_php_modules_ok")
        script = (
            fn
            + "\ngood=\"$(printf '%s\\n' ctype date hash json mbstring pcre"
            + ' reflection session tokenizer fileinfo mysqli pgsql)"\n'
            + 'if mantisbt_php_modules_ok "$good"; then echo OK; fi\n'
            + "partial=\"$(printf '%s\\n' ctype date)\"\n"
            + 'if missing="$(mantisbt_php_modules_ok "$partial")"; then echo UNEXPECTED; else echo "MISSING:$missing"; fi\n'
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("OK", proc.stdout)
        self.assertIn("MISSING:hash", proc.stdout)

    def test_launcher_tool_check(self) -> None:
        fn = _extract_function(self.installer, "mantisbt_check_launcher_tools")
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            for tool in ("nginx", "php-fpm"):
                exe = bin_dir / tool
                exe.write_text("#!/bin/sh\nexit 0\n")
                exe.chmod(0o755)
            launcher = Path(tmp) / "mantisbt"
            launcher.write_text('MANTISBT_NGINX="nginx"\nMANTISBT_PHP_FPM="php-fpm"\n')
            bad_launcher = Path(tmp) / "mantisbt-bad"
            bad_launcher.write_text(
                'MANTISBT_NGINX="/nonexistent/nginx"\nMANTISBT_PHP_FPM="php-fpm"\n'
            )
            script = (
                "msg_error() { printf 'ERR:%s\\n' \"$*\" >&2; }\n"
                + fn
                + f'\nPATH="{bin_dir}:/usr/bin:/bin"\n'
                + f'mantisbt_check_launcher_tools "{launcher}" && echo GOOD\n'
                + f'if mantisbt_check_launcher_tools "{bad_launcher}"; then echo UNEXPECTED; else echo BAD; fi\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("GOOD", proc.stdout)
            self.assertIn("BAD", proc.stdout)
            self.assertIn("nonexistent", proc.stderr)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_bind_vars(self) -> None:
        self.assertIn('APP="MantisBT"', self.ct)
        self.assertIn('NSAPP="mantisbt"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_mantisbt_host=", self.ct)
        self.assertIn("export var_mantisbt_port=", self.ct)
        self.assertIn('var_cpu="${var_cpu:-2}"', self.ct)
        self.assertIn('var_ram="${var_ram:-2048}"', self.ct)
        self.assertIn('var_disk="${var_disk:-16}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)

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

    def test_install_source_contract(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertLess(
            self.installer.index("COMMUNITY_SCRIPTS_URL="),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        for required in (
            "color\n",
            "verb_ip6\n",
            "catch_errors\n",
            "setting_up_container\n",
            "network_check\n",
            "update_os\n",
        ):
            self.assertIn(required, self.installer)

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('MANTISBT_VERSION="${MANTISBT_VERSION:-2.29.0}"', self.installer)
        self.assertIn(
            'tap_pkg_install mantisbt "$MANTISBT_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("mantisbt-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("releases-shaped manifest", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=mantisbt", self.installer)

    def test_ct_update_uses_pinned_version_and_per_package_latest_base(self) -> None:
        self.assertIn("mantisbt-latest", self.ct)
        self.assertIn('local version="2.29.0"', self.ct)
        self.assertIn(
            'tap_pkg_update mantisbt "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("releases-shaped manifest", self.ct)

    def test_php_nginx_and_mariadb_provisioning(self) -> None:
        self.assertIn('PHP_VERSION="8.4"', self.installer)
        self.assertIn('PHP_FPM="YES"', self.installer)
        self.assertIn("setup_php", self.installer)
        self.assertIn("mantisbt_php_modules_ok", self.installer)
        self.assertIn("ln -sf", self.installer)
        self.assertIn("/usr/local/bin/php-fpm", self.installer)
        self.assertIn("nginx \\", self.installer)
        self.assertIn("setup_mariadb\n", self.installer)
        self.assertIn('MANTISBT_DB_NAME="mantisbt"', self.installer)
        self.assertIn('MANTISBT_DB_USER="mantisbt"', self.installer)
        self.assertIn('MARIADB_DB_NAME="$MANTISBT_DB_NAME"', self.installer)
        self.assertIn('MARIADB_DB_USER="$MANTISBT_DB_USER"', self.installer)
        self.assertIn('MARIADB_DB_PASS="$mantisbt_db_password"', self.installer)
        self.assertIn('MARIADB_DB_CREDS_FILE="$MANTISBT_DB_CREDS_FILE"', self.installer)
        self.assertIn("/root/mantisbt-db-credentials.txt", self.installer)
        self.assertIn("mantisbt_check_launcher_tools", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$MANTISBT_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$MANTISBT_DB_CREDS_FILE"', self.installer)
        self.assertIn('chmod 600 "$MANTISBT_ENV_FILE"', self.installer)
        self.assertIn(
            "database password and crypto salt not regenerated", self.installer
        )
        self.assertIn('cp "$sample" "$MANTISBT_CONFIG_FILE"', self.installer)
        self.assertIn("mantisbt_seed_config", self.installer)
        # No msg_* line may interpolate a secret value.
        secret_vars = (
            "mantisbt_db_password",
            "mantisbt_crypto_salt",
            "db_password",
            "crypto_salt",
            "MARIADB_DB_PASS",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_paths_stable_outside_keg(self) -> None:
        self.assertIn('MANTISBT_ENV_FILE="/opt/mantisbt/mantisbt.env"', self.installer)
        self.assertIn('MANTISBT_VAR_DIR="/opt/mantisbt/var/mantisbt"', self.installer)
        self.assertIn(
            'MANTISBT_CONFIG_FILE="${MANTISBT_VAR_DIR}/config/config_inc.php"',
            self.installer,
        )
        self.assertIn(
            "/opt/mantisbt/current/share/mantisbt/config_inc.php.sample",
            self.installer,
        )
        self.assertIn(
            "/opt/mantisbt/current/libexec/app/config/config_inc.php.sample",
            self.installer,
        )
        self.assertIn('MANTISBT_ENV_FILE="/opt/mantisbt/mantisbt.env"', self.ct)
        self.assertIn("MANTISBT_VAR=%s", self.installer)
        self.assertIn("MANTISBT_VAR_DIR", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${MANTISBT_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/mantisbt", self.installer)
        self.assertIn("ln -sf /opt/mantisbt/current/bin/mantisbt", self.installer)
        self.assertIn("mariadb.service", self.installer)
        self.assertIn("systemctl enable -q mantisbt", self.installer)
        self.assertIn("systemctl restart mantisbt", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_frontend_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("mantisbt_wait_for_probe", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--proto '=http'", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback mantisbt", self.ct)
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("mantisbt_wait_for_probe"), 3)

    def test_no_clear_text_variable_host_banner(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("http://${", text, name)
            self.assertNotIn('"http://${IP}', text, name)
        self.assertIn("http://127.0.0.1:18059/", self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "mantisbt")
        self.assertEqual(self.meta["name"], "MantisBT")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18059)
        self.assertEqual(
            self.meta["config_path"],
            "/opt/mantisbt/var/mantisbt/config/config_inc.php",
        )
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/mantisbt.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("admin/install.php", notes)
        self.assertIn("administrator", notes)
        self.assertIn("root", notes)
        self.assertIn("change", notes.lower())
        self.assertIn("/opt/mantisbt/var/mantisbt/config/config_inc.php", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("18059", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("2.29.0", notes)
        self.assertIn("mantisbt-latest", notes)
        self.assertIn("fail closed", notes)
        self.assertIn("GPL-2.0-or-later", notes)
        self.assertIn("MariaDB", notes)


if __name__ == "__main__":
    unittest.main()

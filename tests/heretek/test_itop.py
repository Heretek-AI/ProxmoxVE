#!/usr/bin/env python3
"""Regression tests for the iTop LXC installer (issue #322).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install itop`` with an exact version pin (default
    3.3.0-1, the formula-pinned upstream release) and the per-package
    itop-latest release base, failing closed until the artifact is
    published (the tap formula is currently bottle-only),
  * MariaDB is provisioned through the core helpers with a generated
    database/user password stored only in mode-0600 files and never
    printed; an existing env file is preserved, never regenerated over,
  * the editable env lives outside the versioned tap keg at
    /opt/itop/itop.env, host/port are validated, the launcher's PHP,
    PHP-FPM and nginx constants are checked for standalone relocation,
    and the service runs as the dedicated itop user,
  * install and update gate on a bounded root HTTP probe and the
    update rolls back (once) when the probe fails after a swap,
  * metadata fields describe the setup wizard, secrets, loopback/TLS
    warning, update pin limitation and the unpublished-package gap.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "itop-install.sh"
CT = REPO_ROOT / "ct" / "itop.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "itop.json"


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


class ItopInstallerTests(unittest.TestCase):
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
        fn = _extract_function(self.installer, "itop_host_valid")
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
            "\nwhile IFS= read -r h; do\n"
            '  if itop_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "itop_port_valid")
        script = (
            "msg_error() { :; }\n"
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if itop_port_valid ITOP_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        valid = ["1", "18050", "65535"]
        invalid = ["0", "65536", "abc", "-1", "", "12 34"]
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

    # --- behavioral: env parsing + probe helpers ---------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "itop_env_value",
                "itop_config_host",
                "itop_config_port",
                "itop_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "itop.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nITOP_ENV_FILE="{env_file}"\n'
                + 'ITOP_DEFAULT_HOST="127.0.0.1"\n'
                + 'ITOP_DEFAULT_PORT="18050"\n'
                + 'ITOP_HOST="127.0.0.1"\n'
                + 'ITOP_PORT="18050"\n'
                + 'printf "host=%s\\n" "$(itop_config_host)"\n'
                + 'printf "port=%s\\n" "$(itop_config_port)"\n'
                + 'printf "probe=%s\\n" "$(itop_probe_host "$(itop_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_defaults_and_overrides(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source, "ITOP_HOST=127.0.0.1\nITOP_PORT=18050\n"
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18050", "probe": "127.0.0.1"}
                )
                out = self._run_env_helpers(
                    source, "ITOP_HOST=0.0.0.0\nITOP_PORT=8536\n"
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["port"], "8536")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_env_helpers(
                    source, "ITOP_HOST=192.168.31.10\nITOP_PORT=18050\n"
                )
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "ITOP_PORT=abc\n",
            "ITOP_PORT=99999\n",
            "ITOP_PORT=0\n",
            "ITOP_HOST=not a host\nITOP_PORT=18050\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(self.installer, content)
                self.assertEqual(out["port"], "18050")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    def test_probe_helpers_use_bounded_http_and_loopback_for_wildcard(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18050/"),
            ("0.0.0.0", "http://127.0.0.1:18050/"),
            ("192.168.31.10", "192.168.31.10:18050/"),
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            names = [
                "itop_env_value",
                "itop_config_host",
                "itop_config_port",
                "itop_probe_host",
                "itop_wait_for_health",
            ]
            if name == "install":
                names.append("itop_health_once")
            helpers = "\n".join(_extract_function(source, fn) for fn in names)
            for host, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "itop.env"
                        env_file.write_text(f"ITOP_HOST={host}\nITOP_PORT=18050\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            "msg_info() { :; }\nmsg_error() { :; }\n"
                            + helpers
                            + f'\nITOP_ENV_FILE="{env_file}"\n'
                            + 'ITOP_DEFAULT_HOST="127.0.0.1"\n'
                            + 'ITOP_DEFAULT_PORT="18050"\n'
                            + 'ITOP_HOST="127.0.0.1"\n'
                            + 'ITOP_PORT="18050"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf "%s\\n" "$@" >> "$curl_args_file"; printf "302"; }\n'
                            + "itop_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--connect-timeout", args)
                    self.assertTrue(any("=http" in a for a in args), args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- behavioral: env seeding + preservation ----------------------

    def _seed_env(self, first_password: str, second_password: str | None = None):
        fn = _extract_function(self.installer, "itop_seed_env")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "itop.env"
            var_dir = Path(tmp) / "var" / "itop"
            script = (
                "msg_info() { :; }\n"
                + fn
                + f'\nITOP_ENV_FILE="{env_file}"\n'
                + f'ITOP_VAR_DIR="{var_dir}"\n'
                + 'ITOP_HOST="127.0.0.1"\n'
                + 'ITOP_PORT="18050"\n'
                + 'ITOP_DB_HOST="127.0.0.1"\n'
                + 'ITOP_DB_PORT="3306"\n'
                + 'ITOP_DB_NAME="itop"\n'
                + 'ITOP_DB_USER="itop"\n'
                + 'ITOP_GRAPHVIZ_DOT="/usr/bin/dot"\n'
                + f'itop_seed_env "{first_password}"\n'
                + f'stat -c %a "{env_file}"\n'
            )
            if second_password is not None:
                script += (
                    f'itop_seed_env "{second_password}"\n'
                    + f'stat -c %a "{env_file}"\n'
                )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            content = env_file.read_text()
            modes = [line for line in result.stdout.splitlines() if line.isdigit()]
            return content, modes

    def test_seed_env_writes_mode600_with_host_port_and_db_password(self) -> None:
        content, modes = self._seed_env("deadbeefcafe1234")
        self.assertIn("ITOP_HOST=127.0.0.1", content)
        self.assertIn("ITOP_PORT=18050", content)
        self.assertIn("ITOP_VAR=", content)
        self.assertIn("ITOP_DB_NAME=itop", content)
        self.assertIn("ITOP_DB_USER=itop", content)
        self.assertIn("ITOP_DB_PASSWORD=deadbeefcafe1234", content)
        self.assertIn("ITOP_GRAPHVIZ_DOT=/usr/bin/dot", content)
        self.assertEqual(modes, ["600"])

    def test_seed_env_preserves_existing_file_and_password(self) -> None:
        content, modes = self._seed_env("firstsecretvalue", "secondsecretvalue")
        self.assertIn("ITOP_DB_PASSWORD=firstsecretvalue", content)
        self.assertNotIn("secondsecretvalue", content)
        self.assertEqual(modes, ["600", "600"])

    # --- behavioral: launcher relocation checks ----------------------

    def test_launcher_value_and_runtime_present(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("itop_launcher_value", "itop_runtime_present")
        )
        with tempfile.TemporaryDirectory() as tmp:
            launcher = Path(tmp) / "itop"
            launcher.write_text('ITOP_PHP="/nonexistent/php"\nITOP_NGINX="nginx"\n')
            script = (
                helpers
                + f'\nlauncher="{launcher}"\n'
                + 'printf "php=%s\\n" "$(itop_launcher_value ITOP_PHP "$launcher")"\n'
                + 'printf "nginx=%s\\n" "$(itop_launcher_value ITOP_NGINX "$launcher")"\n'
                + 'if itop_runtime_present "/nonexistent/php"; then echo "ABS_BAD"; else echo "ABS_MISSING"; fi\n'
                + 'if itop_runtime_present "nginx"; then echo "CMD_OK"; else echo "CMD_BAD"; fi\n'
                + 'if itop_runtime_present "/bin/sh"; then echo "ABS_OK"; else echo "ABS_BAD"; fi\n'
                + 'if itop_runtime_present ""; then echo "EMPTY_BAD"; else echo "EMPTY_REJECTED"; fi\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("php=/nonexistent/php", result.stdout)
        self.assertIn("nginx=nginx", result.stdout)
        self.assertIn("ABS_MISSING", result.stdout)
        self.assertIn("CMD_OK", result.stdout)
        self.assertIn("ABS_OK", result.stdout)
        self.assertIn("EMPTY_REJECTED", result.stdout)

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_bind_overrides(self) -> None:
        self.assertIn('NSAPP="itop"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_itop_host=", self.ct)
        self.assertIn("export var_itop_port=", self.ct)
        self.assertIn('APP="iTop"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_no_agent_ready_banner_or_machine_local_paths(self) -> None:
        for name, text in (
            ("ct", self.ct),
            ("install", self.installer),
            ("meta", META.read_text()),
        ):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)
            self.assertNotIn("/home/john", text, name)
            self.assertNotIn("file:///", text, name)

    # --- structural: installer ---------------------------------------

    def test_tap_install_pin_and_fail_closed(self) -> None:
        self.assertIn('ITOP_VERSION="${ITOP_VERSION:-3.3.0-1}"', self.installer)
        self.assertIn(
            'tap_pkg_install itop "$ITOP_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("itop-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("--proto '=https'", self.installer)
        self.assertIn("--proto-redir '=https'", self.installer)
        self.assertIn("--tlsv1.2", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=itop", self.installer)
        self.assertIn("bottle-only", self.installer)
        self.assertIn("pkg/packages.json", self.installer)
        # Exact version only; latest is rejected because the manifest
        # is releases-shaped and tap-pkg cannot resolve it.
        self.assertIn('"$ITOP_VERSION" == "latest"', self.installer)
        self.assertIn("expected an exact version such as 3.3.0-1", self.installer)

    def test_runtime_dependencies_and_php_extension_gate(self) -> None:
        deps = self.installer.split("$STD apt install -y")[1].split("msg_ok")[0]
        for pkg in (
            "ca-certificates",
            "curl",
            "jq",
            "openssl",
            "python3",
            "zstd",
            "mariadb-client",
            "nginx",
            "graphviz",
            "php8.4-cli",
            "php8.4-fpm",
            "php8.4-mysql",
            "php8.4-xml",
            "php8.4-soap",
            "php8.4-zip",
            "php8.4-mbstring",
            "php8.4-gd",
            "php8.4-curl",
        ):
            self.assertIn(pkg, deps)
        self.assertIn(
            "for itop_ext in mysqli simplexml soap zip mbstring gd curl", self.installer
        )
        self.assertIn("8.2.* | 8.3.* | 8.4.*", self.installer)
        for launcher_key in ("ITOP_PHP", "ITOP_PHP_FPM", "ITOP_NGINX"):
            self.assertIn(launcher_key, self.installer)
        self.assertIn("not relocated for standalone hosts yet", self.installer)
        self.assertIn("libexec/web/index.php", self.installer)
        self.assertIn("libexec/web/setup/index.php", self.installer)

    def test_mariadb_core_helpers_and_tcp_grant(self) -> None:
        self.assertIn("setup_mariadb", self.installer)
        self.assertIn(
            'MARIADB_DB_NAME="$ITOP_DB_NAME" MARIADB_DB_USER="$ITOP_DB_USER" MARIADB_DB_PASS="$itop_db_password"',
            self.installer,
        )
        self.assertIn(
            'MARIADB_DB_CREDS_FILE="$ITOP_CREDS_FILE" setup_mariadb_db', self.installer
        )
        self.assertIn("itop_grant_tcp_db_user", self.installer)
        self.assertIn("'127.0.0.1'", self.installer)
        self.assertIn("/root/itop-db-credentials.txt", self.installer)
        self.assertIn('ITOP_DB_NAME="itop"', self.installer)
        self.assertIn('ITOP_DB_USER="itop"', self.installer)
        self.assertIn("MYSQL_HISTFILE=/dev/null", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$ITOP_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$ITOP_CREDS_FILE"', self.installer)
        self.assertIn("umask 077", self.installer)
        self.assertIn("database password not regenerated", self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                self.assertNotIn("itop_db_password", line, line)

    def test_env_file_stable_outside_keg(self) -> None:
        self.assertIn('ITOP_ENV_FILE="/opt/itop/itop.env"', self.installer)
        self.assertIn('ITOP_ENV_FILE="/opt/itop/itop.env"', self.ct)
        self.assertIn('ITOP_VAR_DIR="/opt/itop/var/itop"', self.installer)
        self.assertIn("ITOP_VAR=", self.installer)

    def test_service_wiring_uses_dedicated_user(self) -> None:
        self.assertIn("User=itop", self.installer)
        self.assertIn("Group=itop", self.installer)
        self.assertIn("EnvironmentFile=${ITOP_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/itop", self.installer)
        self.assertIn(
            "ln -sf /opt/itop/current/bin/itop /usr/local/bin/itop", self.installer
        )
        self.assertIn("mariadb.service", self.installer)
        self.assertIn("systemctl enable -q itop", self.installer)
        self.assertIn("useradd --system", self.installer)
        self.assertIn("UMask=0022", self.installer)

    def test_bounded_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("itop_wait_for_health", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)
            self.assertIn("2?? | 3??", text, name)
        self.assertNotIn('"http://${probe_host}', self.installer)
        self.assertNotIn('"http://${probe_host}', self.ct)

    def test_update_uses_pinned_version_per_package_latest_and_rollback(self) -> None:
        self.assertIn("itop-latest", self.ct)
        self.assertIn('local version="3.3.0-1"', self.ct)
        self.assertIn(
            'tap_pkg_update itop "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertGreaterEqual(self.ct.count("itop_wait_for_health"), 3)
        self.assertGreaterEqual(self.ct.count("tap_pkg_rollback itop"), 2)
        self.assertIn("live web tree at /opt/itop/var/itop/web is preserved", self.ct)

    def test_footer_avoids_duplicate_literals_and_has_key_notes(self) -> None:
        self.assertIn('readonly CL_RESET="${CL}"', self.ct)
        self.assertIn("printf -v _cs_footer", self.ct)
        self.assertIn("http://127.0.0.1:%s/", self.ct)
        for token in (
            "/setup/",
            "/usr/bin/dot",
            "/root/itop-db-credentials.txt",
            "127.0.0.1 (not localhost)",
            "TLS reverse proxy",
            "3.3.0-1",
            "AGPL-3.0-only",
            "tap_pkg_rollback itop",
        ):
            self.assertIn(token, self.ct)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "itop")
        self.assertEqual(self.meta["name"], "iTop")
        self.assertEqual(self.meta["categories"], [25])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18050)
        self.assertEqual(self.meta["config_path"], "/opt/itop/itop.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/itop.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        for token in (
            "setup wizard",
            "/setup/",
            "127.0.0.1",
            "chmod 400",
            "config-itop.php",
            "TLS",
            "18050",
            "bottle-only",
            "pkg/packages.json",
            "3.3.0-1",
            "PHP 8.2-8.4",
            "/usr/bin/dot",
            "MariaDB",
            "AGPL-3.0-only",
        ):
            self.assertIn(token, notes)


if __name__ == "__main__":
    unittest.main()

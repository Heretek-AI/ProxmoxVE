#!/usr/bin/env python3
"""Regression tests for the Pydio Cells Home LXC installer (issue #541).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install pydio-cells-home`` with a pin variable (default
    4.4.19, the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published,
  * MariaDB is provisioned through the core helpers with a generated
    ``cells`` database/user password stored only in mode-0600 files and
    never printed; an existing env file is preserved, never regenerated
    over,
  * the generated non-interactive ``cells configure --json`` config uses
    the exact capitalised ProxyConfig/Binds keys accepted by upstream
    4.4.19, is written mode 0600 and removed after configure,
  * install and update gate on a bounded ``GET /`` probe (HTTP 200 with
    the Pydio Cells title) and the update rolls back (once) when the probe
    fails after a swap,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4
    addresses, and env-file bind parsing falls back to 127.0.0.1:18109.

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
INSTALLER = REPO_ROOT / "install" / "pydio-cells-home-install.sh"
CT = REPO_ROOT / "ct" / "pydio-cells-home.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "pydio-cells-home.json"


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


class PydioCellsHomeInstallerTests(unittest.TestCase):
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

    # --- behavioral: host/port validators ----------------------------

    def test_host_validation(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                fn = _extract_function(source, "pydio_cells_home_host_valid")
                valid = [
                    "127.0.0.1",
                    "127.0.0.2",
                    "0.0.0.0",
                    "localhost",
                    "192.168.31.10",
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
                    '  if pydio_cells_home_host_valid "$h"; then echo "OK $h"; '
                    'else echo "BAD $h"; fi\n'
                    "done\n"
                )
                self.assertIn("return 1", fn)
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
        fn = _extract_function(self.installer, "pydio_cells_home_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if pydio_cells_home_port_valid PYDIO_CELLS_HOME_PORT "$p"; '
            + 'then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
        )
        valid = ["1", "18109", "65535"]
        invalid = ["0", "65536", "abc", "", "18 109", "-1"]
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

    # --- behavioral: env-file bind parsing + probe -------------------

    def _run_helpers(self, source: str, env_content: str, extra_args: str = "") -> dict:
        names = (
            "pydio_cells_home_host_valid",
            "pydio_cells_home_env_value",
            "pydio_cells_home_env_bind",
            "pydio_cells_home_config_host",
            "pydio_cells_home_config_port",
            "pydio_cells_home_probe_host",
        )
        helpers = "\n".join(_extract_function(source, name) for name in names)
        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / "pydio-cells-home.env"
            env.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nPYDIO_CELLS_HOME_ENV_FILE="{env}"\n'
                + 'PYDIO_CELLS_HOME_DEFAULT_HOST="127.0.0.1"\n'
                + 'PYDIO_CELLS_HOME_DEFAULT_PORT="18109"\n'
                + extra_args
                + 'printf "bind=%s\\n" "$(pydio_cells_home_env_bind)"\n'
                + 'printf "host=%s\\n" "$(pydio_cells_home_config_host)"\n'
                + 'printf "port=%s\\n" "$(pydio_cells_home_config_port)"\n'
                + 'printf "probe=%s\\n" "$(pydio_cells_home_probe_host "$(pydio_cells_home_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_bind_parsing_loopback_and_lan(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_helpers(source, "CELLS_SITE_BIND=127.0.0.1:18109\n")
                self.assertEqual(
                    out,
                    {
                        "bind": "127.0.0.1:18109",
                        "host": "127.0.0.1",
                        "port": "18109",
                        "probe": "127.0.0.1",
                    },
                )
                out = self._run_helpers(source, "CELLS_SITE_BIND=192.168.31.10:19000\n")
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["port"], "19000")
                self.assertEqual(out["probe"], "192.168.31.10")
                out = self._run_helpers(source, "CELLS_SITE_BIND=0.0.0.0:18109\n")
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["probe"], "127.0.0.1")

    def test_env_bind_parsing_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                for content in (
                    "CELLS_SITE_BIND=not a bind\n",
                    "CELLS_SITE_BIND=badhost:18109\n",
                    "CELLS_SITE_BIND=127.0.0.1:99999\n",
                    "CELLS_SITE_BIND=127.0.0.1:0\n",
                    "CELLS_SITE_BIND=::1:18109\n",
                    "CELLS_SITE_BIND=\n",
                    "",
                ):
                    out = self._run_helpers(source, content)
                    self.assertEqual(out["bind"], "127.0.0.1:18109", content)
                    self.assertEqual(out["host"], "127.0.0.1", content)
                    self.assertEqual(out["port"], "18109", content)

    def test_wait_for_health_probes_root_and_checks_title(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                names = (
                    "pydio_cells_home_host_valid",
                    "pydio_cells_home_env_value",
                    "pydio_cells_home_env_bind",
                    "pydio_cells_home_config_host",
                    "pydio_cells_home_config_port",
                    "pydio_cells_home_probe_host",
                    "pydio_cells_home_wait_for_health",
                )
                helpers = "\n".join(_extract_function(source, n) for n in names)
                with tempfile.TemporaryDirectory() as tmp:
                    env = Path(tmp) / "pydio-cells-home.env"
                    env.write_text(
                        "CELLS_SITE_BIND=127.0.0.1:18109\n", encoding="utf-8"
                    )
                    args_file = Path(tmp) / "curl_args"
                    script = (
                        "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                        + helpers
                        + f'\nPYDIO_CELLS_HOME_ENV_FILE="{env}"\n'
                        + 'PYDIO_CELLS_HOME_DEFAULT_HOST="127.0.0.1"\n'
                        + 'PYDIO_CELLS_HOME_DEFAULT_PORT="18109"\n'
                        + f'curl() {{ printf "%s\\n" "$@" >> "{args_file}"; '
                        + "printf 'Pydio Cells\\n200'; }\n"
                        + "pydio_cells_home_wait_for_health\n"
                    )
                    result = self.run_bash(script)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    args = args_file.read_text().splitlines()
                self.assertIn("http://127.0.0.1:18109/", args)
                self.assertIn("--max-time", args)
                self.assertIn("--connect-timeout", args)
                self.assertIn("--proto", args)

    def test_wait_for_health_rejects_bad_scheme(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                helpers = "\n".join(
                    _extract_function(source, n)
                    for n in (
                        "pydio_cells_home_host_valid",
                        "pydio_cells_home_env_value",
                        "pydio_cells_home_env_bind",
                        "pydio_cells_home_config_host",
                        "pydio_cells_home_config_port",
                        "pydio_cells_home_probe_host",
                        "pydio_cells_home_wait_for_health",
                    )
                )
                script = (
                    "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                    + helpers
                    + '\nPYDIO_CELLS_HOME_ENV_FILE="/nonexistent"\n'
                    + 'PYDIO_CELLS_HOME_DEFAULT_HOST="127.0.0.1"\n'
                    + 'PYDIO_CELLS_HOME_DEFAULT_PORT="18109"\n'
                    + "PYDIO_CELLS_HOME_PROBE_SCHEME=ftp\n"
                    + "pydio_cells_home_wait_for_health\n"
                )
                result = self.run_bash(script)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Invalid PYDIO_CELLS_HOME_PROBE_SCHEME", result.stderr)

    # --- behavioral: configure JSON writer + env file writer ---------

    def test_configure_json_uses_upstream_capitalised_proxy_keys(self) -> None:
        fn = _extract_function(self.installer, "pydio_cells_home_write_install_config")
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "install.json"
            script = (
                'PYDIO_CELLS_HOME_DB_NAME="cells"\n'
                'PYDIO_CELLS_HOME_DB_USER="cells"\n'
                + fn
                + f'\npydio_cells_home_write_install_config "{dest}" "dbpass123" "adminpass456" "127.0.0.1:18109"\n'
                + f'stat -c %a "{dest}"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip().splitlines()[-1], "600")
            data = json.loads(dest.read_text())
        # Upstream 4.4.19 json.Unmarshal matches the proto field names
        # capitalised; lowercase proxyConfig/binds are silently ignored
        # and the installer falls back to 0.0.0.0:8080 TLS defaults.
        self.assertIn("ProxyConfig", data)
        self.assertNotIn("proxyConfig", data)
        self.assertEqual(data["ProxyConfig"]["Binds"], ["127.0.0.1:18109"])
        self.assertEqual(data["dbConnectionType"], "tcp")
        self.assertEqual(data["dbTCPName"], "cells")
        self.assertEqual(data["dbTCPUser"], "cells")
        self.assertEqual(data["dbTCPPassword"], "dbpass123")
        self.assertEqual(data["frontendLogin"], "admin")
        self.assertEqual(data["frontendPassword"], "adminpass456")
        self.assertEqual(data["dsName"], "pydiods1")

    def test_env_file_writer_modes_and_contents(self) -> None:
        fn = _extract_function(self.installer, "pydio_cells_home_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp) / "pydio-cells-home"
            env_file = base / "pydio-cells-home.env"
            work_dir = base / "var" / "cells"
            script = (
                f'PYDIO_CELLS_HOME_DIR="{base}"\n'
                f'PYDIO_CELLS_HOME_ENV_FILE="{env_file}"\n'
                f'PYDIO_CELLS_HOME_WORK_DIR="{work_dir}"\n'
                'PYDIO_CELLS_HOME_HOST="127.0.0.1"\n'
                'PYDIO_CELLS_HOME_PORT="18109"\n'
                'PYDIO_CELLS_HOME_DB_NAME="cells"\n'
                'PYDIO_CELLS_HOME_DB_USER="cells"\n'
                + fn
                + '\npydio_cells_home_write_env_file "dbsecret" "adminsecret"\n'
                + f'stat -c %a "{env_file}"\n'
                + f'stat -c %a "{work_dir}"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            modes = result.stdout.strip().splitlines()
            self.assertEqual(modes[-2], "600")
            self.assertEqual(modes[-1], "700")
            content = env_file.read_text()
        self.assertIn("CELLS_WORKING_DIR=", content)
        self.assertIn("CELLS_SITE_BIND=127.0.0.1:18109", content)
        self.assertIn("CELLS_SITE_NO_TLS=true", content)
        self.assertIn("PYDIO_CELLS_HOME_DB_PASSWORD=dbsecret", content)
        self.assertIn("PYDIO_CELLS_HOME_ADMIN_PASSWORD=adminsecret", content)
        self.assertIn("PYDIO_CELLS_HOME_ADMIN_USER=admin", content)

    def test_verify_binary_version_validates_latest_and_pinned(self) -> None:
        fn = _extract_function(
            self.installer, "pydio_cells_home_verify_binary_version"
        )
        with tempfile.TemporaryDirectory() as tmp:
            fake_ok = Path(tmp) / "cells_ok"
            fake_ok.write_text("#!/usr/bin/env bash\necho 'Pydio Cells Home 4.4.19'\n")
            fake_ok.chmod(0o755)
            fake_empty = Path(tmp) / "cells_empty"
            fake_empty.write_text("#!/usr/bin/env bash\nprintf '   \\n'\n")
            fake_empty.chmod(0o755)
            fake_fail = Path(tmp) / "cells_fail"
            fake_fail.write_text("#!/usr/bin/env bash\necho 'boom' >&2; exit 2\n")
            fake_fail.chmod(0o755)

            prefix = "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n" + fn + "\n"
            r_latest_ok = self.run_bash(
                prefix + f'pydio_cells_home_verify_binary_version "{fake_ok}" "latest"'
            )
            self.assertEqual(r_latest_ok.returncode, 0, r_latest_ok.stderr)

            r_latest_empty = self.run_bash(
                prefix
                + f'pydio_cells_home_verify_binary_version "{fake_empty}" "latest"'
            )
            self.assertNotEqual(r_latest_empty.returncode, 0)
            self.assertIn("empty output", r_latest_empty.stderr)

            r_latest_fail = self.run_bash(
                prefix
                + f'pydio_cells_home_verify_binary_version "{fake_fail}" "latest"'
            )
            self.assertNotEqual(r_latest_fail.returncode, 0)
            self.assertIn("version failed", r_latest_fail.stderr)

            r_pin_ok = self.run_bash(
                prefix + f'pydio_cells_home_verify_binary_version "{fake_ok}" "4.4.19"'
            )
            self.assertEqual(r_pin_ok.returncode, 0, r_pin_ok.stderr)

            r_pin_mismatch = self.run_bash(
                prefix + f'pydio_cells_home_verify_binary_version "{fake_ok}" "4.5.0"'
            )
            self.assertNotEqual(r_pin_mismatch.returncode, 0)
            self.assertIn("does not match the pinned 4.5.0", r_pin_mismatch.stderr)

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
        self.assertIn('NSAPP="pydio-cells-home"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_pydio_cells_home_host=", self.ct)
        self.assertIn("export var_pydio_cells_home_port=", self.ct)
        self.assertIn(
            'PYDIO_CELLS_HOME_VERSION="${PYDIO_CELLS_HOME_VERSION:-latest}"', self.ct
        )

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
            self.assertNotIn("/home/linuxbrew", text, name)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn(
            'PYDIO_CELLS_HOME_VERSION="${PYDIO_CELLS_HOME_VERSION:-latest}"',
            self.installer,
        )
        self.assertIn(
            'tap_pkg_install pydio-cells-home "$PYDIO_CELLS_HOME_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertNotRegex(self.installer, r"(?m)^\s*TAP_RELEASE_BASE=")
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=pydio-cells-home", self.installer)
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn(
            "CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)",
            self.installer,
        )

    def test_ct_update_uses_per_package_latest_base_and_pin(self) -> None:
        self.assertNotIn("TAP_RELEASE_BASE=", self.ct)
        self.assertIn("tap_pkg_update pydio-cells-home", self.ct)
        self.assertIn(
            'local version="${PYDIO_CELLS_HOME_VERSION:-latest}"', self.ct
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback pydio-cells-home", self.ct)
        self.assertGreaterEqual(self.ct.count("pydio_cells_home_wait_for_health"), 3)

    def test_mariadb_core_helpers_and_stable_paths(self) -> None:
        self.assertIn("setup_mariadb", self.installer)
        self.assertIn("setup_mariadb_db", self.installer)
        self.assertIn('MARIADB_DB_NAME="$PYDIO_CELLS_HOME_DB_NAME"', self.installer)
        self.assertIn('MARIADB_DB_USER="$PYDIO_CELLS_HOME_DB_USER"', self.installer)
        self.assertIn('MARIADB_DB_PASS="$pydio_cells_home_db_password"', self.installer)
        self.assertIn(
            'PYDIO_CELLS_HOME_DIR="/opt/pydio-cells-home"',
            self.installer,
        )
        self.assertIn(
            'PYDIO_CELLS_HOME_ENV_FILE="${PYDIO_CELLS_HOME_DIR}/pydio-cells-home.env"',
            self.installer,
        )
        self.assertIn(
            'PYDIO_CELLS_HOME_CREDS_FILE="/root/pydio-cells-home-credentials.txt"',
            self.installer,
        )
        self.assertIn(
            'PYDIO_CELLS_HOME_WORK_DIR="${PYDIO_CELLS_HOME_DIR}/var/cells"',
            self.installer,
        )
        self.assertIn("mariadb.service", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$PYDIO_CELLS_HOME_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$PYDIO_CELLS_HOME_CREDS_FILE"', self.installer)
        self.assertIn(
            'chmod 600 "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json"', self.installer
        )
        self.assertIn("secrets not regenerated", self.installer)
        # Existing env/config preserved, never regenerated over.
        self.assertIn('if [[ -s "$PYDIO_CELLS_HOME_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            'if [[ -s "$PYDIO_CELLS_HOME_WORK_DIR/pydio.json" ]]; then', self.installer
        )
        # No msg_* line may interpolate a password value (or grep it).
        secret_words = (
            "pydio_cells_home_db_password",
            "pydio_cells_home_admin_password",
            "db_password",
            "admin_password",
            "DB_PASSWORD",
            "ADMIN_PASSWORD",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for word in secret_words:
                    self.assertNotIn(word, line, line)
        # The temp installer config is removed after configure.
        self.assertIn('rm -rf -- "$tmp_dir"', self.installer)
        self.assertIn('chmod 700 "$tmp_dir"', self.installer)

    def test_configure_noninteractive_uses_json_exit_after_install(self) -> None:
        self.assertIn(
            'CELLS_WORKING_DIR="$PYDIO_CELLS_HOME_WORK_DIR" "$cells_bin" configure --json "$tmp_config" --exit_after_install',
            self.installer,
        )
        self.assertIn('"ProxyConfig": {"Binds": ["%s"]}', self.installer)
        self.assertIn('"frontendLogin": "admin"', self.installer)
        self.assertIn('"dsName": "pydiods1"', self.installer)
        self.assertIn('"dbTCPName": "%s"', self.installer)
        self.assertIn('"dbTCPPort": "3306"', self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${PYDIO_CELLS_HOME_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/cells start", self.installer)
        self.assertIn("WorkingDirectory=${PYDIO_CELLS_HOME_WORK_DIR}", self.installer)
        self.assertIn("After=network-online.target mariadb.service", self.installer)
        self.assertIn(
            "ln -sf /opt/pydio-cells-home/current/bin/cells /usr/local/bin/cells",
            self.installer,
        )
        self.assertIn(
            "ln -sf /opt/pydio-cells-home/current/bin/cells-fuse /usr/local/bin/cells-fuse",
            self.installer,
        )
        self.assertIn("systemctl enable -q pydio-cells-home", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("LimitNOFILE=65536", self.installer)

    def test_bounded_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("pydio_cells_home_wait_for_health", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("Pydio Cells", text, name)
            self.assertIn("--connect-timeout 2 --max-time 5", text, name)
            self.assertIn("Pydio Cells", text, name)

    def test_probe_url_not_hardcoded_clear_text_scheme(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${probe_host}', text, name)
            self.assertNotIn("http://${", text, name)
            self.assertIn("PYDIO_CELLS_HOME_PROBE_SCHEME", text, name)

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        # Download (tap_pkg_update) happens before the first systemctl
        # restart; rollback is only invoked when current actually changed;
        # rollback re-links, restarts and probes again.
        update = self.ct[self.ct.index("function update_script() {") :]
        self.assertLess(
            update.index("tap_pkg_update pydio-cells-home"),
            update.index("systemctl restart pydio-cells-home"),
        )
        self.assertIn("pydio_cells_home_rollback_and_probe", update)
        rollback = _extract_function(self.ct, "pydio_cells_home_rollback_and_probe")
        self.assertIn("tap_pkg_rollback pydio-cells-home", rollback)
        self.assertIn("systemctl restart pydio-cells-home", rollback)
        self.assertIn("pydio_cells_home_wait_for_health", rollback)
        self.assertIn("ln -sf /opt/pydio-cells-home/current/bin/cells", rollback)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "pydio-cells-home")
        self.assertEqual(self.meta["name"], "Pydio Cells Home")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18109)
        self.assertEqual(
            self.meta["config_path"], "/opt/pydio-cells-home/pydio-cells-home.env"
        )
        self.assertEqual(self.meta["default_credentials"]["username"], "admin")
        self.assertIn(
            "/root/pydio-cells-home-credentials.txt",
            self.meta["default_credentials"]["password"],
        )
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/pydio-cells-home.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("18109", notes)
        self.assertIn("MariaDB", notes)
        self.assertIn("listen :18109", notes)
        self.assertIn("all interfaces", notes)
        self.assertIn("AGPL-3.0-or-later", notes)
        self.assertIn("pydio-cells-home.env", notes)
        self.assertIn("4.4.19", notes)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the LibreBooking LXC installer (issue #330).

Covers the contract the installer must keep:
  * ct first three lines fixed, NSAPP pinned and host/port override vars
    exported for the install script,
  * install consumes the homebrew-tap standalone package through
    tap_pkg_install with an exact 8.0.0 pin and the per-package
    librebooking-latest release base, failing closed until published,
  * host pieces (PHP 8.4 + extensions, nginx, MariaDB) are provisioned,
    the relocated launcher's tool paths are verified, and php/php-fpm
    names exist on PATH,
  * generated MariaDB and install-wizard secrets live only in the
    mode-0600 env file and seeded config.php, are never printed, and
    are preserved over existing files,
  * config.dist.php seeding patches database/install credentials without
    changing other settings; existing config.php/.env are preserved,
  * bounded /Web/favicon.ico probe and updater tap_pkg_update + app-tree
    refresh + rollback/probe,
  * catalog metadata fields and honest notes.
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
INSTALLER = REPO_ROOT / "install" / "librebooking-install.sh"
CT = REPO_ROOT / "ct" / "librebooking.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "librebooking.json"

SAMPLE_CONFIG_DIST = """<?php
return [
    'settings' => [
        'admin.email' => 'admin@example.com',
        'install.password' => '',
        'database' => [
            'type' => 'mysql',
            'hostspec' => '127.0.0.1',
            'name' => 'librebooking',
            'user' => 'lb_user',
            'password' => 'password',
        ],
        'other' => 'keep-me',
    ],
];
"""


def _extract_function(text: str, name: str) -> str:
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


class LibreBookingInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def run_bash(self, script: str, **kwargs) -> subprocess.CompletedProcess:
        kwargs.setdefault("capture_output", True)
        kwargs.setdefault("text", True)
        kwargs.setdefault("timeout", 60)
        return subprocess.run(["bash", "-c", script], **kwargs)

    # --- behavioral: host/port validation ---------------------------

    def test_host_validation_accepts_only_ipv4_wildcard_loopback(self) -> None:
        fn = _extract_function(self.installer, "librebooking_host_valid")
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
            '  if librebooking_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
            "done\n"
        )
        proc = self.run_bash(script, input="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for host in valid:
            self.assertIn(f"OK {host}", lines)
        for host in invalid:
            self.assertIn(f"BAD {host}", lines)

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "librebooking_port_valid")
        script = (
            "msg_error() { :; }\n"
            + fn
            + '\nfor p in 1 18157 65535; do librebooking_port_valid X "$p" || exit 1; done\n'
            + "for p in '' 0 65536 abc -1 12x; do if librebooking_port_valid X \"$p\"; then exit 2; fi; done\n"
            + "echo validated\n"
        )
        proc = self.run_bash(script)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("validated", proc.stdout)

    # --- behavioral: env parsing + probe host -----------------------

    def _run_env_helpers(self, content: str) -> dict:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in (
                "librebooking_env_value",
                "librebooking_env_host",
                "librebooking_env_port",
                "librebooking_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "librebooking.env"
            env_file.write_text(content)
            script = (
                helpers
                + f'\nLIBREBOOKING_ENV_FILE="{env_file}"\n'
                + 'LIBREBOOKING_HOST="127.0.0.1"\n'
                + 'LIBREBOOKING_PORT="18157"\n'
                + 'printf "host=%s\\n" "$(librebooking_env_host)"\n'
                + 'printf "port=%s\\n" "$(librebooking_env_port)"\n'
                + 'printf "probe=%s\\n" "$(librebooking_probe_host "$(librebooking_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parse_defaults(self) -> None:
        for content in (
            "",
            "LIBREBOOKING_HOST=not a host\nLIBREBOOKING_PORT=abc\n",
            "LIBREBOOKING_HOST=127.0.0.1\nLIBREBOOKING_PORT=99999\n",
        ):
            with self.subTest(content=content):
                out = self._run_env_helpers(content)
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18157")
                self.assertEqual(out["probe"], "127.0.0.1")

    def test_env_parse_values_and_probe_hosts(self) -> None:
        out = self._run_env_helpers(
            "LIBREBOOKING_HOST=0.0.0.0\nLIBREBOOKING_PORT=18157\n"
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["probe"], "127.0.0.1")
        out = self._run_env_helpers(
            "LIBREBOOKING_HOST=192.168.31.10\nLIBREBOOKING_PORT=19000\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["port"], "19000")
        self.assertEqual(out["probe"], "192.168.31.10")
        out = self._run_env_helpers(
            "LIBREBOOKING_HOST=localhost\nLIBREBOOKING_PORT=18157\n"
        )
        self.assertEqual(out["probe"], "127.0.0.1")

    # --- behavioral: bounded probe ----------------------------------

    def test_health_once_bounded_http_probe(self) -> None:
        fn = _extract_function(self.installer, "librebooking_health_once")
        with tempfile.TemporaryDirectory() as tmp:
            args_file = Path(tmp) / "args"
            script = (
                fn
                + '\ncurl() { printf \'%s\\n\' "$@" >> "$CURL_ARGS"; printf \'%s\' "${FAKE_CODE:-200}"; }\n'
                + 'librebooking_health_once "http://127.0.0.1:18157/Web/favicon.ico" && echo OK\n'
            )
            env = {**os.environ, "CURL_ARGS": str(args_file), "FAKE_CODE": "200"}
            proc = self.run_bash(script, env=env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("OK", proc.stdout)
            args = args_file.read_text().splitlines()
            self.assertIn("--connect-timeout", args)
            self.assertIn("2", args)
            self.assertIn("--max-time", args)
            self.assertIn("5", args)
            self.assertIn("--proto", args)
            self.assertIn("=http", args)
            self.assertIn("http://127.0.0.1:18157/Web/favicon.ico", args)
            env["FAKE_CODE"] = "500"
            script_fail = script.replace("&& echo OK\n", "|| echo FAILED\n")
            proc = self.run_bash(script_fail, env=env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("FAILED", proc.stdout)

    def test_wait_for_health_loopback_and_lan_probe_urls(self) -> None:
        for name, source in (("ct", self.ct), ("install", self.installer)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "librebooking_env_value",
                    "librebooking_env_host",
                    "librebooking_env_port",
                    "librebooking_probe_host",
                    "librebooking_health_once",
                    "librebooking_wait_for_health",
                )
            )
            cases = (
                ("127.0.0.1", "http://127.0.0.1:18157/Web/favicon.ico"),
                ("0.0.0.0", "http://127.0.0.1:18157/Web/favicon.ico"),
                ("192.168.31.10", "192.168.31.10:18157/Web/favicon.ico"),
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "librebooking.env"
                        env_file.write_text(
                            f"LIBREBOOKING_HOST={bind}\nLIBREBOOKING_PORT=18157\n"
                        )
                        args_file = Path(tmp) / "args"
                        script = (
                            helpers
                            + f'\nLIBREBOOKING_ENV_FILE="{env_file}"\n'
                            + 'LIBREBOOKING_HOST="127.0.0.1"\n'
                            + 'LIBREBOOKING_PORT="18157"\n'
                            + f'CURL_ARGS="{args_file}"\n'
                            + "curl() { printf '%s\\n' \"$@\" >> \"$CURL_ARGS\"; printf '200'; }\n"
                            + "librebooking_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- behavioral: config/dotenv/env seeding ----------------------

    def test_patch_and_seed_config_patches_generated_values_once(self) -> None:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("librebooking_patch_config", "librebooking_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "app"
            (app / "config").mkdir(parents=True)
            (app / "config" / "config.dist.php").write_text(SAMPLE_CONFIG_DIST)
            script = (
                helpers
                + f'\nlibrebooking_seed_config "{app}" "librebooking" "deadbeef" "cafebabe"\n'
                + f'cat "{app}/config/config.php"\n'
                + f'stat -c %a "{app}/config/config.php"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            mode = int(lines[-1], 8)
            body = "\n".join(lines[:-1])
            self.assertIn("'user' => 'librebooking'", body)
            self.assertIn("'password' => 'deadbeef'", body)
            self.assertIn("'install.password' => 'cafebabe'", body)
            self.assertIn("'other' => 'keep-me'", body)
            self.assertNotIn("'lb_user'", body)
            self.assertNotIn("'install.password' => ''", body)
            self.assertEqual(mode, 0o600)

            # Existing operator-edited config.php is never overwritten.
            (app / "config" / "config.php").write_text("<?php // operator edit\n")
            script2 = (
                helpers
                + f'\nlibrebooking_seed_config "{app}" "librebooking" "newpass" "newinstall"\n'
                + f'cat "{app}/config/config.php"\n'
            )
            proc2 = self.run_bash(script2)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(proc2.stdout, "<?php // operator edit\n")

            # Missing dist on fresh tree fails closed.
            empty = Path(tmp) / "empty"
            (empty / "config").mkdir(parents=True)
            script3 = (
                helpers
                + f'\nif librebooking_seed_config "{empty}" "u" "p" "i"; then echo BAD; else echo MISSING; fi\n'
            )
            proc3 = self.run_bash(script3)
            self.assertEqual(proc3.returncode, 0, proc3.stderr)
            self.assertIn("MISSING", proc3.stdout)

    def test_seed_dotenv_creates_mode600_and_preserves_existing(self) -> None:
        fn = _extract_function(self.installer, "librebooking_seed_dotenv")
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "app"
            app.mkdir()
            script = (
                fn
                + f'\nlibrebooking_seed_dotenv "{app}" "127.0.0.1" "18157" "/opt/librebooking/var/librebooking"\n'
                + f'cat "{app}/.env"\n'
                + f'stat -c %a "{app}/.env"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            self.assertEqual(int(lines[-1], 8), 0o600)
            body = "\n".join(lines[:-1])
            self.assertIn(
                "LB_LOGGING_FOLDER='/opt/librebooking/var/librebooking/log'", body
            )
            self.assertIn("LB_SCRIPT_URL='http://127.0.0.1:18157/Web'", body)

            # Wildcard bind maps the seeded URL host to loopback; existing
            # .env operator edits are preserved.
            app2 = Path(tmp) / "app2"
            app2.mkdir()
            script2 = (
                fn
                + f'\nlibrebooking_seed_dotenv "{app2}" "0.0.0.0" "19999" "/var/lb"\n'
                + f'cat "{app2}/.env"\n'
            )
            proc2 = self.run_bash(script2)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertIn("LB_SCRIPT_URL='http://127.0.0.1:19999/Web'", proc2.stdout)
            (app2 / ".env").write_text("LB_SCRIPT_URL='https://example.com/Web'\n")
            proc3 = self.run_bash(
                fn
                + f'\nlibrebooking_seed_dotenv "{app2}" "0.0.0.0" "19999" "/var/lb"\n'
                + f'cat "{app2}/.env"\n'
            )
            self.assertEqual(proc3.returncode, 0, proc3.stderr)
            self.assertEqual(proc3.stdout, "LB_SCRIPT_URL='https://example.com/Web'\n")

    def test_write_env_file_mode600_and_no_overwrite(self) -> None:
        fn = _extract_function(self.installer, "librebooking_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "librebooking.env"
            script = (
                fn
                + f'\nlibrebooking_write_env_file "{env_file}" "127.0.0.1" "18157" "/opt/librebooking/var/librebooking" "dbpasshex" "installpasshex" "librebooking" "librebooking"\n'
                + f'cat "{env_file}"\n'
                + f'stat -c %a "{env_file}"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            self.assertEqual(int(lines[-1], 8), 0o600)
            body = "\n".join(lines[:-1])
            self.assertIn("LIBREBOOKING_HOST=127.0.0.1", body)
            self.assertIn("LIBREBOOKING_PORT=18157", body)
            self.assertIn("LIBREBOOKING_VAR=/opt/librebooking/var/librebooking", body)
            self.assertIn("LIBREBOOKING_DB_USER=librebooking", body)
            self.assertIn("LIBREBOOKING_DB_NAME=librebooking", body)
            self.assertIn("LIBREBOOKING_DB_PASSWORD=dbpasshex", body)
            self.assertIn("LIBREBOOKING_INSTALL_PASSWORD=installpasshex", body)
            # Existing file is never overwritten with new secrets.
            env_file.write_text("LIBREBOOKING_HOST=0.0.0.0\nKEEP=yes\n")
            proc2 = self.run_bash(
                fn
                + f'\nlibrebooking_write_env_file "{env_file}" "127.0.0.1" "18157" "/v" "NEWSECRET" "NEWINSTALL" "librebooking" "librebooking"\n'
                + f'cat "{env_file}"\n'
            )
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(proc2.stdout, "LIBREBOOKING_HOST=0.0.0.0\nKEEP=yes\n")

    # --- structural: ct script --------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port_vars(self) -> None:
        self.assertIn('APP="LibreBooking"', self.ct)
        self.assertIn('NSAPP="librebooking"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_librebooking_host=", self.ct)
        self.assertIn("export var_librebooking_port=", self.ct)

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

    # --- structural: installer --------------------------------------

    def test_tap_install_pin_release_base_and_fail_closed(self) -> None:
        self.assertIn(
            'LIBREBOOKING_VERSION="${LIBREBOOKING_VERSION:-8.0.0}"', self.installer
        )
        self.assertIn(
            'tap_pkg_install librebooking "$LIBREBOOKING_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("librebooking-latest", self.installer)
        self.assertIn("librebooking-${LIBREBOOKING_VERSION}", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=librebooking", self.installer)
        self.assertIn(
            "ln -sf /opt/librebooking/current/bin/librebooking /usr/local/bin/librebooking",
            self.installer,
        )

    def test_ct_update_uses_latest_base_pin_and_rollback_probe(self) -> None:
        self.assertIn("librebooking-latest", self.ct)
        self.assertIn("tap_pkg_update librebooking", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback librebooking", self.ct)
        self.assertGreaterEqual(self.ct.count("librebooking_wait_for_health"), 3)
        self.assertIn("librebooking_refresh_app_tree", self.ct)

    def test_php_nginx_mariadb_provisioning(self) -> None:
        deps = self.installer.split("apt install -y", 1)[1].split("msg_ok", 1)[0]
        for pkg in (
            "nginx",
            "php8.4-cli",
            "php8.4-fpm",
            "php8.4-mysql",
            "php8.4-mbstring",
            "php8.4-xml",
            "php8.4-curl",
            "php8.4-intl",
            "php8.4-ldap",
        ):
            self.assertIn(pkg, deps)
        self.assertIn("setup_mariadb", self.installer)
        self.assertIn("setup_mariadb_db", self.installer)
        self.assertIn("ln -sf /usr/bin/php8.4 /usr/local/bin/php", self.installer)
        self.assertIn(
            "ln -sf /usr/sbin/php-fpm8.4 /usr/local/bin/php-fpm", self.installer
        )
        for key in ("LIBREBOOKING_PHP", "LIBREBOOKING_PHP_FPM", "LIBREBOOKING_NGINX"):
            self.assertIn(key, self.installer)
        # The app connects over TCP to 127.0.0.1: create that MariaDB
        # account explicitly, not only the socket 'localhost' one.
        self.assertIn("'${LIBREBOOKING_DB_USER}'@'127.0.0.1'", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$LIBREBOOKING_ENV_FILE"', self.installer)
        self.assertIn(
            "Existing ${LIBREBOOKING_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        self.assertIn("librebooking_write_env_file", self.installer)
        self.assertIn("librebooking_seed_config", self.installer)
        secret_vars = (
            "librebooking_db_password",
            "librebooking_install_password",
            "MARIADB_DB_PASS",
            "db_pass",
            "install_pass",
        )
        for name, text in (("ct", self.ct), ("install", self.installer)):
            for line in text.splitlines():
                if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                    for var in secret_vars:
                        self.assertNotIn(var, line, f"{name}: {line}")
        # Generated secrets live in the stable mode-0600 env file outside
        # the versioned tap keg, not inside the keg tree.
        self.assertIn(
            'LIBREBOOKING_ENV_FILE="/opt/librebooking/librebooking.env"', self.installer
        )
        self.assertIn(
            'LIBREBOOKING_ENV_FILE="/opt/librebooking/librebooking.env"', self.ct
        )
        self.assertIn("/opt/librebooking/var/librebooking", self.installer)

    def test_existing_app_tree_and_config_preserved(self) -> None:
        self.assertIn(
            "refusing to overwrite a partial LibreBooking tree", self.installer
        )
        self.assertIn(
            'if [[ ! -s "$app_root/config/config.php" ]]; then', self.installer
        )
        self.assertIn("librebooking_seed_dotenv", self.installer)
        self.assertIn('if [[ ! -f "$app_root/Web/index.php" ]]; then', self.installer)
        self.assertIn("cp -a /opt/librebooking/current/libexec/app", self.installer)

    def test_service_wiring_and_loopback_bind(self) -> None:
        self.assertIn(
            'LIBREBOOKING_PORT="${LIBREBOOKING_PORT:-${var_librebooking_port:-18157}}"',
            self.installer,
        )
        self.assertIn("EnvironmentFile=${LIBREBOOKING_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/librebooking", self.installer)
        self.assertIn("User=librebooking", self.installer)
        self.assertIn("systemctl enable -q librebooking", self.installer)
        self.assertIn("systemctl restart librebooking", self.installer)
        self.assertIn("mariadb.service", self.installer)

    def test_bounded_static_asset_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/Web/favicon.ico", text, name)
            self.assertIn("SECONDS + 120", text, name)
            self.assertIn("librebooking_wait_for_health", text, name)
            self.assertIn("--connect-timeout 2 --max-time 5", text, name)
            self.assertNotIn("wait -n", text, name)

    # --- structural: metadata ---------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "librebooking")
        self.assertEqual(self.meta["name"], "LibreBooking")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18157)
        self.assertEqual(self.meta["config_path"], "/opt/librebooking/librebooking.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/librebooking.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("/Web/install/", notes)
        self.assertIn("18157", notes)
        self.assertIn("MariaDB", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("loopback", notes.lower())
        self.assertIn("TLS", notes)
        self.assertIn("librebooking-latest", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("Apache", notes)
        self.assertIn("nginx", notes)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Contract tests for the Claper LXC installer (issue #279).

Exercises the single-source helpers from ct/claper.sh and
install/claper-install.sh under bash (validators, env parsing, probe URL,
bounded HTTP probe, env-file writer, migrate/seed invocation, rollback),
and asserts the structural contract for the tap package pin, PostgreSQL
provisioning, secret preservation, service wiring, and catalog metadata.

Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL_SH = ROOT / "install" / "claper-install.sh"
CT_SH = ROOT / "ct" / "claper.sh"
CATALOG = ROOT / "frontend" / "public" / "json" / "claper.json"

ENV_HELPERS = (
    "claper_host_valid",
    "claper_port_valid",
    "claper_env_value",
    "claper_config_host",
    "claper_config_port",
    "claper_probe_host",
    "claper_probe_url",
)
PROBE_HELPERS = (*ENV_HELPERS, "claper_health_once", "claper_wait_for_health")
LOCKSTEP_FUNCTIONS = (
    "claper_host_valid",
    "claper_port_valid",
    "claper_env_value",
    "claper_config_host",
    "claper_config_port",
    "claper_probe_host",
    "claper_probe_url",
    "claper_health_once",
    "claper_wait_for_health",
    "claper_libcrypto4_available",
    "claper_run_migrate",
)


def extract_fn(source: str, name: str) -> str:
    lines = source.splitlines()
    start = next(
        idx
        for idx, line in enumerate(lines)
        if re.match(rf"^(?:function\s+)?{re.escape(name)}\s*\(\)\s*\{{", line)
    )
    depth = 0
    for end in range(start, len(lines)):
        depth += lines[end].count("{") - lines[end].count("}")
        if depth == 0:
            return "\n".join(lines[start : end + 1])
    raise AssertionError(f"unterminated function {name}")


def run_shell(script: str, stdin: str | None = None, env: dict | None = None):
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    return subprocess.run(
        ["bash", "-c", script],
        input=stdin,
        capture_output=True,
        text=True,
        timeout=60,
        env=full_env,
        check=False,
    )


def helpers(source: str, names: tuple[str, ...], prelude: str = "") -> str:
    return prelude + "\n" + "\n".join(extract_fn(source, name) for name in names)


class ClaperInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.installer = INSTALL_SH.read_text(encoding="utf-8")
        cls.ct = CT_SH.read_text(encoding="utf-8")
        cls.meta_text = CATALOG.read_text(encoding="utf-8")
        cls.meta = json.loads(cls.meta_text)

    def assert_verdicts(self, script: str, good: list[str], bad: list[str]) -> None:
        proc = run_shell(script, stdin="\n".join(good + bad) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for value in good:
            self.assertIn(f"OK {value}", lines)
        for value in bad:
            self.assertIn(f"BAD {value}", lines)

    # --- behavioral: validators ---------------------------------------

    def test_validators_and_version_pin_guards(self) -> None:
        for label, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=label):
                host_fn = extract_fn(source, "claper_host_valid")
                self.assert_verdicts(
                    host_fn
                    + "\nwhile IFS= read -r v; do\n"
                    + '  if claper_host_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
                    + "done\n",
                    ["127.0.0.1", "127.0.0.2", "0.0.0.0", "192.168.31.10", "::1", "::"],
                    [
                        "localhost",
                        "example.com",
                        "999.0.0.1",
                        "10.0.0.256",
                        "127.0.0.1/32",
                        "host name",
                        "1.2.3",
                        "1.2.3.4.5",
                        "-1.2.3.4",
                        "",
                    ],
                )
                port_fn = extract_fn(source, "claper_port_valid")
                self.assert_verdicts(
                    port_fn
                    + "\nwhile IFS= read -r v; do\n"
                    + '  if claper_port_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
                    + "done\n",
                    ["1", "18041", "65535"],
                    ["0", "65536", "abc", "", "-1", "18041x"],
                )

        version_fn = extract_fn(self.installer, "claper_version_valid")
        self.assert_verdicts(
            version_fn
            + "\nwhile IFS= read -r v; do\n"
            + '  if claper_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
            + "done\n",
            ["3.3.0", "3.3.1", "1.2.3-rc1"],
            ["latest", "", "3..3", "../3.3.0", "v3.3.0", "-3.3.0", "a3.3.0"],
        )
        url_fn = extract_fn(self.installer, "claper_base_url_valid")
        self.assert_verdicts(
            url_fn
            + "\nwhile IFS= read -r v; do\n"
            + '  if claper_base_url_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
            + "done\n",
            [
                "http://127.0.0.1:18041",
                "https://claper.example.com",
                "http://localhost:18041",
            ],
            [
                "",
                "ftp://claper.example.com",
                "claper.example.com",
                "https://claper.example.com/",
                "https://claper.example.com/path",
                "http://127.0.0.1:18041?x=1",
                "https://claper example.com",
            ],
        )

    # --- behavioral: env parsing + probe URL --------------------------

    def _env_probe(self, source: str, content: str, extra: str = "") -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "claper.env"
            env_file.write_text(content, encoding="utf-8")
            body = helpers(source, ENV_HELPERS)
            script = (
                "unset CLAPER_HOST CLAPER_PORT\n"
                + extra
                + "\n"
                + body
                + f'\nCLAPER_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(claper_config_host)"\n'
                + 'printf "port=%s\\n" "$(claper_config_port)"\n'
                + 'printf "probe_host=%s\\n" "$(claper_probe_host "$(claper_config_host)")"\n'
                + 'printf "probe_url=%s\\n" "$(claper_probe_url)"\n'
            )
            proc = run_shell(script)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return dict(
            line.split("=", 1) for line in proc.stdout.splitlines() if "=" in line
        )

    def test_env_parsing_and_probe_urls(self) -> None:
        cases = (
            (
                "LISTEN_IP=127.0.0.1\nPORT=18041\n",
                "127.0.0.1",
                "18041",
                "127.0.0.1",
                "http://127.0.0.1:18041/",
            ),
            (
                "LISTEN_IP=0.0.0.0\nPORT=18441\n",
                "0.0.0.0",
                "18441",
                "127.0.0.1",
                "http://127.0.0.1:18441/",
            ),
            (
                "LISTEN_IP=::\nPORT=18041\n",
                "::",
                "18041",
                "127.0.0.1",
                "http://127.0.0.1:18041/",
            ),
            (
                "LISTEN_IP=::1\nPORT=18041\n",
                "::1",
                "18041",
                "[::1]",
                "[::1]:18041/",
            ),
            (
                "LISTEN_IP=192.168.31.10\nPORT=18041\n",
                "192.168.31.10",
                "18041",
                "192.168.31.10",
                "192.168.31.10:18041/",
            ),
        )
        for label, source in (("install", self.installer), ("ct", self.ct)):
            for content, host, port, probe_host, probe_url in cases:
                with self.subTest(source=label, content=content):
                    out = self._env_probe(source, content)
                    self.assertEqual(
                        out,
                        {
                            "host": host,
                            "port": port,
                            "probe_host": probe_host,
                            "probe_url": probe_url,
                        },
                    )
                    if not probe_url.startswith("http://"):
                        self.assertNotIn("http://", probe_url)

    def test_env_malformed_falls_back(self) -> None:
        bad_values = (
            "LISTEN_IP=localhost\nPORT=99999\n",
            "LISTEN_IP=999.0.0.1\nPORT=abc\n",
            "LISTEN_IP=not a host\nPORT=0\n",
            "",
        )
        for label, source in (("install", self.installer), ("ct", self.ct)):
            for content in bad_values:
                with self.subTest(source=label, content=content):
                    out = self._env_probe(source, content)
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["port"], "18041")
                    self.assertEqual(out["probe_url"], "http://127.0.0.1:18041/")

        out = self._env_probe(
            self.installer,
            "LISTEN_IP=localhost\nPORT=abc\n",
            extra="CLAPER_HOST=0.0.0.0\nCLAPER_PORT=18443\nexport CLAPER_HOST CLAPER_PORT",
        )
        self.assertEqual(out["host"], "0.0.0.0")
        self.assertEqual(out["port"], "18443")
        self.assertEqual(out["probe_url"], "http://127.0.0.1:18443/")

    # --- behavioral: bounded health probe -----------------------------

    def test_health_probe_bounded_and_targets_probe_url(self) -> None:
        for label, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=label):
                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "claper.env"
                    env_file.write_text(
                        "LISTEN_IP=127.0.0.1\nPORT=18041\n", encoding="utf-8"
                    )
                    args_file = Path(tmp) / "curl_args"
                    body = helpers(source, PROBE_HELPERS)
                    script = (
                        body
                        + f'\nCLAPER_ENV_FILE="{env_file}"\n'
                        + "curl() { printf '%s\\n' \"$@\" >> "
                        + shlex.quote(str(args_file))
                        + "; printf '200'; }\n"
                        + "claper_wait_for_health\n"
                    )
                    proc = run_shell(script)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    args = args_file.read_text(encoding="utf-8").splitlines()
                self.assertIn("http://127.0.0.1:18041/", args)
                self.assertIn("--connect-timeout", args)
                self.assertIn("--max-time", args)
                self.assertIn("--proto", args)

                with tempfile.TemporaryDirectory() as tmp:
                    env_file = Path(tmp) / "claper.env"
                    env_file.write_text(
                        "LISTEN_IP=127.0.0.1\nPORT=18041\n", encoding="utf-8"
                    )
                    body = helpers(source, PROBE_HELPERS)
                    script = (
                        body
                        + f'\nCLAPER_ENV_FILE="{env_file}"\n'
                        + "curl() { printf '000'; }\n"
                        + "sleep() { SECONDS=$((SECONDS + 200)); }\n"
                        + "claper_wait_for_health\n"
                    )
                    proc = run_shell(script)
                self.assertNotEqual(proc.returncode, 0)

    def test_health_once_requires_http_200(self) -> None:
        for source in (self.installer, self.ct):
            fn = extract_fn(source, "claper_health_once")
            for code, expected in (
                ("200", True),
                ("302", False),
                ("500", False),
                ("000", False),
            ):
                with self.subTest(source=source[:40], code=code):
                    script = (
                        fn
                        + f"\ncurl() {{ printf '%s' {shlex.quote(code)}; }}\n"
                        + 'claper_health_once "http://127.0.0.1:18041/"\n'
                    )
                    proc = run_shell(script)
                    self.assertEqual(proc.returncode == 0, expected, proc.stderr)

    # --- behavioral: env writer, migrate/seed, rollback, libcrypto ----

    def test_write_env_file_content_and_modes(self) -> None:
        fn = extract_fn(self.installer, "claper_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "etc" / "claper.env"
            var_dir = Path(tmp) / "var" / "claper"
            script = (
                fn
                + f'\nCLAPER_ENV_FILE="{env_file}"\n'
                + f'CLAPER_VAR_DIR="{var_dir}"\n'
                + 'CLAPER_HOST="127.0.0.1"\n'
                + 'CLAPER_PORT="18041"\n'
                + 'CLAPER_BASE_URL="http://127.0.0.1:18041"\n'
                + 'claper_write_env_file "dbpassvalue" "secretbasevalue"\n'
                + 'stat -c "%a" "$CLAPER_ENV_FILE"\n'
                + 'stat -c "%a" "$(dirname "$CLAPER_ENV_FILE")"\n'
                + 'stat -c "%a" "$CLAPER_VAR_DIR"\n'
                + 'stat -c "%a" "$CLAPER_VAR_DIR/uploads"\n'
            )
            proc = run_shell(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            modes = proc.stdout.splitlines()[-4:]
            content = env_file.read_text(encoding="utf-8")
        self.assertEqual(modes, ["600", "700", "700", "700"])
        expected = {
            "DATABASE_URL": "postgres://claper:dbpassvalue@127.0.0.1:5432/claper",
            "SECRET_KEY_BASE": "secretbasevalue",
            "LISTEN_IP": "127.0.0.1",
            "PORT": "18041",
            "BASE_URL": "http://127.0.0.1:18041",
            "PRESENTATION_STORAGE_DIR": str(var_dir),
            "PRESENTATION_STORAGE": "local",
        }
        for key, value in expected.items():
            self.assertIn(f"{key}={value}", content.splitlines())
        self.assertNotIn('"', content)

    def test_migrate_and_seed_invoke_launcher_with_env_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "claper"
            log = Path(tmp) / "calls.log"
            env_file = Path(tmp) / "claper.env"
            env_file.write_text("DATABASE_URL=postgres://x/y\n", encoding="utf-8")
            fake.write_text(
                "#!/usr/bin/env bash\n"
                f'printf "%s|%s\\n" "$1" "$CLAPER_ENV_FILE" >> {shlex.quote(str(log))}\n',
                encoding="utf-8",
            )
            fake.chmod(0o755)
            for source, names in (
                (self.installer, ("claper_run_migrate", "claper_run_seed")),
                (self.ct, ("claper_run_migrate",)),
            ):
                log.unlink(missing_ok=True)
                body = helpers(source, names)
                calls = ["claper_run_migrate"] + (
                    ["claper_run_seed"] if "claper_run_seed" in names else []
                )
                script = (
                    body
                    + f'\nCLAPER_BIN="{fake}"\n'
                    + f'CLAPER_ENV_FILE="{env_file}"\nexport CLAPER_BIN CLAPER_ENV_FILE\n'
                    + "\n".join(calls)
                    + "\n"
                )
                proc = run_shell(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                lines = log.read_text(encoding="utf-8").splitlines()
                self.assertEqual(
                    lines,
                    [f"migrate|{env_file}"] + [f"seed|{env_file}"] * (len(calls) - 1),
                )

    def test_rollback_relinks_restarts_and_probes(self) -> None:
        fn = extract_fn(self.ct, "claper_rollback_and_probe")
        log = []
        for rollback_rc in (0, 1):
            with self.subTest(rollback_rc=rollback_rc):
                script = (
                    fn
                    + '\nAPP="Claper"\n'
                    + f'tap_pkg_rollback() {{ echo "rollback $*"; return {rollback_rc}; }}\n'
                    + 'ln() { echo "ln $*"; }\n'
                    + 'systemctl() { echo "systemctl $*"; }\n'
                    + 'claper_wait_for_health() { echo "probe"; return 0; }\n'
                    + 'msg_error() { echo "msg_error $*"; }\n'
                    + "claper_rollback_and_probe\n"
                )
                proc = run_shell(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                log.append(proc.stdout)
        self.assertIn("rollback claper", log[0])
        self.assertIn(
            "ln -sf /opt/claper/current/bin/claper /usr/local/bin/claper", log[0]
        )
        self.assertIn("systemctl restart claper", log[0])
        self.assertIn("probe", log[0])
        self.assertIn("healthy again", log[0])
        self.assertNotIn("ln -sf", log[1])
        self.assertNotIn("systemctl restart claper", log[1])
        self.assertNotIn("probe", log[1])
        self.assertIn("Rollback failed", log[1])

    def test_libcrypto4_availability_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            current = Path(tmp) / "current"
            current.mkdir()
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            fake_ldconfig = bindir / "ldconfig"
            fake_ldconfig.write_text(
                "#!/usr/bin/env bash\nprintf '%s\\n' \"${FAKE_LDCONFIG_OUTPUT:-}\"\n",
                encoding="utf-8",
            )
            fake_ldconfig.chmod(0o755)
            path = f"{bindir}:{os.environ.get('PATH', '')}"
            for source in (self.installer, self.ct):
                fn = extract_fn(source, "claper_libcrypto4_available")
                for output, expected_ok in (
                    (
                        "libcrypto.so.3 (libc6,x86-64) => /lib/x86_64-linux-gnu/libcrypto.so.3",
                        False,
                    ),
                    (
                        "libcrypto.so.4 (libc6,x86-64) => /usr/local/lib/libcrypto.so.4",
                        True,
                    ),
                ):
                    with self.subTest(source=source[:40], output=output):
                        script = fn + "\nclaper_libcrypto4_available\n"
                        proc = run_shell(
                            script,
                            env={
                                "PATH": path,
                                "CLAPER_CURRENT_DIR": str(current),
                                "FAKE_LDCONFIG_OUTPUT": output,
                            },
                        )
                        self.assertEqual(proc.returncode == 0, expected_ok, proc.stderr)
            bundled = current / "lib" / "libcrypto.so.4"
            bundled.parent.mkdir(parents=True)
            bundled.write_text("stub", encoding="utf-8")
            fn = extract_fn(self.installer, "claper_libcrypto4_available")
            proc = run_shell(
                fn + "\nclaper_libcrypto4_available\n",
                env={
                    "PATH": path,
                    "CLAPER_CURRENT_DIR": str(current),
                    "FAKE_LDCONFIG_OUTPUT": "",
                },
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)

    # --- structural: ct + installer -----------------------------------

    def test_ct_bootstrap_slug_and_resources(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))
        self.assertIn('APP="Claper"', self.ct)
        self.assertGreater(
            next(i for i, line in enumerate(lines) if line == 'NSAPP="claper"'),
            lines.index("variables"),
        )
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        for token in (
            "export var_claper_base_url=",
            "export var_claper_host=",
            "export var_claper_port=",
            'var_cpu="${var_cpu:-2}"',
            'var_ram="${var_ram:-4096}"',
            'var_disk="${var_disk:-20}"',
            'var_os="${var_os:-debian}"',
            'var_version="${var_version:-13}"',
        ):
            self.assertIn(token, self.ct)

    def test_lockstep_helpers_match_scripts(self) -> None:
        for name in LOCKSTEP_FUNCTIONS:
            with self.subTest(function=name):
                self.assertEqual(
                    extract_fn(self.installer, name), extract_fn(self.ct, name)
                )

    def test_tap_install_pin_release_base_and_fail_closed(self) -> None:
        for token in (
            'CLAPER_VERSION="${CLAPER_VERSION:-3.3.0}"',
            'tap_pkg_install claper "$CLAPER_VERSION" "$TAP_ARCH"',
            "releases-shaped",
            "tap-pkg.func",
            "must be published first",
            "package=claper",
            "in flight",
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/claper-latest",
            "export TAP_RELEASE_BASE",
        ):
            self.assertIn(token, self.installer)
        self.assertNotIn("tap_pkg_install claper latest", self.installer)

    def test_ct_update_pins_exact_version_and_orders_migrate_probe(self) -> None:
        update = extract_fn(self.ct, "update_script")
        for token in (
            'local version="3.3.0"',
            'tap_pkg_update claper "$version" "${TAP_ARCH:-linux-x86_64}"',
            "claper-latest",
            "releases-shaped",
            "current_before",
            "current_after",
            "Tap update failed before activation",
            "claper_rollback_and_probe",
            "claper_run_migrate",
            "claper_wait_for_health",
        ):
            self.assertIn(token, update)
        self.assertNotIn("tap_pkg_update claper latest", update)
        self.assertLess(
            update.index('tap_pkg_update claper "$version"'),
            update.index("systemctl stop claper"),
        )
        self.assertLess(
            update.index("systemctl stop claper"),
            update.index("claper_run_migrate"),
        )
        self.assertLess(
            update.index("systemctl restart claper"),
            update.index("if claper_wait_for_health"),
        )
        self.assertGreaterEqual(update.count("claper_rollback_and_probe"), 4)
        self.assertGreaterEqual(self.ct.count("claper_wait_for_health"), 2)

    def test_postgres_provisioning_and_secret_preservation(self) -> None:
        for token in (
            'PG_VERSION="16" setup_postgresql',
            'PG_DB_NAME="claper"',
            'PG_DB_USER="claper"',
            'PG_DB_PASS="$claper_db_password"',
            'PG_DB_CREDS_FILE="$CLAPER_CREDS_FILE"',
            'CLAPER_ENV_FILE="/opt/claper/claper.env"',
            'CLAPER_CREDS_FILE="/root/claper-credentials.txt"',
            'CLAPER_VAR_DIR="/opt/claper/var/claper"',
            "openssl rand -hex 32",
            "openssl rand -base64 48",
            'chmod 600 "$CLAPER_ENV_FILE"',
            'chmod 600 "$CLAPER_CREDS_FILE"',
            "umask 077",
            "preserved; secrets not regenerated",
        ):
            self.assertIn(token, self.installer)
        seed_pos = self.installer.index(
            'msg_info "Seeding Claper service environment and PostgreSQL database"'
        )
        branch = self.installer[seed_pos:]
        self.assertLess(
            branch.index('if [[ -s "$CLAPER_ENV_FILE" ]]; then'),
            branch.index("claper_db_password="),
        )
        self.assertLess(
            branch.index('if [[ -s "$CLAPER_ENV_FILE" ]]; then'),
            branch.index("claper_secret_key_base="),
        )
        for name in ("install", "ct"):
            text = self.installer if name == "install" else self.ct
            self.assertNotIn('source "$CLAPER_ENV_FILE"', text)
            self.assertNotIn('. "$CLAPER_ENV_FILE"', text)
        secret_vars = (
            "claper_db_password",
            "claper_secret_key_base",
            "pg_db_password",
            "db_password",
            "secret_key_base",
            "database_url",
            "PG_DB_PASS",
            "ops_database_url",
            "ops_secret_key_base",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_host_tools_and_libcrypto_provider(self) -> None:
        deps = self.installer.split('msg_info "Installing Dependencies"')[1].split(
            "msg_ok"
        )[0]
        for pkg in (
            "ca-certificates",
            "curl",
            "ghostscript",
            "imagemagick",
            "jq",
            "libreoffice-impress",
            "openssl",
            "zstd",
        ):
            self.assertIn(pkg, deps)
        for probe_line in (
            "command -v gs",
            "command -v magick",
            "command -v convert",
            "command -v libreoffice",
            "command -v soffice",
        ):
            self.assertIn(probe_line, self.installer)
        provider = extract_fn(self.installer, "claper_ensure_libcrypto4")
        for token in (
            "CLAPER_LIBCRYPTO4_SRC",
            "libssl4",
            "CLAPER_LIBSSL4_VERSION",
            "CLAPER_LIBSSL4_SHA256",
            "libssl4_${CLAPER_LIBSSL4_VERSION}_amd64.deb",
            "sha256sum -c --status",
            "dpkg -i",
            "ldconfig",
            "claper_libcrypto4_available",
        ):
            self.assertIn(token, provider)
        self.assertIn('CLAPER_LIBSSL4_VERSION="4.0.4-1"', self.installer)
        self.assertIn(
            'CLAPER_LIBSSL4_SHA256="11f046ff43fafedcb6143605e2a4ccfb518fd590ddae43d52e8726db175dd60b"',
            self.installer,
        )

    def test_service_wiring_and_secret_isolation(self) -> None:
        for token in (
            "Environment=CLAPER_ENV_FILE=${CLAPER_ENV_FILE}",
            "Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin",
            "Environment=PRESENTATION_STORAGE_DIR=${CLAPER_VAR_DIR}",
            "Environment=PRESENTATION_STORAGE=local",
            "ExecStart=/usr/local/bin/claper start",
            "WorkingDirectory=${CLAPER_VAR_DIR}",
            "postgresql.service",
            "systemctl enable -q claper",
            "ln -sf /opt/claper/current/bin/claper /usr/local/bin/claper",
        ):
            self.assertIn(token, self.installer)
        self.assertNotIn("EnvironmentFile=", self.installer)
        unit = self.installer.split("/etc/systemd/system/claper.service")[1].split(
            "\nEOF"
        )[0]
        self.assertNotIn("DATABASE_URL", unit)
        self.assertNotIn("SECRET_KEY_BASE", unit)
        self.assertLess(
            self.installer.index("claper_run_migrate"),
            self.installer.index("claper_run_seed"),
        )
        self.assertLess(
            self.installer.index("claper_run_seed"),
            self.installer.index("systemctl enable -q claper"),
        )
        self.assertLess(
            self.installer.index("systemctl enable -q claper"),
            self.installer.index("if ! claper_wait_for_health"),
        )

    def test_probe_wiring_in_both_scripts(self) -> None:
        for text in (self.installer, self.ct):
            self.assertIn("SECONDS + 180", text)
            self.assertIn("--connect-timeout 2 --max-time 5", text)
            self.assertIn("claper_probe_url", text)
            self.assertNotIn('"http://${', text)

    def test_no_banner_agent_marker_or_local_paths(self) -> None:
        for label, text in (
            ("install", self.installer),
            ("ct", self.ct),
            ("catalog", self.meta_text),
        ):
            with self.subTest(file=label):
                self.assertNotIn("agent:ready", text)
                self.assertNotIn("figlet", text)
                self.assertNotIn("toilet", text)
                self.assertNotIn("/home/john", text)
                self.assertNotIn("file:///", text)

    # --- structural: catalog metadata ---------------------------------

    def test_catalog_metadata(self) -> None:
        meta = self.meta
        self.assertEqual(meta["slug"], "claper")
        self.assertEqual(meta["name"], "Claper")
        self.assertEqual(meta["type"], "ct")
        self.assertTrue(meta["updateable"])
        self.assertFalse(meta["privileged"])
        self.assertEqual(meta["interface_port"], 18041)
        self.assertEqual(meta["config_path"], "/opt/claper/claper.env")
        self.assertRegex(meta["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        self.assertEqual(meta["categories"], [0])
        self.assertEqual(
            meta["default_credentials"],
            {
                "username": "admin@claper.co",
                "password": "claper",
            },
        )
        method = meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/claper.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 2, "ram": 4096, "hdd": 20, "os": "Debian", "version": "13"},
        )
        notes = "\n".join(note["text"] for note in meta["notes"])
        for expected in (
            "admin@claper.co",
            "change that password",
            "SECRET_KEY_BASE",
            "PostgreSQL 16",
            "claper migrate",
            "claper seed",
            "18041",
            "loopback",
            "TLS",
            "reverse proxy",
            "BASE_URL",
            "restart",
            "Ghostscript",
            "ImageMagick",
            "LibreOffice",
            "libreoffice-impress",
            "PRESENTATION_STORAGE_DIR",
            "/opt/claper/var/claper/uploads",
            "libcrypto.so.4",
            "libssl4",
            "4.0.4-1",
            "checksum",
            "3.3.0",
            "claper-latest",
            "releases-shaped",
            "publish is in flight",
            "RELEASE_DISTRIBUTION=none",
            "RELEASE_COOKIE",
            "AGPL-3.0-only",
            "never orphan them",
        ):
            self.assertIn(expected, notes)
        for note in meta["notes"]:
            self.assertIn(note["type"], {"info", "warning"})


if __name__ == "__main__":
    unittest.main()

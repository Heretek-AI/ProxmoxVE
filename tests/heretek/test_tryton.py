#!/usr/bin/env python3
"""Regression tests for the Tryton LXC installer (issue #295).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone tryton package
    through ``tap_pkg_install tryton`` with an exact pin (8.2.5, the
    formula version), the per-package tryton-latest release base, and
    the fail-closed publication/relocation checks,
  * PostgreSQL 16 is provisioned through the core helpers with a
    generated tryton database/user password stored only in mode-0600
    files and never printed; existing config/env/passfile are preserved
    and never regenerated over,
  * the editable config lives at /opt/tryton/etc/trytond/trytond.conf
    outside the tap keg, is seeded once from the packaged sample (or
    fails closed when the sample is missing), points [web] root at the
    stable Sao tree and patches listen/uri/path, and the runtime env
    lives at /opt/tryton/tryton.env,
  * the admin password is generated once into a mode-0600 TRYTONPASSFILE
    and trytond-admin --all initializes the ir/res core database modules,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4
    addresses and 1-65535 ports; config parsing falls back safely,
  * install and update gate on a bounded GET / web probe and the update
    rolls back (once after activation) when the probe fails,
  * metadata fields match the ct defaults and document the standalone
    package gap honestly.

Behavioral tests extract single functions from the scripts and run
them under bash; the rest are structural assertions on the installer,
ct script, and JSON metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "tryton-install.sh"
CT = REPO_ROOT / "ct" / "tryton.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "tryton.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions
    whose awk/heredoc bodies contain braces balanced or nested intact.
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


class TrytonInstallerTests(unittest.TestCase):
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

    # --- behavioral: host/port validators -----------------------------

    def test_bind_validation(self) -> None:
        fn = _extract_function(self.installer, "tryton_bind_valid")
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
            '  if tryton_bind_valid "$b"; then echo "OK $b"; else echo "BAD $b"; fi\n'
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

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "tryton_port_valid")
        valid = ["1", "18062", "65535", "80"]
        invalid = ["", "0", "65536", "99999", "abc", "12 34", "8.2", "-1"]
        script = (
            "msg_error() { :; }\n"
            + fn
            + "\nwhile IFS= read -r p; do\n"
            + '  if tryton_port_valid TRYTON_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
            + "done\n"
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

    # --- behavioral: config parsing + probe host (installer & ct) ----

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "tryton_bind_valid",
                "tryton_config_listen",
                "tryton_config_bind",
                "tryton_config_port",
                "tryton_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "trytond.conf"
            config.write_text(config_content)
            script = (
                'TRYTON_DEFAULT_HOST="127.0.0.1"\n'
                + 'TRYTON_DEFAULT_PORT="18062"\n'
                + helpers
                + f'\nTRYTON_CONFIG_FILE="{config}"\n'
                + 'printf "bind=%s\\n" "$(tryton_config_bind)"\n'
                + 'printf "port=%s\\n" "$(tryton_config_port)"\n'
                + 'printf "host=%s\\n" "$(tryton_probe_host "$(tryton_config_bind)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_loopback_defaults(self) -> None:
        content = (
            "# Tryton server configuration (template).\n"
            "[web]\n"
            "listen = 127.0.0.1:18062\n"
            "root = /opt/tryton/current/share/tryton/sao\n\n"
            "[database]\n"
            "uri = postgresql://tryton:secret@127.0.0.1:5432/tryton\n"
            "path = /opt/tryton/var/trytond/db\n"
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(source, content)
                self.assertEqual(
                    out, {"bind": "127.0.0.1", "port": "18062", "host": "127.0.0.1"}
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        out = self._run_config_helpers(self.installer, "[web]\nlisten = 0.0.0.0:8536\n")
        self.assertEqual(out["host"], "127.0.0.1")
        self.assertEqual(out["bind"], "0.0.0.0")
        self.assertEqual(out["port"], "8536")
        out = self._run_config_helpers(
            self.installer, "[web]\nlisten = 192.168.31.10:18062\n"
        )
        self.assertEqual(out["host"], "192.168.31.10")
        self.assertEqual(out["bind"], "192.168.31.10")
        out = self._run_config_helpers(
            self.installer, "[web]\nlisten = localhost:18062\n"
        )
        self.assertEqual(out["host"], "127.0.0.1")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "[web]\nlisten = 127.0.0.1:99999\n",
            "[web]\nlisten = 127.0.0.1:0\n",
            "[web]\nlisten = 127.0.0.1:abc\n",
            "[web]\nlisten = not a host:18062\n",
            "[web]\nlisten = example.com:18062\n",
            "[database]\nlisten = 127.0.0.1:9999\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18062")
                if "not a host" in content or "example.com" in content or content == "":
                    self.assertEqual(out["bind"], "127.0.0.1")
                if content.startswith("[database]"):
                    self.assertEqual(out["bind"], "127.0.0.1")

    # --- behavioral: config / env / passfile seeding ------------------

    _SAMPLE = """# Tryton server configuration (template).
# Editable copy: /home/linuxbrew/.linuxbrew/etc/trytond/trytond.conf

[web]
# Loopback tap port (upstream default: localhost:8000).
listen = 127.0.0.1:18062
# Bundled Sao web client, served by trytond itself.
root = /home/linuxbrew/.linuxbrew/opt/tryton/share/tryton/sao

[database]
# External PostgreSQL is the production path.
uri = postgresql://tryton:change-me@127.0.0.1:5432/tryton?sslmode=disable
# Filestore (and SQLite database files) live here.
path = /home/linuxbrew/.linuxbrew/var/trytond/db
language = en
"""

    def _run_seed(
        self, sample_content: str | None, host: str = "127.0.0.1"
    ) -> tuple[str, int, str, int]:
        helpers = "\n".join(
            _extract_function(self.installer, name)
            for name in ("tryton_patch_config", "tryton_seed_config")
        )
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "opt" / "tryton" / "etc" / "trytond" / "trytond.conf"
            var_dir = Path(tmp) / "opt" / "tryton" / "var"
            db_dir = var_dir / "trytond" / "db"
            sample_arg = "()"
            if sample_content is not None:
                sample = Path(tmp) / "sample.conf"
                sample.write_text(sample_content)
                sample_arg = f'("{sample}")'
            script = (
                helpers
                + f'\nTRYTON_CONFIG_FILE="{config}"\n'
                + f'TRYTON_VAR_DIR="{var_dir}"\n'
                + f'TRYTON_DB_DIR="{db_dir}"\n'
                + f'TRYTON_SAO_ROOT="{tmp}/opt/tryton/current/share/tryton/sao"\n'
                + f"TRYTON_SAMPLE_CONFIGS={sample_arg}\n"
                + f'TRYTON_HOST="{host}"\n'
                + 'TRYTON_PORT="18062"\n'
                + 'tryton_seed_config "deadbeefcafe1234"\n'
            )
            result = self.run_bash(script)
            if result.returncode != 0:
                return "", 0, result.stderr, 0
            content = config.read_text()
            mode = stat.S_IMODE(config.stat().st_mode)
            dir_mode = stat.S_IMODE(db_dir.stat().st_mode)
            return content, mode, "", dir_mode

    def test_seed_from_sample_patches_values(self) -> None:
        content, mode, err, dir_mode = self._run_seed(self._SAMPLE)
        self.assertEqual(err, "")
        self.assertIn("listen = 127.0.0.1:18062", content)
        self.assertNotIn("root = /home/linuxbrew", content)
        self.assertIn("root = ", content)
        self.assertIn("/opt/tryton/current/share/tryton/sao", content)
        self.assertNotIn("change-me", content)
        self.assertIn(
            "uri = postgresql://tryton:deadbeefcafe1234@127.0.0.1:5432/tryton?sslmode=disable",
            content,
        )
        self.assertNotIn("path = /home/linuxbrew", content)
        self.assertIn("path = ", content)
        self.assertIn("language = en", content)
        self.assertEqual(mode, 0o600)
        self.assertEqual(dir_mode, 0o700)

    def test_seed_without_sample_fails_closed(self) -> None:
        content, mode, err, _dir_mode = self._run_seed(None)
        self.assertEqual(content, "")
        self.assertEqual(mode, 0)
        self.assertIn("sample config not found", err)

    def test_seed_honours_wildcard_and_lan_bind(self) -> None:
        content, mode, err, _dir_mode = self._run_seed(self._SAMPLE, host="0.0.0.0")
        self.assertEqual(err, "")
        self.assertIn("listen = 0.0.0.0:18062", content)
        self.assertEqual(mode, 0o600)

    def test_env_file_seeded_once_and_preserved(self) -> None:
        fn = _extract_function(self.installer, "tryton_seed_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "tryton.env"
            config_file = Path(tmp) / "trytond.conf"
            script = (
                fn
                + f'\nTRYTON_ENV_FILE="{env_file}"\n'
                + f'TRYTON_CONFIG_FILE="{config_file}"\n'
                + "tryton_seed_env_file\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"TRYTON_CONFIG_FILE={config_file}", env_file.read_text())
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            # Operator edits survive a second call.
            env_file.write_text("OPERATOR_EDIT=keep-me\n")
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(env_file.read_text(), "OPERATOR_EDIT=keep-me\n")

    def test_admin_passfile_generated_once_and_preserved(self) -> None:
        fn = _extract_function(self.installer, "tryton_seed_admin_passfile")
        with tempfile.TemporaryDirectory() as tmp:
            passfile = Path(tmp) / "tryton-admin.pass"
            marker = Path(tmp) / ".initialized"
            script = (
                fn
                + f'\nTRYTON_ADMIN_PASSFILE="{passfile}"\n'
                + f'TRYTON_INIT_MARKER="{marker}"\n'
                + "tryton_seed_admin_passfile\n"
                + 'printf "rc=%s\\n" "$?"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("rc=0", result.stdout)
            first = passfile.read_text()
            self.assertRegex(first, r"^[0-9a-f]{48}\n$")
            self.assertEqual(stat.S_IMODE(passfile.stat().st_mode), 0o600)
            # Existing passfile preserved, never regenerated.
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(passfile.read_text(), first)
            # Database initialized but passfile missing fails closed (rc 2).
            passfile.unlink()
            marker.write_text("")
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("rc=2", result.stdout)
            self.assertFalse(passfile.exists())

    # --- behavioral: launcher runtime path check ----------------------

    def _run_launcher_check(self, launcher_content: str) -> int:
        fn = _extract_function(self.installer, "tryton_launcher_vars_check")
        with tempfile.TemporaryDirectory() as tmp:
            launcher = Path(tmp) / "trytond"
            launcher.write_text(launcher_content)
            script = (
                fn
                + f'\ntryton_launcher_vars_check "{launcher}"\n'
                + 'printf "rc=%s\\n" "$?"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        match = re.search(r"rc=(\d+)", result.stdout)
        self.assertIsNotNone(match, result.stdout)
        return int(match.group(1))

    def test_launcher_vars_check_fails_on_missing_absolute_path(self) -> None:
        content = (
            "#!/usr/bin/env bash\n"
            'TRYTOND_PYTHON="/nonexistent/brew/opt/python@3.13/bin/python3.13"\n'
            'TRYTOND_LIBPQ_LIB="/nonexistent/brew/opt/libpq/lib"\n'
            'TRYTOND_XMLSEC1_BIN="/nonexistent/brew/opt/libxmlsec1/bin/xmlsec1"\n'
        )
        self.assertEqual(self._run_launcher_check(content), 1)

    def test_launcher_vars_check_accepts_relocated_commands(self) -> None:
        for content in (
            'TRYTOND_PYTHON="python3.13"\nTRYTOND_LIBPQ_LIB=""\nTRYTOND_XMLSEC1_BIN="xmlsec1"\n',
            'TRYTOND_PYTHON="/bin/sh"\nTRYTOND_LIBPQ_LIB=""\nTRYTOND_XMLSEC1_BIN="/bin/sh"\n',
        ):
            with self.subTest(content=content):
                self.assertEqual(self._run_launcher_check(content), 0)

    # --- behavioral: probe URL + bounds -------------------------------

    def test_probe_uses_loopback_or_schemeless_url_and_bounds(self) -> None:
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18062/"),
            ("0.0.0.0", "http://127.0.0.1:18062/"),
            ("localhost", "http://127.0.0.1:18062/"),
            ("192.168.31.10", "192.168.31.10:18062/"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "tryton_bind_valid",
                    "tryton_config_listen",
                    "tryton_config_bind",
                    "tryton_config_port",
                    "tryton_probe_host",
                    "tryton_health_once",
                    "tryton_wait_for_web",
                )
            )
            for bind, expected_url in cases:
                with self.subTest(source=name, bind=bind):
                    with tempfile.TemporaryDirectory() as tmp:
                        config = Path(tmp) / "trytond.conf"
                        config.write_text(f"[web]\nlisten = {bind}:18062\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            'TRYTON_DEFAULT_HOST="127.0.0.1"\n'
                            + 'TRYTON_DEFAULT_PORT="18062"\n'
                            + helpers
                            + f'\nTRYTON_CONFIG_FILE="{config}"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '200'; }\n"
                            + "tryton_wait_for_web\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    self.assertIn("--proto", args)
                    self.assertIn("=http", args)
                    self.assertIn("--max-time", args)
                    self.assertIn("--connect-timeout", args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    # --- behavioral: link commands helper -----------------------------

    def test_link_commands_links_all_packaged_commands(self) -> None:
        fn = _extract_function(self.installer, "tryton_link_commands")
        script = (
            fn
            + "\nln() { printf 'ln %s\\n' \"$*\"; }\n"
            + "TRYTON_COMMANDS=(trytond trytond-admin trytond-console trytond-cron trytond-stat trytond-worker)\n"
            + "tryton_link_commands\n"
        )
        result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        for cmd in (
            "trytond",
            "trytond-admin",
            "trytond-console",
            "trytond-cron",
            "trytond-stat",
            "trytond-worker",
        ):
            self.assertIn(f"/opt/tryton/current/bin/{cmd}", result.stdout)
            self.assertIn(f"/usr/local/bin/{cmd}", result.stdout)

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
        self.assertIn('NSAPP="tryton"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_tryton_host=", self.ct)
        self.assertIn("export var_tryton_port=", self.ct)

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
        self.assertIn('TRYTON_VERSION="${TRYTON_VERSION:-8.2.5}"', self.installer)
        self.assertIn(
            'tap_pkg_install tryton "$TRYTON_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("tryton-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published/relocated.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=tryton", self.installer)
        self.assertIn("standalone relocation", self.installer)
        self.assertIn("trytond --version", self.installer)
        self.assertIn("python3.13", self.installer)

    def test_ct_update_uses_pinned_version_and_rollback_probe(self) -> None:
        self.assertIn("tryton-latest", self.ct)
        self.assertIn('local version="8.2.5"', self.ct)
        self.assertIn(
            'tap_pkg_update tryton "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback tryton", self.ct)
        self.assertGreaterEqual(self.ct.count("tryton_wait_for_web"), 3)

    def test_postgresql16_core_helpers_and_host_deps(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="tryton"', self.installer)
        self.assertIn('PG_DB_USER="tryton"', self.installer)
        self.assertIn('PG_DB_PASS="$tryton_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$TRYTON_DB_CREDS_FILE"', self.installer)
        self.assertIn("/root/tryton-db-credentials.txt", self.installer)
        for dep in ("libpq5", "libxmlsec1", "xmlsec1", "python3.13", "zstd"):
            self.assertIn(dep, self.installer)

    def test_admin_init_and_passfile(self) -> None:
        self.assertIn("TRYTON_ADMIN_PASSFILE", self.installer)
        self.assertIn("/opt/tryton/tryton-admin.pass", self.installer)
        self.assertIn("openssl rand -hex 24", self.installer)
        self.assertIn(
            'TRYTONPASSFILE="$TRYTON_ADMIN_PASSFILE" trytond-admin -c "$TRYTON_CONFIG_FILE" -d tryton --all --email admin@example.com --password',
            self.installer,
        )
        self.assertIn("admin password not regenerated", self.installer)
        self.assertIn("TRYTON_INIT_MARKER", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn('chmod 600 "$TRYTON_CONFIG_FILE"', self.installer)
        self.assertIn('chmod 600 "$TRYTON_DB_CREDS_FILE"', self.installer)
        self.assertIn('chmod 600 "$TRYTON_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$TRYTON_ADMIN_PASSFILE"', self.installer)
        # Existing config preserved, database password never regenerated.
        self.assertIn("database password not regenerated", self.installer)
        # No msg_* line may interpolate a password value.
        secret_vars = ("tryton_db_password", "db_password", "PG_DB_PASS")
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_config_and_env_paths_stable_outside_keg(self) -> None:
        self.assertIn(
            'TRYTON_CONFIG_FILE="/opt/tryton/etc/trytond/trytond.conf"', self.installer
        )
        self.assertIn(
            'TRYTON_CONFIG_FILE="/opt/tryton/etc/trytond/trytond.conf"', self.ct
        )
        self.assertIn('TRYTON_ENV_FILE="/opt/tryton/tryton.env"', self.installer)
        self.assertIn('TRYTON_ENV_FILE="/opt/tryton/tryton.env"', self.ct)
        self.assertIn("/opt/tryton/current/share/tryton/trytond.conf", self.installer)
        self.assertIn("/opt/tryton/current/etc/trytond/trytond.conf", self.installer)
        self.assertIn("/opt/tryton/current/share/tryton/sao", self.installer)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${TRYTON_ENV_FILE}", self.installer)
        self.assertIn(
            "ExecStart=/usr/local/bin/trytond -c ${TRYTON_CONFIG_FILE}",
            self.installer,
        )
        self.assertIn(
            'ln -sf "/opt/tryton/current/bin/${cmd}" "/usr/local/bin/${cmd}"',
            self.installer,
        )
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q tryton", self.installer)

    # --- structural: probe bounded ------------------------------------

    def test_probe_bounded_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("tryton_wait_for_web", text, name)
            self.assertIn("--max-time 5", text, name)
            self.assertIn("--connect-timeout 2", text, name)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "tryton")
        self.assertEqual(self.meta["name"], "Tryton")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18062)
        self.assertEqual(self.meta["config_path"], "/opt/tryton/tryton.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        self.assertIn(25, self.meta["categories"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/tryton.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 20)
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("admin@example.com", notes)
        self.assertIn("trytond-admin", notes)
        self.assertIn("PostgreSQL", notes)
        self.assertIn("18062", notes)
        self.assertIn("/opt/tryton/tryton.env", notes)
        self.assertIn("tryton-admin.pass", notes)
        self.assertIn("TLS", notes)
        self.assertIn("bottle-only", notes)
        self.assertIn("8.2.5", notes)
        self.assertIn("GPL-3.0-or-later", notes)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the Psono LXC installer (issue #468).

Covers the contract the installer and updater must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install psono`` with an exact version pin (default 7.5.16,
    the formula-pinned version) and the per-package psono-latest release
    base, failing closed until the artifact is published,
  * CPython 3.14 is provisioned via setup_uv and placed on PATH as
    python3.14 (the packaged wheels and compiled scrypt extension are
    cp314 builds and the launcher refuses other minors),
  * PostgreSQL 16 is provisioned through the core helpers with generated
    pgcrypto + ltree extensions, a generated psono role password and six
    Psono server secrets written once into mode-0600 files (never printed,
    never regenerated over an existing env file),
  * the editable Psono settings file is seeded once from the keg sample
    (mode 0600), patching HOST_URL and ALLOWED_DOMAINS only on the fresh
    copy and preserving operator edits,
  * migrations run through the launcher with the env file parsed verbatim
    (so the bcrypt salt's ``$`` characters are not shell-expanded), and
  * install/update gate on the bounded loopback GET /healthcheck/ probe;
    the update pins the exact version (releases-shaped manifest
    limitation) and rolls back when migration, restart or probe fails.

Behavioral tests extract single functions from the scripts and run them
under bash with temp files/stubs; the rest are structural assertions on
the installer, ct script, catalog JSON and Homebrew formula metadata.
Requires: bash, python3.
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
INSTALLER = REPO_ROOT / "install" / "psono-install.sh"
CT = REPO_ROOT / "ct" / "psono.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "psono.json"
FORMULA = REPO_ROOT / ".." / "psono-tap" / "Formula" / "psono.rb"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}(")
    )
    if line_brace_style(lines[start]):
        pass
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0 and "{" in "\n".join(out):
            break
    return "\n".join(out)


def line_brace_style(line: str) -> bool:  # pragma: no cover - helper clarity
    return line.rstrip().endswith("{")


class PsonoInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, *, env_extra: dict | None = None) -> subprocess.CompletedProcess:
        env = None
        if env_extra is not None:
            import os

            env = os.environ.copy()
            env.update(env_extra)
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            env=env,
        )

    # --- behavioral: env parsing + probe host ------------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "psono_env_value",
                "psono_env_host",
                "psono_env_port",
                "psono_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as td:
            env_file = Path(td) / "psono.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nPSONO_ENV_FILE="{env_file}"\n'
                + "PSONO_HOST=127.0.0.1\n"
                + "PSONO_PORT=18115\n"
                + 'printf "host=%s\\n" "$(psono_env_host)"\n'
                + 'printf "port=%s\\n" "$(psono_env_port)"\n'
                + 'printf "probe=%s\\n" "$(psono_probe_host "$(psono_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_parser_last_value_wins_and_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "PSONO_HOST=10.0.0.1\nPSONO_HOST=127.0.0.2\n"
                    "PSONO_PORT=19999\nPSONO_PORT=18116\n",
                )
                self.assertEqual(out, {
                    "host": "127.0.0.2",
                    "port": "18116",
                    "probe": "127.0.0.1",
                })
                for content in (
                    "PSONO_HOST=bad host\nPSONO_PORT=notaport\n",
                    "PSONO_HOST=::1\nPSONO_PORT=99999\n",
                    "",
                ):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18115", (name, content))
                out = self._run_env_helpers(source, "PSONO_HOST=0.0.0.0\nPSONO_PORT=18115\n")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_env_helpers(source, "PSONO_HOST=localhost\n")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_env_helpers(source, "PSONO_HOST=::1\n")
                self.assertEqual(out["probe"], "[::1]")

    # --- behavioral: host/port validators ---------------------------

    def test_host_and_port_validation(self) -> None:
        host_fn = _extract_function(self.installer, "psono_host_valid")
        port_fn = _extract_function(self.installer, "psono_port_valid")
        script = (
            "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
            + host_fn
            + "\n"
            + port_fn
            + "\nwhile IFS= read -r pair; do\n"
            + '  case "$pair" in\n'
            + '    host:*) if psono_host_valid "${pair#host:}"; then echo "OK $pair"; else echo "BAD $pair"; fi ;;\n'
            + '    port:*) if psono_port_valid PSONO_PORT "${pair#port:}"; then echo "OK $pair"; else echo "BAD $pair"; fi ;;\n'
            + "  esac\n"
            + "done\n"
        )
        valid_hosts = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid_hosts = [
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
        valid_ports = ["1", "80", "18115", "65535"]
        invalid_ports = ["0", "65536", "18115x", "-1", " 18115", ""]
        cases = [f"host:{h}" for h in valid_hosts + invalid_hosts]
        cases += [f"port:{p}" for p in valid_ports + invalid_ports]
        result = subprocess.run(
            ["bash", "-c", script],
            input="\n".join(cases) + "\n",
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        for host in valid_hosts:
            self.assertIn(f"OK host:{host}", lines)
        for host in invalid_hosts:
            self.assertIn(f"BAD host:{host}", lines)
        for port in valid_ports:
            self.assertIn(f"OK port:{port}", lines)
        for port in invalid_ports:
            self.assertIn(f"BAD port:{port}", lines)

    # --- behavioral: settings seeding -------------------------------

    _SAMPLE = (
        "# upstream sample\n"
        "HOST_URL: 'http://example.com'\n"
        "ALLOWED_HOSTS: ['*']\n"
        "ALLOWED_DOMAINS: ['example.com']\n"
        "SECRET_KEY: 'SOME SUPER SECRET KEY'\n"
    )

    def test_seed_settings_once_and_preserve_edits(self) -> None:
        seed_fn = _extract_function(self.installer, "psono_seed_settings")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sample = tmp / "sample.yaml"
            sample.write_text(self._SAMPLE, encoding="utf-8")
            target = tmp / "home" / ".psono_server" / "settings.yaml"
            script = (
                "set -u\n"
                + seed_fn
                + f"\npsono_seed_settings '{sample}' '{target}' 'http://127.0.0.1:18115'\n"
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            seeded = target.read_text(encoding="utf-8")
            self.assertIn("HOST_URL: 'http://127.0.0.1:18115'", seeded)
            self.assertIn("ALLOWED_DOMAINS: ['*']", seeded)
            self.assertIn("SECRET_KEY: 'SOME SUPER SECRET KEY'", seeded)
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertEqual(target.parent.stat().st_mode & 0o777, 0o700)

            # Operator edits are preserved and never overwritten; the mode
            # is re-enforced to 0600.
            target.write_text("HOST_URL: 'https://pass.example.com'\n", encoding="utf-8")
            target.chmod(0o644)
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                target.read_text(encoding="utf-8"),
                "HOST_URL: 'https://pass.example.com'\n",
            )
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)

            # Missing sample fails closed without creating the target.
            missing_target = tmp / "missing" / "settings.yaml"
            result = self.run_bash(
                "set -u\n"
                + seed_fn
                + f"\npsono_seed_settings '{tmp / 'nope.yaml'}' '{missing_target}' 'http://127.0.0.1:18115'\n"
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("packaged settings sample not found", result.stderr)
            self.assertFalse(missing_target.exists())

    # --- behavioral: migration env parsing --------------------------

    def _run_migrations(self, source: str, env_content: str) -> subprocess.CompletedProcess:
        fn = _extract_function(source, "psono_run_migrations")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            env_file = tmp / "psono.env"
            env_file.write_text(env_content, encoding="utf-8")
            out_file = tmp / "launcher.out"
            launcher = tmp / "psono-stub"
            launcher.write_text(
                "#!/usr/bin/env bash\n"
                "{\n"
                '  printf "args=%s\\n" "$*"\n'
                '  printf "home=%s\\n" "${PSONO_HOME:-}"\n'
                '  printf "salt=%s\\n" "${PSONO_EMAIL_SECRET_SALT:-}"\n'
                '  printf "db=%s\\n" "${PSONO_DATABASE_URL:-}"\n'
                f'}} > "{out_file}"\n',
                encoding="utf-8",
            )
            launcher.chmod(0o755)
            script = (
                "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n"
                + fn
                + f'\nPSONO_ENV_FILE="{env_file}"\n'
                + f"psono_run_migrations '{launcher}'\n"
            )
            result = self.run_bash(script)
            if out_file.exists():
                result.stdout += out_file.read_text(encoding="utf-8")
        return result

    def test_run_migrations_exports_env_values_verbatim(self) -> None:
        env_content = (
            "# comment\n"
            "\n"
            "PSONO_HOME=/opt/psono\n"
            "PSONO_EMAIL_SECRET_SALT=$2b$12$XUG.sKxC2jmkUvWQjg53.e\n"
            "PSONO_DATABASE_URL=postgresql://psono:secret@127.0.0.1:5432/psono\n"
        )
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                result = self._run_migrations(source, env_content)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("args=migrate", result.stdout)
                self.assertIn("home=/opt/psono", result.stdout)
                self.assertIn(
                    "salt=$2b$12$XUG.sKxC2jmkUvWQjg53.e",
                    result.stdout,
                    "the bcrypt salt must reach Psono verbatim (no shell expansion)",
                )
                self.assertIn(
                    "db=postgresql://psono:secret@127.0.0.1:5432/psono",
                    result.stdout,
                )
        # Invalid lines/keys fail closed before the launcher runs.
        for env_content in (
            "PSONO_HOME=/opt/psono\nbroken-line\n",
            "PSONO_HOME=/opt/psono\n1BAD=value\n",
        ):
            result = self._run_migrations(self.installer, env_content)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("args=migrate", result.stdout)

    # --- behavioral: health probe -----------------------------------

    def test_health_once_checks_status_and_healthy_tokens(self) -> None:
        fn = _extract_function(self.installer, "psono_health_once")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            curl = bin_dir / "curl"
            curl.write_text(
                "#!/usr/bin/env bash\n"
                'printf "%s\\n%s" "${FAKE_BODY:-}" "${FAKE_CODE:-000}"\n',
                encoding="utf-8",
            )
            curl.chmod(0o755)
            script = (
                fn
                + "\npsono_health_once http://127.0.0.1:18115/healthcheck/\n"
            )
            ok = self.run_bash(
                script,
                env_extra={
                    "PATH": f"{bin_dir}:{Path('/usr/bin')}",
                    "FAKE_CODE": "200",
                    "FAKE_BODY": '{"db_read":{"healthy":true},"db_sync":{"healthy":true},"time_sync":{"healthy":true}}',
                },
            )
            self.assertEqual(ok.returncode, 0, ok.stderr)
            for code, body in (
                ("400", '{"db_read":{"healthy":true},"db_sync":{"healthy":false}}'),
                ("200", '{"db_read":{"healthy":false}}'),
                ("200", ""),
            ):
                bad = self.run_bash(
                    script,
                    env_extra={
                        "PATH": f"{bin_dir}:{Path('/usr/bin')}",
                        "FAKE_CODE": code,
                        "FAKE_BODY": body,
                    },
                )
                self.assertNotEqual(bad.returncode, 0, (code, body))
        # Bounded probe options and deadline are present in both scripts.
        for source in (self.installer, self.ct):
            self.assertIn("--max-time 5", source)
            self.assertIn("--connect-timeout 2", source)
            self.assertIn("/healthcheck/", source)
            self.assertIn("SECONDS + 180", source)
            self.assertIn("psono_health_once", source)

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
        self.assertIn('NSAPP="psono"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_psono_host=", self.ct)
        self.assertIn("export var_psono_port=", self.ct)
        self.assertIn('APP="Psono"', self.ct)
        self.assertIn("header_info \"$APP\"", self.ct)
        self.assertIn("variables", self.ct)
        self.assertLess(self.ct.index("variables"), self.ct.index('NSAPP="psono"'))
        self.assertIn("motd_ssh", self.installer)
        self.assertIn("customize", self.installer)
        self.assertIn("cleanup_lxc", self.installer)

    def test_no_agent_ready_or_banner_block(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    # --- structural: installer --------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('PSONO_VERSION="${PSONO_VERSION:-7.5.16}"', self.installer)
        self.assertIn(
            'tap_pkg_install psono "$PSONO_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("psono-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("Tap install of psono failed", self.installer)
        self.assertIn("--proto '=https'", self.installer)

    def test_python314_and_postgres_extensions(self) -> None:
        self.assertIn('PYTHON_VERSION="3.14" setup_uv', self.installer)
        self.assertIn("uv python find 3.14", self.installer)
        self.assertIn("ln -sf \"$psono_python_bin\" /usr/local/bin/python3.14", self.installer)
        self.assertIn('if [[ "$psono_python_minor" != "3.14" ]]', self.installer)
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="psono" PG_DB_USER="psono"', self.installer)
        self.assertIn('PG_DB_EXTENSIONS="pgcrypto,ltree"', self.installer)
        self.assertIn("setup_postgresql_db", self.installer)
        # The launcher python path is checked after activation.
        self.assertIn("PSONO_PYTHON", self.installer)
        self.assertIn("psono_launcher_python", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertGreaterEqual(self.installer.count("openssl rand -hex 32"), 3)
        self.assertIn("bcrypt.gensalt().decode()", self.installer)
        self.assertIn("PrivateKey.generate()", self.installer)
        self.assertIn('PSONO_SECRET_KEY=', self.installer)
        self.assertIn('PSONO_ACTIVATION_LINK_SECRET=', self.installer)
        self.assertIn('PSONO_DB_SECRET=', self.installer)
        self.assertIn('PSONO_EMAIL_SECRET_SALT=', self.installer)
        self.assertIn('PSONO_PRIVATE_KEY=', self.installer)
        self.assertIn('PSONO_PUBLIC_KEY=', self.installer)
        self.assertIn('PSONO_DATABASE_URL=', self.installer)
        self.assertIn('chmod 600 "$PSONO_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$PSONO_CREDS_FILE"', self.installer)
        self.assertIn("/root/psono-credentials.txt", self.installer)
        self.assertIn("Existing ${PSONO_ENV_FILE} preserved; secrets not regenerated", self.installer)
        self.assertIn("never printed", self.installer)
        # The env file is parsed verbatim, never sourced/evaluated.
        self.assertNotIn('source "$PSONO_ENV_FILE"', self.installer)
        self.assertNotIn('. "$PSONO_ENV_FILE"', self.installer)
        # No msg_* line may interpolate a secret variable.
        secret_vars = (
            "psono_db_password",
            "psono_secret_key",
            "psono_activation_secret",
            "psono_db_secret",
            "psono_email_salt",
            "psono_private_key",
            "psono_public_key",
            "psono_database_url",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(f"${var}", line, line)
        for line in self.ct.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(f"${var}", line, line)

    def test_settings_and_state_outside_versioned_keg(self) -> None:
        self.assertIn('PSONO_ENV_FILE="/opt/psono/psono.env"', self.installer)
        self.assertIn('PSONO_SETTINGS_FILE="/opt/psono/.psono_server/settings.yaml"', self.installer)
        self.assertIn(
            'PSONO_SAMPLE_SETTINGS="/opt/psono/current/share/psono/settings.yaml"',
            self.installer,
        )
        self.assertNotIn("versions/", self.installer.split("PSONO_ENV_FILE=")[1].splitlines()[0])
        self.assertIn("chmod 700", self.installer)
        self.assertIn("umask 077", self.installer)

    def test_service_unit_and_probe(self) -> None:
        self.assertIn("EnvironmentFile=${PSONO_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/psono", self.installer)
        self.assertIn("After=network-online.target postgresql.service", self.installer)
        self.assertIn("systemctl enable -q psono", self.installer)
        self.assertIn("psono_wait_for_health", self.installer)
        self.assertIn("psono_run_migrations /opt/psono/current/bin/psono", self.installer)
        self.assertIn("psono manage createuser", self.installer)

    # --- structural: update path ------------------------------------

    def test_update_pins_exact_version_and_rolls_back(self) -> None:
        self.assertIn('local version="7.5.16"', self.ct)
        self.assertIn(
            'tap_pkg_update psono "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("tap_pkg_rollback psono", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        update_body = self.ct.split("function update_script()", 1)[1]
        self.assertIn("psono_run_migrations /opt/psono/current/bin/psono", update_body)
        self.assertLess(
            update_body.index("psono_wait_for_health"),
            update_body.index("Updated successfully!"),
        )
        # Download/swap happens before the first stop/restart in the flow.
        self.assertLess(
            update_body.index("tap_pkg_update psono"),
            update_body.index("systemctl stop psono"),
        )
        # releases-shaped manifest pins exact version; latest fails closed.
        self.assertIn("releases-shaped", update_body)
        self.assertIn("psono-latest", self.ct)
        # CPython minor guard in updater.
        self.assertIn('if [[ "$python_minor" != "3.14" ]]', self.ct)

    # --- structural: metadata ---------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["name"], "Psono")
        self.assertEqual(self.meta["slug"], "psono")
        self.assertEqual(self.meta["categories"], [6])
        self.assertEqual(self.meta["date_created"], "2026-12-16")
        self.assertEqual(self.meta["type"], "ct")
        self.assertEqual(self.meta["interface_port"], 18115)
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["config_path"], "/opt/psono/psono.env")
        self.assertEqual(
            self.meta["install_methods"][0]["script"], "ct/psono.sh"
        )
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(
            resources,
            {"cpu": 2, "ram": 2048, "hdd": 16, "os": "Debian", "version": "13"},
        )
        self.assertEqual(
            self.meta["default_credentials"], {"username": None, "password": None}
        )
        notes = " ".join(note["text"] for note in self.meta["notes"])
        for needle in (
            "no user account is seeded",
            "psono manage createuser",
            "/opt/psono/psono.env",
            "/root/psono-credentials.txt",
            "mode 0600",
            "never printed",
            "127.0.0.1:18115",
            "TLS reverse proxy",
            "psono-client",
            "not bundled",
            "tap_pkg_update",
            "7.5.16",
            "releases-shaped",
            "fails closed",
            "Apache-2.0",
        ):
            self.assertIn(needle, notes)
        self.assertEqual(
            {note["type"] for note in self.meta["notes"]}, {"info", "warning"}
        )


if __name__ == "__main__":
    unittest.main()

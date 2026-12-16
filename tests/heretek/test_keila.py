#!/usr/bin/env python3
"""Regression tests for the Keila LXC installer (issue #281).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned
    so ``variables()`` cannot derive a slug that misses the install
    script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install keila`` with an exact version pin (default
    0.40.2, the formula-pinned version) and the per-package
    ``keila-latest`` release base, failing closed until the artifact is
    published; ``latest`` is refused because the per-package manifest is
    releases-shaped,
  * PostgreSQL 16 is provisioned through the core helpers with a
    generated ``keila`` database/user password, and the host
    libstdc++6 dependency for the bundled Erlang runtime is installed,
  * DB_URL, SECRET_KEY_BASE, and the seeded root account password are
    generated once into mode-0600 files and are never printed; an
    existing env file is preserved, never regenerated over,
  * uploads and the Erlang cookie live under the stable
    ``/opt/keila/var/keila`` path (KEILA_VAR) outside the versioned tap
    keg, and the installer runs Keila.ReleaseTasks.init() once while
    the updater runs Keila.ReleaseTasks.migrate() after each swap,
  * install and update gate on a bounded ``GET /auth/login`` probe and
    the update rolls back (once) when migration, restart, or probe
    fails after a swap,
  * Keila has no host knob upstream, so PORT binds all interfaces and
    the installer documents the TLS reverse-proxy warning,
  * port, URL host, and version validation reject malformed values.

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
INSTALLER = REPO_ROOT / "install" / "keila-install.sh"
CT = REPO_ROOT / "ct" / "keila.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "keila.json"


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


class KeilaInstallerTests(unittest.TestCase):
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

    # --- behavioral: port / host / version validators ----------------

    def test_port_validation(self) -> None:
        fn = _extract_function(self.installer, "keila_port_valid")
        valid = ["1", "80", "18040", "65535"]
        invalid = ["", "0", "65536", "99999", "abc", "-1", "80 80", "18040.0"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if keila_port_valid "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    def test_url_host_validation_is_per_label(self) -> None:
        fn = _extract_function(self.installer, "keila_url_host_valid")
        valid = ["localhost", "keila.local", "keila.example.com", "a", "ab", "a.b"]
        invalid = [
            "-bad.com",
            "bad-.com",
            "bad.-com",
            "bad..com",
            "bad_host",
            "https://x.com",
            "x.com/p",
            "x .com",
            "a-",
            "-a",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if keila_url_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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

    def test_version_validation_refuses_latest_and_traversal(self) -> None:
        fn = _extract_function(self.installer, "keila_version_valid")
        valid = ["0.40.2", "1.2.3", "0.40.2-rc1", "10.0.0"]
        invalid = [
            "latest",
            "",
            "..",
            "0.40.2/evil",
            "../0.40.2",
            "a b",
            "-0.40.2",
            "10.0.0+build",
        ]
        script = fn + (
            "\nwhile IFS= read -r v; do\n"
            '  if keila_version_valid "$v"; then echo "OK $v"; else echo "BAD $v"; fi\n'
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
        for version in valid:
            self.assertIn(f"OK {version}", lines)
        for version in invalid:
            self.assertIn(f"BAD {version}", lines)

    # --- behavioral: env helpers + probe ------------------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in ("keila_env_value", "keila_env_port")
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "keila.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nKEILA_ENV_FILE="{env_file}"\n'
                + 'KEILA_DEFAULT_PORT="18040"\n'
                + 'printf "port=%s\\n" "$(keila_env_port)"\n'
                + 'printf "host=%s\\n" "$(keila_env_value URL_HOST)"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_port_last_value_wins_and_operator_value_honoured(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "PORT=18099\nPORT=18040\nURL_HOST=news.example.com\n",
                )
                self.assertEqual(out["port"], "18040")
                self.assertEqual(out["host"], "news.example.com")

    def test_env_port_malformed_falls_back_to_registry_port(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in ("PORT=abc\n", "PORT=99999\n", "PORT=0\n", ""):
                with self.subTest(source=name, content=content):
                    out = self._run_env_helpers(source, content)
                    self.assertEqual(out["port"], "18040")

    def test_run_eval_loads_env_without_shell_evaluation(self) -> None:
        fn = _extract_function(self.installer, "keila_run_eval")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "keila.env"
            env_file.write_text(
                "# comment line\n"
                "\n"
                "DB_URL=postgres://keila:p&ss=word@127.0.0.1:5432/keila\n"
                "MAILER_SMTP_PASSWORD=p&ss=w0rd\n"
                "not-an-assignment\n"
                "1BAD=x\n"
            )
            script = (
                fn
                + f'\nKEILA_ENV_FILE="{env_file}"\n'
                + "keila() {\n"
                + '  printf "arg1=%s\\narg2=%s\\n" "$1" "$2"\n'
                + '  printf "DB_URL=%s\\n" "$DB_URL"\n'
                + '  printf "MAILER_SMTP_PASSWORD=%s\\n" "$MAILER_SMTP_PASSWORD"\n'
                + "}\n"
                + 'keila_run_eval "Keila.ReleaseTasks.migrate()"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("arg1=eval", result.stdout)
        self.assertIn("arg2=Keila.ReleaseTasks.migrate()", result.stdout)
        self.assertIn(
            "DB_URL=postgres://keila:p&ss=word@127.0.0.1:5432/keila", result.stdout
        )
        self.assertIn("MAILER_SMTP_PASSWORD=p&ss=w0rd", result.stdout)

    def test_login_probe_url_and_bounds(self) -> None:
        cases = ("ct", "install")
        for case in cases:
            source = self.ct if case == "ct" else self.installer
            helpers = "\n".join(
                _extract_function(source, name)
                for name in (
                    "keila_env_value",
                    "keila_env_port",
                    "keila_health_once",
                    "keila_wait_for_health",
                )
            )
            with self.subTest(source=case), tempfile.TemporaryDirectory() as tmp:
                env_file = Path(tmp) / "keila.env"
                env_file.write_text("PORT=18040\n")
                args_file = Path(tmp) / "curl_args"
                script = (
                    helpers
                    + f'\nKEILA_ENV_FILE="{env_file}"\n'
                    + 'KEILA_DEFAULT_PORT="18040"\n'
                    + f'curl_args_file="{args_file}"\n'
                    + 'curl() { printf "%s\\n" "$@" >> "$curl_args_file"; printf "200"; }\n'
                    + "keila_wait_for_health\n"
                )
                result = self.run_bash(script)
                self.assertEqual(result.returncode, 0, result.stderr)
                args = args_file.read_text().splitlines()
                self.assertIn("http://127.0.0.1:18040/auth/login", args)
                self.assertIn("--max-time", args)
                self.assertIn("--connect-timeout", args)

    def test_health_once_rejects_non_200(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            fn = _extract_function(source, "keila_health_once")
            script = (
                fn
                + "\ncurl() { printf '503'; }\n"
                + 'keila_health_once "http://127.0.0.1:18040/auth/login"\n'
            )
            result = self.run_bash(script)
            self.assertNotEqual(result.returncode, 0, name)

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
        self.assertIn('NSAPP="keila"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_keila_url_host=", self.ct)
        self.assertIn("export var_keila_port=", self.ct)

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
        self.assertIn('KEILA_VERSION="${KEILA_VERSION:-0.40.2}"', self.installer)
        self.assertIn(
            'tap_pkg_install keila "$KEILA_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("keila-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=keila", self.installer)
        # Exact versions only; the releases-shaped manifest cannot resolve latest.
        self.assertIn('"$value" == "latest"', self.installer)

    def test_postgresql16_core_helpers_and_host_libs(self) -> None:
        self.assertIn('PG_VERSION="16" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="keila"', self.installer)
        self.assertIn('PG_DB_USER="keila"', self.installer)
        self.assertIn('PG_DB_PASS="$keila_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$KEILA_CREDS_FILE"', self.installer)
        self.assertIn("/root/keila-credentials.txt", self.installer)
        # The host provides libstdc++.so.6 for the bundled Erlang runtime.
        self.assertIn("libstdc++6", self.installer)

    def test_migrations_run_through_keg_local_eval(self) -> None:
        self.assertIn('keila_run_eval "Keila.ReleaseTasks.init()"', self.installer)
        self.assertIn('keila_run_eval "Keila.ReleaseTasks.migrate()"', self.ct)
        self.assertIn("keila_run_eval()", self.installer)
        self.assertIn("keila_run_eval()", self.ct)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -hex 48", self.installer)
        self.assertIn('chmod 600 "$KEILA_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$KEILA_CREDS_FILE"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        secret_vars = (
            "keila_db_password",
            "keila_secret_key_base",
            "keila_root_password",
            "ops_database_url",
            "ops_secret_key_base",
            "ops_root_password",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_state_paths_stable_outside_keg(self) -> None:
        self.assertIn('KEILA_ENV_FILE="/opt/keila/keila.env"', self.installer)
        self.assertIn('KEILA_ENV_FILE="/opt/keila/keila.env"', self.ct)
        self.assertIn('KEILA_VAR_DIR="/opt/keila/var/keila"', self.installer)
        self.assertIn(
            'KEILA_UPLOADS_DIR="/opt/keila/var/keila/uploads"', self.installer
        )
        self.assertIn("printf 'KEILA_VAR=%s\\n' \"$KEILA_VAR_DIR\"", self.installer)
        self.assertIn(
            "printf 'USER_CONTENT_DIR=%s\\n' \"$KEILA_UPLOADS_DIR\"", self.installer
        )

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${KEILA_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=${KEILA_LINK_BIN} start", self.installer)
        self.assertIn('KEILA_LINK_BIN="/usr/local/bin/keila"', self.installer)
        self.assertIn('ln -sf "$KEILA_CURRENT_BIN" "$KEILA_LINK_BIN"', self.installer)
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q keila", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_login_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/auth/login", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("keila_wait_for_health", text, name)

    def test_update_pins_exact_version_and_uses_per_package_base(self) -> None:
        self.assertIn("keila-latest", self.ct)
        self.assertIn('KEILA_PINNED_VERSION="0.40.2"', self.ct)
        self.assertIn('local version="$KEILA_PINNED_VERSION"', self.ct)
        self.assertIn(
            'tap_pkg_update keila "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct
        )
        self.assertIn("releases-shaped", self.ct)

    def test_update_runs_migrate_and_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback keila", self.ct)
        self.assertIn("keila_rollback_and_probe", self.ct)
        # Update stops the service only after the package swap (verified
        # by contract updater order) then migrates, restarts, and probes.
        update_body = self.ct.split("function update_script() {", 1)[1]
        self.assertLess(
            update_body.index("tap_pkg_update keila"),
            update_body.index("systemctl stop keila"),
        )
        self.assertLess(
            update_body.index("Keila.ReleaseTasks.migrate()"),
            update_body.index("systemctl restart keila"),
        )
        self.assertLess(
            update_body.index("keila_wait_for_health"),
            update_body.index("Updated successfully!"),
        )
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("keila_wait_for_health"), 3)

    def test_no_host_knob_warning_in_installer_and_metadata(self) -> None:
        notes = "\n".join(n["text"] for n in self.meta["notes"]).lower()
        self.assertIn("all interfaces", self.installer.lower())
        self.assertIn("tls reverse proxy", self.installer.lower())
        self.assertIn("all interfaces", notes)
        self.assertIn("tls reverse proxy", notes)
        self.assertIn("do not expose it raw", notes)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "keila")
        self.assertEqual(self.meta["name"], "Keila")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18040)
        self.assertEqual(self.meta["config_path"], "/opt/keila/keila.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/keila.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"]).lower()
        self.assertIn("root account", notes)
        self.assertIn("postgresql", notes)
        self.assertIn("18040", notes)
        self.assertIn("init()", notes)
        self.assertIn("migrate()", notes)
        self.assertIn("keila-latest", notes)
        self.assertIn("agpl", notes)


if __name__ == "__main__":
    unittest.main()

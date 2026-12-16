#!/usr/bin/env python3
"""Regression tests for the Notifuse LXC installer (issue #354).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone notifuse package
    through ``tap_pkg_install notifuse`` with an exact version pin
    (default 45.1, the formula-pinned version) and the per-package
    release base, failing closed until the artifact is published,
  * PostgreSQL 17 is provisioned through the core helpers with a
    generated password stored only in mode-0600 files and never printed,
    and the notifuse role is granted CREATEDB for the server-managed
    system and per-workspace databases,
  * SECRET_KEY and the database password are generated once into the
    stable env path ``/opt/notifuse/notifuse.env`` outside the tap keg;
    an existing env file is preserved, never regenerated over,
  * host/port validation accepts only loopback/wildcard/localhost/IPv4
    addresses and valid TCP ports,
  * install and update gate on a bounded ``GET /healthz`` probe and the
    update rolls back (once) when restart or the probe fails after a
    swap, while keeping the exact version pin documented.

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
INSTALLER = REPO_ROOT / "install" / "notifuse-install.sh"
CT = REPO_ROOT / "ct" / "notifuse.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "notifuse.json"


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


class NotifuseInstallerTests(unittest.TestCase):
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
        fn = _extract_function(self.installer, "notifuse_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "localhost",
            "192.168.31.10",
            "10.0.0.1",
            "255.255.255.255",
        ]
        invalid = [
            "10.0.0.256",
            "999.0.0.1",
            "::1",
            "example.com",
            "host name",
            "127.0.0.1/32",
            "1.2.3",
            "1.2.3.4.5",
            "-1.2.3.4",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if notifuse_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "notifuse_port_valid")
        valid = ["18061", "1", "65535", "8080"]
        invalid = ["0", "65536", "70000", "abc", "", "-1", "18061x"]
        script = (
            "msg_error() { :; }\n"
            + fn
            + (
                "\nwhile IFS= read -r p; do\n"
                '  if notifuse_port_valid PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    def _run_config_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "notifuse_env_value",
                "notifuse_config_host",
                "notifuse_config_port",
                "notifuse_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "notifuse.env"
            env_file.write_text(env_content)
            script = (
                helpers
                + f'\nNOTIFUSE_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(notifuse_config_host)"\n'
                + 'printf "port=%s\\n" "$(notifuse_config_port)"\n'
                + 'printf "probe=%s\\n" "$(notifuse_probe_host "$(notifuse_config_host)")"\n'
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
                    source,
                    "SERVER_HOST=127.0.0.1\nSERVER_PORT=18061\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18061", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_lan_and_probe_hosts(self) -> None:
        for source_name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=source_name):
                out = self._run_config_helpers(
                    source, "SERVER_HOST=0.0.0.0\nSERVER_PORT=8536\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                self.assertEqual(out["port"], "8536")
                out = self._run_config_helpers(
                    source, "SERVER_HOST=localhost\nSERVER_PORT=18061\n"
                )
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_config_helpers(
                    source, "SERVER_HOST=192.168.31.10\nSERVER_PORT=18061\n"
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for content in (
            "SERVER_HOST=127.0.0.1\nSERVER_PORT=abc\n",
            "SERVER_HOST=127.0.0.1\nSERVER_PORT=99999\n",
            "SERVER_HOST=127.0.0.1\nSERVER_PORT=0\n",
            "SERVER_HOST=not a host\nSERVER_PORT=18061\n",
            "",
        ):
            with self.subTest(content=content):
                out = self._run_config_helpers(self.installer, content)
                self.assertEqual(out["port"], "18061")
                if "not a host" in content or content == "":
                    self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: env file seeding + preservation ------------------

    def test_write_env_file_content_and_mode(self) -> None:
        fn = _extract_function(self.installer, "notifuse_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "notifuse.env"
            script = (
                fn
                + f'\nNOTIFUSE_ENV_FILE="{env_file}"\n'
                + 'notifuse_write_env_file "testsecretkey" "deadbeefcafe" "127.0.0.1" "18061" "$NOTIFUSE_ENV_FILE"\n'
                + 'cat "$NOTIFUSE_ENV_FILE"\n'
                + 'stat -c %a "$NOTIFUSE_ENV_FILE"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        mode = int(lines[-1], 8)
        content = "\n".join(lines[:-1])
        self.assertEqual(mode, 0o600)
        self.assertIn("SECRET_KEY=testsecretkey", content)
        self.assertIn("DB_HOST=127.0.0.1", content)
        self.assertIn("DB_PORT=5432", content)
        self.assertIn("DB_USER=notifuse", content)
        self.assertIn("DB_PASSWORD=deadbeefcafe", content)
        self.assertIn("DB_NAME=notifuse_system", content)
        self.assertIn("DB_SSLMODE=disable", content)
        self.assertIn("SERVER_HOST=127.0.0.1", content)
        self.assertIn("SERVER_PORT=18061", content)

    def test_write_env_file_preserves_existing(self) -> None:
        fn = _extract_function(self.installer, "notifuse_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "notifuse.env"
            env_file.write_text("EXISTING=1\n")
            env_file.chmod(0o600)
            script = (
                fn
                + f'\nNOTIFUSE_ENV_FILE="{env_file}"\n'
                + 'notifuse_write_env_file "newsecret" "newpass" "0.0.0.0" "9000" "$NOTIFUSE_ENV_FILE"\n'
                + 'cat "$NOTIFUSE_ENV_FILE"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "EXISTING=1\n")

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertTrue(lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'))

    def test_ct_pins_nsapp_and_exports_host_port(self) -> None:
        self.assertIn('NSAPP="notifuse"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_notifuse_host=", self.ct)
        self.assertIn("export var_notifuse_port=", self.ct)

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
        self.assertIn('NOTIFUSE_VERSION="${NOTIFUSE_VERSION:-45.1}"', self.installer)
        self.assertIn(
            'tap_pkg_install notifuse "$NOTIFUSE_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("notifuse-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        # Fails closed with an actionable message until published.
        self.assertIn("must be published first", self.installer)
        self.assertIn("package=notifuse", self.installer)

    def test_ct_update_uses_pinned_version_and_latest_base(self) -> None:
        self.assertIn("notifuse-latest", self.ct)
        self.assertIn('local version="45.1"', self.ct)
        self.assertIn('tap_pkg_update notifuse "$version"', self.ct)
        self.assertNotIn("tap_pkg_update notifuse latest", self.ct)
        self.assertIn("releases-shaped manifest", self.ct)
        self.assertIn("Keep the pin in step with", self.ct)

    def test_postgresql17_core_helpers_and_createdb(self) -> None:
        self.assertIn('PG_VERSION="17" setup_postgresql', self.installer)
        self.assertIn('PG_DB_NAME="notifuse_system"', self.installer)
        self.assertIn('PG_DB_USER="notifuse"', self.installer)
        self.assertIn('PG_DB_PASS="$notifuse_db_password"', self.installer)
        self.assertIn('PG_DB_CREDS_FILE="$NOTIFUSE_CREDS_FILE"', self.installer)
        self.assertIn("/root/notifuse-credentials.txt", self.installer)
        self.assertIn("ALTER ROLE notifuse CREATEDB;", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertIn("openssl rand -hex 32", self.installer)
        self.assertIn("openssl rand -base64 32", self.installer)
        self.assertIn('chmod 600 "$NOTIFUSE_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$NOTIFUSE_CREDS_FILE"', self.installer)
        self.assertIn('if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then', self.installer)
        self.assertIn("preserved; secrets not regenerated", self.installer)
        self.assertIn("notifuse_write_env_file", self.installer)
        # No msg_* line may interpolate a password/secret value.
        secret_vars = (
            "notifuse_secret_key",
            "notifuse_db_password",
            "ops_secret_key",
            "ops_db_password",
            "secret_key",
            "db_password",
            "PG_DB_PASS",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_env_path_stable_outside_keg(self) -> None:
        self.assertIn('NOTIFUSE_ENV_FILE="/opt/notifuse/notifuse.env"', self.installer)
        self.assertIn('NOTIFUSE_ENV_FILE="/opt/notifuse/notifuse.env"', self.ct)

    def test_service_wiring(self) -> None:
        self.assertIn("EnvironmentFile=${NOTIFUSE_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/notifuse", self.installer)
        self.assertIn(
            "ln -sf /opt/notifuse/current/bin/notifuse /usr/local/bin/notifuse",
            self.installer,
        )
        self.assertIn("postgresql.service", self.installer)
        self.assertIn("systemctl enable -q notifuse", self.installer)
        self.assertIn("WorkingDirectory=/opt/notifuse", self.installer)

    # --- structural: probe + update rollback --------------------------

    def test_bounded_healthz_probe_in_both_scripts(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertIn("/healthz", text, name)
            self.assertIn("SECONDS + 180", text, name)
            self.assertIn("notifuse_wait_for_health", text, name)
            self.assertIn("--max-time 5", text, name)

    def test_healthz_probe_uses_loopback_or_schemeless_url(self) -> None:
        # Loopback binds probe the literal loopback URL; a specific LAN
        # bind is probed scheme-less (curl defaults to plain HTTP).
        cases = (
            ("127.0.0.1", "http://127.0.0.1:18061/healthz"),
            ("0.0.0.0", "http://127.0.0.1:18061/healthz"),
            ("localhost", "http://127.0.0.1:18061/healthz"),
            ("192.168.31.10", "192.168.31.10:18061/healthz"),
        )
        for name, source in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn('"http://${host}', source, name)
            self.assertNotIn('"http://${probe_host}', source, name)
            helpers = "\n".join(
                _extract_function(source, fn)
                for fn in (
                    "notifuse_env_value",
                    "notifuse_config_host",
                    "notifuse_config_port",
                    "notifuse_probe_host",
                    "notifuse_health_once",
                    "notifuse_wait_for_health",
                )
            )
            for host, expected_url in cases:
                with self.subTest(source=name, host=host):
                    with tempfile.TemporaryDirectory() as tmp:
                        env_file = Path(tmp) / "notifuse.env"
                        env_file.write_text(f"SERVER_HOST={host}\nSERVER_PORT=18061\n")
                        args_file = Path(tmp) / "curl_args"
                        script = (
                            "msg_error() { :; }\n"
                            + helpers
                            + f'\nNOTIFUSE_ENV_FILE="{env_file}"\n'
                            + f'curl_args_file="{args_file}"\n'
                            + 'curl() { printf \'%s\\n\' "$@" >> "$curl_args_file";'
                            + " printf '200'; }\n"
                            + "notifuse_wait_for_health\n"
                        )
                        result = self.run_bash(script)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        args = args_file.read_text().splitlines()
                    self.assertIn(expected_url, args)
                    if not expected_url.startswith("http://"):
                        self.assertFalse(
                            any(a.startswith("http://") for a in args), args
                        )

    def test_update_rolls_back_conditionally_then_probes(self) -> None:
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("Tap update failed before activation", self.ct)
        self.assertIn("tap_pkg_rollback notifuse", self.ct)
        self.assertIn("notifuse_rollback_and_probe", self.ct)
        # The update probes, and rollback path probes again.
        self.assertGreaterEqual(self.ct.count("notifuse_wait_for_health"), 3)

    # --- structural: metadata -----------------------------------------

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "notifuse")
        self.assertEqual(self.meta["name"], "Notifuse")
        self.assertEqual(self.meta["type"], "ct")
        self.assertTrue(self.meta["updateable"])
        self.assertFalse(self.meta["privileged"])
        self.assertEqual(self.meta["interface_port"], 18061)
        self.assertEqual(self.meta["config_path"], "/opt/notifuse/notifuse.env")
        self.assertIsNone(self.meta["default_credentials"]["username"])
        self.assertIsNone(self.meta["default_credentials"]["password"])
        method = self.meta["install_methods"][0]
        self.assertEqual(method["script"], "ct/notifuse.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 2048)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("setup wizard", notes.lower())
        self.assertIn("/setup", notes)
        self.assertIn("SECRET_KEY", notes)
        self.assertIn("PostgreSQL 17", notes)
        self.assertIn("CREATEDB", notes)
        self.assertIn("18061", notes)
        self.assertIn("TLS", notes)
        self.assertIn("BUSL-1.1", notes)
        self.assertIn("NOTIFUSE_LICENSE_KEY", notes)
        self.assertIn("45.1", notes)
        self.assertIn("/healthz", notes)


if __name__ == "__main__":
    unittest.main()

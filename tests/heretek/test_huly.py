#!/usr/bin/env python3
"""Regression tests for the Huly LXC installer (issue #459).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone huly package through
    ``tap_pkg_install huly`` with an exact pin variable (default 0.7.242,
    matching homebrew-tap Formula/huly.rb and pkg/packages.json) and the
    per-package huly-latest release base, failing closed until published,
  * Docker Engine with Compose v2 is provisioned via ``setup_docker`` and
    verified before the systemd unit is enabled; the unit runs the tap
    launcher on loopback 127.0.0.1:18119 by default,
  * secrets are generated once with ``openssl rand -hex 32`` into mode-0600
    /opt/huly/huly.env and /root/huly-credentials.txt, never printed by a
    ``msg_*`` line, and an existing env file is preserved, never regenerated,
  * host/port/host-address validation and env-file parsing fall back to the
    loopback registry defaults on malformed values,
  * install and update gate on a bounded HTTP probe of the compose nginx
    front and the update rolls back when the probe fails after a swap,
  * the catalog JSON metadata fields agree with the ct resources and port.
Requires: bash, python3.
"""

from __future__ import annotations

import http.server
import json
import re
import shutil
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "huly-install.sh"
CT = REPO_ROOT / "ct" / "huly.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "huly.json"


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


class HulyInstallerTests(unittest.TestCase):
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

    # --- behavioral: host/port/host-address validators ----------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "huly_host_valid")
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
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if huly_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        for source in (self.installer, self.ct):
            fn = _extract_function(source, "huly_port_valid")
            script = fn + (
                "\nfor p in 1 18119 65535 0 65536 abc '' -1 '12 '; do\n"
                '  if huly_port_valid "$p"; then echo "OK [$p]"; else echo "BAD [$p]"; fi\n'
                "done\n"
            )
            proc = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, timeout=60
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            lines = proc.stdout.splitlines()
            for port in ("1", "18119", "65535"):
                self.assertIn(f"OK [{port}]", lines)
            for port in ("0", "65536", "abc", "", "-1", "12 "):
                self.assertIn(f"BAD [{port}]", lines)

    def test_host_address_validation(self) -> None:
        fn = _extract_function(self.installer, "huly_host_address_valid")
        valid = [
            "localhost:18119",
            "huly.example.com",
            "192.168.31.10:18119",
            "huly",
            "a.b",
        ]
        invalid = [
            "https://huly.example.com",
            "http://localhost:18119",
            "huly.example.com/path",
            "huly .example.com",
            "bad..example.com",
            "-bad.example.com",
            "bad-.example.com",
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if huly_host_address_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        for value in valid:
            self.assertIn(f"OK {value}", lines)
        for value in invalid:
            self.assertIn(f"BAD {value}", lines)

    # --- behavioral: config parsing + probe host (installer & ct) ----

    def _run_config_helpers(
        self, source: str, env_content: str, *, is_install: bool
    ) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "huly_env_value",
                "huly_host_valid",
                "huly_port_valid",
                "huly_config_host",
                "huly_config_port",
                "huly_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "huly.env"
            env_file.write_text(env_content)
            defaults = (
                'HULY_HOST="127.0.0.1"\nHULY_PORT="18119"\n'
                if is_install
                else 'HULY_DEFAULT_PORT="18119"\n'
            )
            script = (
                helpers
                + f'\n{defaults}'
                + f'HULY_ENV_FILE="{env_file}"\n'
                + 'printf "host=%s\\n" "$(huly_config_host)"\n'
                + 'printf "port=%s\\n" "$(huly_config_port)"\n'
                + 'printf "probe=%s\\n" "$(huly_probe_host "$(huly_config_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_config_parse_defaults(self) -> None:
        for name, source, is_install in (
            ("install", self.installer, True),
            ("ct", self.ct, False),
        ):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "HTTP_BIND=127.0.0.1\nHTTP_PORT=18119\n",
                    is_install=is_install,
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18119", "probe": "127.0.0.1"}
                )

    def test_config_parse_wildcard_and_lan_binds(self) -> None:
        for name, source, is_install in (
            ("install", self.installer, True),
            ("ct", self.ct, False),
        ):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "HTTP_BIND=0.0.0.0\nHTTP_PORT=19000\n",
                    is_install=is_install,
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["port"], "19000")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_config_helpers(
                    source,
                    "HTTP_BIND=192.168.31.10\nHTTP_PORT=18120\n",
                    is_install=is_install,
                )
                self.assertEqual(out["probe"], "192.168.31.10")
                self.assertEqual(out["port"], "18120")

    def test_config_parse_malformed_falls_back(self) -> None:
        for content in (
            "HTTP_BIND=not a host\nHTTP_PORT=abc\n",
            "HTTP_BIND=10.0.0.256\nHTTP_PORT=99999\n",
            "HTTP_PORT=0\n",
            "",
        ):
            for name, source, is_install in (
                ("install", self.installer, True),
                ("ct", self.ct, False),
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(
                        source, content, is_install=is_install
                    )
                    self.assertEqual(out["port"], "18119")
                    self.assertEqual(out["host"], "127.0.0.1")
                    self.assertEqual(out["probe"], "127.0.0.1")

    # --- behavioral: bounded HTTP probe ------------------------------

    def test_health_once_accepts_2xx_3xx_and_rejects_4xx(self) -> None:
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                code = int(self.path.lstrip("/") or "200")
                self.send_response(code)
                self.end_headers()
                self.wfile.write(b"ok")

            def log_message(self, *args) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            port = server.server_address[1]
            for name, source in (("install", self.installer), ("ct", self.ct)):
                fn = _extract_function(source, "huly_health_once")
                for code, expect_ok in (
                    (200, True),
                    (302, True),
                    (404, False),
                    (500, False),
                ):
                    with self.subTest(source=name, code=code):
                        script = (
                            fn
                            + "\n"
                            + f'huly_health_once "http://127.0.0.1:{port}/{code}"\n'
                        )
                        proc = self.run_bash(script)
                        self.assertEqual(
                            proc.returncode == 0, expect_ok, (code, proc.stderr)
                        )
        finally:
            server.shutdown()
            server.server_close()

    # --- structural: ct script ---------------------------------------

    def test_ct_first_three_lines_fixed(self) -> None:
        ztnet_first3 = (REPO_ROOT / "ct" / "ztnet.sh").read_text().splitlines()[:3]
        self.assertEqual(self.ct.splitlines()[:3], ztnet_first3)
        self.assertIn('NSAPP="huly"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('export var_huly_host=', self.ct)
        self.assertIn('export var_huly_port=', self.ct)
        self.assertIn('export var_huly_host_address=', self.ct)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_keyctl="${var_keyctl:-1}"', self.ct)

    def test_no_agent_ready_anywhere(self) -> None:
        for name, text in (("ct", self.ct), ("install", self.installer)):
            self.assertNotIn("agent:ready", text, name)
            self.assertNotIn("figlet", text, name)
            self.assertNotIn("toilet", text, name)

    def test_ct_updater_pin_fail_closed_and_rollback(self) -> None:
        self.assertIn('local version="0.7.242"', self.ct)
        self.assertIn('tap_pkg_update huly "$version" "${TAP_ARCH:-linux-x86_64}"', self.ct)
        self.assertIn("huly-latest", self.ct)
        self.assertIn("tap_pkg_rollback huly", self.ct)
        self.assertIn("huly_rollback_and_probe", self.ct)
        self.assertIn("huly_wait_for_health", self.ct)
        self.assertIn("current version unchanged", self.ct)
        # Existing env file and Docker runtime are prerequisites for update.
        self.assertIn("HULY_ENV_FILE", self.ct)
        self.assertIn("docker compose version", self.ct)

    # --- structural: installer ----------------------------------------

    def test_tap_install_with_pin_var_and_release_base(self) -> None:
        self.assertIn('HULY_VERSION="${HULY_VERSION:-0.7.242}"', self.installer)
        self.assertIn(
            'tap_pkg_install huly "$HULY_VERSION" "$TAP_ARCH"', self.installer
        )
        self.assertIn("huly-latest", self.installer)
        self.assertIn("tap-pkg.func", self.installer)
        self.assertIn("HULY_VERSION\" == \"latest\"", self.installer)
        self.assertIn('HULY_HOST="${HULY_HOST:-${var_huly_host:-127.0.0.1}}"', self.installer)
        self.assertIn('HULY_PORT="${HULY_PORT:-${var_huly_port:-18119}}"', self.installer)

    def test_docker_provisioned_and_verified(self) -> None:
        self.assertIn("setup_docker", self.installer)
        self.assertIn("docker compose version", self.installer)
        self.assertIn("docker --version", self.installer)
        self.assertIn("Installed Docker Engine", self.installer)
        self.assertIn("ln -sf /opt/huly/current/bin/huly /usr/local/bin/huly", self.installer)
        self.assertIn("Environment=HULY_VAR=/opt/huly", self.installer)
        self.assertIn("Environment=HULY_ENV_FILE=/opt/huly/huly.env", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/huly up", self.installer)
        self.assertIn("ExecStop=/usr/local/bin/huly down --remove-orphans", self.installer)
        self.assertIn("systemctl enable -q huly", self.installer)
        self.assertIn("huly init", self.installer)

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertGreaterEqual(self.installer.count("openssl rand -hex 32"), 3)
        self.assertIn('chmod 600 "$HULY_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$HULY_CREDS_FILE"', self.installer)
        self.assertIn('HULY_ENV_FILE="${HULY_STATE_DIR}/huly.env"', self.installer)
        self.assertIn('HULY_CREDS_FILE="/root/huly-credentials.txt"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        for key in ("SECRET", "CR_USER_PASSWORD", "REDPANDA_ADMIN_PWD", "CR_DB_URL",
                    "DOCKER_NAME=huly_v7", "VOLUME_ELASTIC_PATH="):
            self.assertIn(key, self.installer)
        secret_vars = (
            "huly_secret",
            "huly_cr_password",
            "huly_rp_password",
            "ops_cr_password",
            "ops_rp_password",
            "ops_secret",
            "ops_db_url",
        )
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in secret_vars:
                    self.assertNotIn(var, line, line)

    def test_service_unit_and_probe_contracts(self) -> None:
        for name, text in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                self.assertIn("huly_wait_for_health", text)
                self.assertIn("SECONDS + 600", text)
                self.assertIn("--max-time 5", text)
                self.assertIn("--connect-timeout 2", text)
                self.assertIn("huly_health_once", text)
        self.assertIn("TimeoutStopSec=120", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("2[0-9][0-9] | 3[0-9][0-9]", self.installer)
        self.assertIn("2[0-9][0-9] | 3[0-9][0-9]", self.ct)

    # --- structural: catalog metadata --------------------------------

    def test_metadata_matches_script_contract(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "Huly")
        self.assertEqual(meta["slug"], "huly")
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], 18119)
        self.assertEqual(meta["config_path"], "/opt/huly/huly.env")
        self.assertEqual(meta["documentation"], "https://github.com/hcengineering/huly-selfhost")
        self.assertEqual(meta["website"], "https://huly.io")
        self.assertIsNone(meta["logo"])
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertEqual(meta["default_credentials"], {"username": None, "password": None})
        method = meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/huly.sh")
        resources = method["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 8192)
        self.assertEqual(resources["hdd"], 32)
        self.assertIn("var_cpu=\"${var_cpu:-4}\"", self.ct)
        self.assertIn("var_ram=\"${var_ram:-8192}\"", self.ct)
        self.assertIn("var_disk=\"${var_disk:-32}\"", self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        notes = meta["notes"]
        self.assertGreaterEqual(len(notes), 4)
        joined = "\n".join(note["text"] for note in notes)
        self.assertIn("/opt/huly/huly.env", joined)
        self.assertIn("mode 0600", joined)
        self.assertIn("DISABLE_SIGNUP", joined)
        self.assertIn("loopback", joined)
        self.assertIn("TLS reverse proxy", joined)
        self.assertIn("0.7.242", joined)
        self.assertIn("huly-latest", joined)
        self.assertIn("EPL-2.0", joined)
        self.assertIn("Docker Compose", joined)
        self.assertIn("13-service", meta["description"])
        self.assertIn("Docker Engine", meta["description"])
        self.assertIn("bounded HTTP probe", meta["description"])


if __name__ == "__main__":
    unittest.main()

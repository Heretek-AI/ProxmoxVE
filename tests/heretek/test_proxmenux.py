#!/usr/bin/env python3
"""Regression tests for the ProxMenux LXC installer (issue #521).

Covers the installer contract:
  * ct/proxmenux.sh keeps the repo boot header, pins NSAPP to the
    proxmenux slug and exported var_proxmenux_host/var_proxmenux_port
    overrides, reads PROXMENUX_MONITOR_HOST/PORT from
    /opt/proxmenux/proxmenux.env with fallback to loopback 18111, and
    uses a bounded GET / dashboard probe (HTTP 200 with the ProxMenux
    Monitor title);
  * install/proxmenux-install.sh consumes the homebrew-tap standalone
    package through tap_pkg_install with exact pin 1.2.9, a
    proxmenux-latest TAP_RELEASE_BASE and fail-closed handling; it
    provisions CPython 3.13 via uv and the apt host tools, seeds the
    mode-0600 env file with a generated one-time setup code only when
    absent (never regenerating over an existing file), writes the
    root-only operator credentials copy without printing secrets, and
    creates the systemd unit on loopback 18111;
  * the update flow uses tap_pkg_update with the exact pin, restarts,
    probes the dashboard, and rolls back on failure;
  * frontend/public/json/proxmenux.json carries the required catalog
    fields, port 18111 and honest notes.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions. Stdlib-only.
"""

from __future__ import annotations

import http.server
import json
import os
import re
import shutil
import socketserver
import stat
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "proxmenux-install.sh"
CT = REPO_ROOT / "ct" / "proxmenux.sh"
ZTNET = REPO_ROOT / "ct" / "ztnet.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "proxmenux.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth."""
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class ProxmenuxInstallerTests(unittest.TestCase):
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

    # --- behavioral: validators --------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "proxmenux_host_valid")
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
            '  if proxmenux_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = "msg_error() { printf 'ERR %s\\n' \"$*\" >&2; }\n" + _extract_function(
            self.installer, "proxmenux_port_valid"
        )
        valid = ["1", "80", "18111", "65535"]
        invalid = ["0", "65536", "abc", "", "-1", "18 111"]
        script = fn + (
            "\nwhile IFS= read -r p; do\n"
            '  if proxmenux_port_valid PROXMENUX_PORT "$p"; then echo "OK $p"; else echo "BAD $p"; fi\n'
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

    # --- behavioral: env parsing + probe host ------------------------

    def _run_config_helpers(self, source: str, config_content: str) -> dict:
        if source == self.ct:
            fn_names = (
                "proxmenux_env_value",
                "proxmenux_config_host",
                "proxmenux_config_port",
                "proxmenux_probe_host",
            )
            call_names = ("proxmenux_config_host", "proxmenux_config_port")
        else:
            fn_names = (
                "proxmenux_env_value",
                "proxmenux_env_host",
                "proxmenux_env_port",
                "proxmenux_probe_host",
            )
            call_names = ("proxmenux_env_host", "proxmenux_env_port")
        helpers = "\n".join(_extract_function(source, n) for n in fn_names)
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "proxmenux.env"
            env_file.write_text(config_content)
            script = (
                helpers
                + f'\nPROXMENUX_ENV_FILE="{env_file}"\n'
                + 'PROXMENUX_DEFAULT_HOST="127.0.0.1"\n'
                + 'PROXMENUX_DEFAULT_PORT="18111"\n'
                + 'PROXMENUX_HOST="127.0.0.1"\n'
                + 'PROXMENUX_PORT="18111"\n'
                + 'printf "host=%%s\\n" "$(%s)"\n' % call_names[0]
                + 'printf "port=%%s\\n" "$(%s)"\n' % call_names[1]
                + 'printf "probe=%%s\\n" "$(proxmenux_probe_host "$(%s)")"\n'
                % call_names[0]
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
                    "PROXMENUX_MONITOR_HOST=127.0.0.1\nPROXMENUX_MONITOR_PORT=18111\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18111", "probe": "127.0.0.1"}
                )

    def test_env_parse_wildcard_and_lan_binds(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_config_helpers(
                    source,
                    "PROXMENUX_MONITOR_HOST=0.0.0.0\nPROXMENUX_MONITOR_PORT=18120\n",
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["port"], "18120")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_config_helpers(
                    source,
                    "PROXMENUX_MONITOR_HOST=192.168.31.10\nPROXMENUX_MONITOR_PORT=18111\n",
                )
                self.assertEqual(out["host"], "192.168.31.10")
                self.assertEqual(out["probe"], "192.168.31.10")

    def test_env_parse_malformed_falls_back(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            for content in (
                "PROXMENUX_MONITOR_PORT=abc\n",
                "PROXMENUX_MONITOR_PORT=99999\n",
                "PROXMENUX_MONITOR_PORT=0\n",
                "PROXMENUX_MONITOR_HOST=not a host\nPROXMENUX_MONITOR_PORT=18111\n",
                "",
            ):
                with self.subTest(source=name, content=content):
                    out = self._run_config_helpers(source, content)
                    self.assertEqual(out["port"], "18111")
                    if "not a host" in content or content == "":
                        self.assertEqual(out["host"], "127.0.0.1")

    # --- behavioral: bounded dashboard probe -------------------------

    def test_health_probe_matches_title_and_rejects_other_body(self) -> None:
        if shutil.which("curl") is None:
            self.skipTest("requires curl")
        fn = (
            'PROXMENUX_HEALTH_MARKER="<title>ProxMenux Monitor</title>"\n'
            + _extract_function(self.installer, "proxmenux_health_once")
        )

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/":
                    body = b"<html><head><title>ProxMenux Monitor</title></head></html>"
                    self.send_response(200)
                elif self.path == "/bad":
                    body = b"<html><head><title>Other</title></head></html>"
                    self.send_response(200)
                else:
                    body = b"missing"
                    self.send_response(404)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, fmt, *args) -> None:  # noqa: A003
                return

        class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True

        server = Server(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            script = (
                fn
                + f'\nproxmenux_health_once "http://127.0.0.1:{port}/" && echo GOOD\n'
                + f'if proxmenux_health_once "http://127.0.0.1:{port}/bad"; then echo WRONG; else echo BADBODY; fi\n'
                + f'if proxmenux_health_once "http://127.0.0.1:{port}/missing"; then echo WRONG; else echo MISSING; fi\n'
            )
            result = self.run_bash(script)
        finally:
            server.shutdown()
            server.server_close()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["GOOD", "BADBODY", "MISSING"])

    # --- behavioral: env seed helper ---------------------------------

    def test_write_env_file_is_mode_0600_and_contains_settings(self) -> None:
        fn = _extract_function(self.installer, "proxmenux_write_env_file")
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "proxmenux.env"
            script = (
                fn
                + f'\nPROXMENUX_ENV_FILE="{env_file}"\n'
                + 'PROXMENUX_STATE_DIR="/opt/proxmenux/var/proxmenux"\n'
                + 'PROXMENUX_HOST="127.0.0.1"\n'
                + 'PROXMENUX_PORT="18111"\n'
                + 'proxmenux_write_env_file "ABCD-EFGH-JKLM"\n'
            )
            result = self.run_bash(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "")
            self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
            content = env_file.read_text()
            self.assertIn("PROXMENUX_HOME=/opt/proxmenux/var/proxmenux\n", content)
            self.assertIn("PROXMENUX_MONITOR_HOST=127.0.0.1\n", content)
            self.assertIn("PROXMENUX_MONITOR_PORT=18111\n", content)
            self.assertIn("PROXMENUX_MONITOR_SETUP_CODE=ABCD-EFGH-JKLM\n", content)

    # --- structural: ct script ---------------------------------------

    def test_ct_header_nsapp_and_port_overrides(self) -> None:
        ztnet_first3 = ZTNET.read_text().splitlines()[:3]
        self.assertEqual(self.ct.splitlines()[:3], ztnet_first3)
        self.assertIn('APP="ProxMenux"', self.ct)
        self.assertIn('NSAPP="proxmenux"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn("export var_proxmenux_host=", self.ct)
        self.assertIn("export var_proxmenux_port=", self.ct)
        self.assertIn("PROXMENUX_ENV_FILE=", self.ct)
        self.assertIn("proxmenux_config_host", self.ct)
        self.assertIn("proxmenux_config_port", self.ct)
        self.assertIn("PROXMENUX_MONITOR_HOST", self.ct)
        self.assertIn("PROXMENUX_MONITOR_PORT", self.ct)
        self.assertIn("127.0.0.1", self.ct)
        self.assertIn("18111", self.ct)
        self.assertIn("<title>ProxMenux Monitor</title>", self.ct)
        self.assertIn("curl -sS --proto '=http' --proto-redir '=http'", self.ct)
        self.assertIn("--connect-timeout 2 --max-time 5", self.ct)
        self.assertNotIn("wait -n", self.ct)
        # Banner avoids scheme-less ${IP}:port and raw http:// URLs.
        self.assertNotIn("${IP}:${", self.ct)
        self.assertNotIn("http://${IP}", self.ct)

    def test_ct_update_pin_probe_and_rollback(self) -> None:
        self.assertIn("function update_script()", self.ct)
        self.assertIn("proxmenux-latest", self.ct)
        self.assertIn('local version="1.2.9"', self.ct)
        self.assertIn(
            'tap_pkg_update proxmenux "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn("tap_pkg_rollback proxmenux", self.ct)
        self.assertIn("proxmenux_rollback_and_probe", self.ct)
        self.assertIn("systemctl restart proxmenux", self.ct)
        self.assertIn("proxmenux_wait_for_health", self.ct)
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("python3.13", self.ct)
        # No version marker is written before the probe.
        updater = _extract_function(self.ct, "update_script")
        marks = [
            i
            for i, line in enumerate(updater.splitlines())
            if re.search(r'>>\s*"?[^"\s]*version', line)
        ]
        self.assertEqual(marks, [])

    # --- structural: install script ----------------------------------

    def test_install_package_flow_and_secrets(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-', self.installer
        )
        self.assertLess(
            self.installer.index('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'),
            self.installer.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"'),
        )
        self.assertIn('PROXMENUX_VERSION="${PROXMENUX_VERSION:-1.2.9}"', self.installer)
        self.assertIn('PROXMENUX_VERSION" == "latest"', self.installer)
        self.assertIn("TAP_RELEASE_BASE=", self.installer)
        self.assertIn("proxmenux-latest", self.installer)
        self.assertIn(
            'tap_pkg_install proxmenux "$PROXMENUX_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("exit 1", self.installer)
        self.assertIn(
            "--proto '=https' --proto-redir '=https' --tlsv1.2", self.installer
        )
        self.assertIn("tap-pkg.func", self.installer)
        # Runtime provisioning: CPython 3.13 via uv + apt host tools.
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.installer)
        self.assertIn("uv python find 3.13", self.installer)
        self.assertIn(
            'ln -sf "$proxmenux_python_bin" /usr/local/bin/python3.13', self.installer
        )
        for pkg in (
            "borgbackup",
            "ipmitool",
            "lm-sensors",
            "nut-client",
            "openssl",
            "zstd",
        ):
            self.assertIn(pkg, self.installer)
        self.assertIn(
            "for proxmenux_tool in borg ipmitool sensors upsc; do", self.installer
        )
        # Env file preservation + setup code generation, never printed.
        self.assertIn(
            'PROXMENUX_ENV_FILE="${PROXMENUX_DIR}/proxmenux.env"', self.installer
        )
        self.assertIn('if [[ -s "$PROXMENUX_ENV_FILE" ]]; then', self.installer)
        self.assertIn(
            "Existing ${PROXMENUX_ENV_FILE} preserved; secrets not regenerated",
            self.installer,
        )
        self.assertIn("else\n  proxmenux_code_raw=", self.installer)
        self.assertIn("openssl rand -hex 6", self.installer)
        self.assertIn(
            'proxmenux_write_env_file "$proxmenux_setup_code"', self.installer
        )
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$PROXMENUX_ENV_FILE"', self.installer)
        self.assertIn(
            'PROXMENUX_CREDS_FILE="/root/proxmenux-credentials.txt"', self.installer
        )
        self.assertIn('chmod 600 "$PROXMENUX_CREDS_FILE"', self.installer)
        self.assertNotRegex(self.installer, r"(?m)^\s*echo[^\n]*\$proxmenux_setup_code")
        self.assertNotRegex(
            self.installer,
            r"(?m)^\s*msg_(ok|info|warn|error)[^\n]*\$proxmenux_setup_code",
        )
        # Systemd service wiring.
        self.assertIn("EnvironmentFile=${PROXMENUX_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/proxmenux monitor", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("systemctl enable -q proxmenux", self.installer)
        self.assertIn("systemctl restart proxmenux", self.installer)
        self.assertIn("proxmenux_wait_for_health", self.installer)
        self.assertIn("<title>ProxMenux Monitor</title>", self.installer)
        # Honest scope caveats.
        self.assertIn("Proxmox VE host", self.installer)
        self.assertIn("plain HTTP", self.installer)
        self.assertIn("outside the versioned tap keg", self.installer)
        self.assertIn("GPL-3.0", self.installer)

    # --- structural: catalog metadata --------------------------------

    def test_catalog_metadata(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "ProxMenux")
        self.assertEqual(meta["slug"], "proxmenux")
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], 18111)
        self.assertEqual(meta["config_path"], "/opt/proxmenux/proxmenux.env")
        self.assertRegex(meta["date_created"], r"^\d{4}-\d{2}-\d{2}$")
        self.assertIsInstance(meta["categories"], list)
        self.assertTrue(all(isinstance(c, int) for c in meta["categories"]))
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        methods = meta["install_methods"]
        self.assertEqual(len(methods), 1)
        method = methods[0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/proxmenux.sh")
        self.assertEqual(method["resources"]["os"], "Debian")
        self.assertEqual(method["resources"]["version"], "13")
        self.assertEqual(method["resources"]["cpu"], 2)
        self.assertEqual(method["resources"]["ram"], 2048)
        self.assertEqual(method["resources"]["hdd"], 8)
        self.assertIn("1.2.9", meta["description"])
        self.assertIn("18111", meta["description"])
        self.assertIn("Proxmox VE host", meta["description"])
        self.assertIn("GPL-3.0", json.dumps(meta["notes"]))
        notes = meta["notes"]
        self.assertIsInstance(notes, list)
        self.assertGreaterEqual(len(notes), 4)
        allowed_types = {"info", "warning", "success", "danger"}
        for note in notes:
            self.assertEqual(set(note), {"text", "type"})
            self.assertIn(note["type"], allowed_types)
        joined = "\n".join(n["text"] for n in notes)
        self.assertIn("/opt/proxmenux/proxmenux.env", joined)
        self.assertIn("PROXMENUX_MONITOR_SETUP_CODE", joined)
        self.assertIn("127.0.0.1:18111", joined)
        self.assertIn("plain HTTP", joined)
        self.assertIn("Proxmox VE host", joined)
        self.assertIn("tap_pkg_update", joined)
        self.assertIn("1.2.9", joined)
        self.assertIn("GPL-3.0", joined)


if __name__ == "__main__":
    unittest.main()

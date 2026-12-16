#!/usr/bin/env python3
"""Regression tests for the 13 Foot Ladder LXC installer (issue #333).

Covers the contract the installer must keep:
  * the ct script's first three lines match the ztnet convention and
    NSAPP is pinned to 13-footladder so variables() cannot derive a slug
    that misses the install script,
  * installation consumes the homebrew-tap standalone package
    ``thirteen-footladder`` (the formula/package key cannot begin with a
    digit) through tap_pkg_install with the exact 0.5.0 pin and the
    per-package thirteen-footladder-latest release base, failing closed
    until that artifact is published,
  * CPython 3.13 is provisioned via setup_uv (the packaged wheels are
    cp313 builds and the launcher refuses other minors),
  * host, port, and locale validation accept only documented values,
  * the env file at /opt/thirteen-footladder/thirteen-footladder.env is
    seeded only when absent, mode 0600, and preserved across reinstall or
    update; no secrets/database/admin credentials are generated,
  * install and update gate on a bounded GET / main-page probe checking
    HTTP 200 + "13ft Ladder", and the update rolls back on failure,
  * catalog metadata records port 18156, runtime resources, config path,
    and honest purpose/licensing/TLS/SSRF/update-pin notes.

Behavioral tests extract single functions from the scripts and run them
under bash; the rest are structural assertions on the installer, ct
script, and JSON metadata. Stdlib-only.
"""

from __future__ import annotations

import json
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "13-footladder-install.sh"
CT = REPO_ROOT / "ct" / "13-footladder.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "13-footladder.json"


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


class FootladderInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str, **kwargs) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
            **kwargs,
        )

    # --- structural: ct header / slug / resources --------------------

    def test_ct_first_three_lines_and_nsapp(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('APP="13 Foot Ladder"', self.ct)
        self.assertIn('NSAPP="13-footladder"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertLess(self.ct.index("header_info"), self.ct.index("\nvariables\n"))
        self.assertLess(
            self.ct.index("\nvariables\n"), self.ct.index('NSAPP="13-footladder"')
        )
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)
        self.assertIn("var_thirteen_footladder_host", self.ct)
        self.assertIn("var_thirteen_footladder_port", self.ct)
        self.assertIn("var_thirteen_footladder_locale", self.ct)

    def test_install_consumes_standalone_tap_package_and_fails_closed(self) -> None:
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.installer)
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.installer,
        )
        self.assertIn(
            'THIRTEEN_FOOTLADDER_VERSION="${THIRTEEN_FOOTLADDER_VERSION:-0.5.0}"',
            self.installer,
        )
        self.assertIn('THIRTEEN_FOOTLADDER_VERSION" == "latest"', self.installer)
        self.assertIn(
            'THIRTEEN_FOOTLADDER_PKG_NAME="thirteen-footladder"', self.installer
        )
        self.assertIn(
            'tap_pkg_install "$THIRTEEN_FOOTLADDER_PKG_NAME" "$THIRTEEN_FOOTLADDER_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn(
            "https://github.com/Heretek-AI/homebrew-tap/releases/download/thirteen-footladder-latest",
            self.installer,
        )
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func",
            self.installer,
        )
        self.assertIn("if ! tap_pkg_install", self.installer)
        self.assertIn(
            'msg_error "Tap install of thirteen-footladder failed', self.installer
        )
        self.assertIn('PYTHON_VERSION="3.13" setup_uv', self.installer)
        self.assertIn("python3.13", self.installer)
        self.assertIn(
            'ln -sf "$thirteen_footladder_python_bin" /usr/local/bin/python3.13',
            self.installer,
        )

    def test_env_file_seeded_once_mode_0600_and_preserved(self) -> None:
        self.assertIn(
            'THIRTEEN_FOOTLADDER_ENV_FILE="/opt/thirteen-footladder/thirteen-footladder.env"',
            self.installer,
        )
        self.assertIn(
            'THIRTEEN_FOOTLADDER_VAR_DIR="/opt/thirteen-footladder/var"', self.installer
        )
        self.assertIn(
            'if [[ -s "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then', self.installer
        )
        self.assertIn(
            "Existing ${THIRTEEN_FOOTLADDER_ENV_FILE} preserved", self.installer
        )
        self.assertIn("umask 077", self.installer)
        self.assertIn('chmod 600 "$THIRTEEN_FOOTLADDER_ENV_FILE"', self.installer)
        self.assertIn("printf 'THIRTEEN_FOOTLADDER_HOST=%s\\n'", self.installer)
        self.assertIn("printf 'THIRTEEN_FOOTLADDER_PORT=%s\\n'", self.installer)
        self.assertIn("printf 'LOCALE=%s\\n'", self.installer)
        # No database/secret credentials exist for this app.
        self.assertNotIn("openssl rand", self.installer)
        self.assertIn(
            "No secrets, database, or admin credentials are required or generated",
            self.installer,
        )
        self.assertIn("EnvironmentFile=${THIRTEEN_FOOTLADDER_ENV_FILE}", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/thirteen-footladder", self.installer)
        self.assertIn("systemctl enable -q thirteen-footladder", self.installer)
        self.assertIn("thirteen_footladder_wait_for_health", self.installer)

    def test_update_pins_exact_version_rolls_back_and_probes(self) -> None:
        self.assertIn('local version="0.5.0"', self.ct)
        self.assertIn(
            'tap_pkg_update thirteen-footladder "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn(
            'TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/thirteen-footladder-latest"',
            self.ct,
        )
        self.assertIn("current_before", self.ct)
        self.assertIn("current_after", self.ct)
        self.assertIn("thirteen_footladder_rollback_and_probe", self.ct)
        self.assertIn("systemctl restart thirteen-footladder", self.ct)
        self.assertIn("thirteen_footladder_wait_for_health", self.ct)
        self.assertIn("local python_minor", self.ct)
        update_body = self.ct[self.ct.index("function update_script") :]
        self.assertLess(
            update_body.index("tap_pkg_update thirteen-footladder"),
            update_body.index("systemctl restart thirteen-footladder"),
        )
        self.assertNotIn("wait -n", self.ct)
        self.assertNotIn("wait -n", self.installer)

    # --- behavioral: validators --------------------------------------

    def test_host_validation(self) -> None:
        fn = _extract_function(self.installer, "thirteen_footladder_host_valid")
        valid = [
            "127.0.0.1",
            "127.0.0.2",
            "0.0.0.0",
            "::",
            "::1",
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
            "",
        ]
        script = fn + (
            "\nwhile IFS= read -r h; do\n"
            '  if thirteen_footladder_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\n'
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
        fn = _extract_function(self.installer, "thirteen_footladder_port_valid")
        script = (
            'msg_error(){ echo "$*" >&2; }\n'
            + fn
            + (
                "\nwhile IFS='|' read -r name p; do\n"
                '  [ -n "$p" ] || continue\n'
                '  if thirteen_footladder_port_valid "$name" "$p" 2>/dev/null; then echo "OK $p"; else echo "BAD $p"; fi\n'
                "done\n"
            )
        )
        valid = ["1", "80", "18156", "65535"]
        invalid = ["0", "65536", "abc", "-1", "18156x"]
        proc = self.run_bash(
            script,
            input="\n".join(f"PORT|{p}" for p in valid + invalid) + "\n",
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for port in valid:
            self.assertIn(f"OK {port}", lines)
        for port in invalid:
            self.assertIn(f"BAD {port}", lines)

    def test_locale_validation(self) -> None:
        fn = _extract_function(self.installer, "thirteen_footladder_locale_valid")
        script = fn + (
            "\nwhile IFS= read -r loc; do\n"
            '  if thirteen_footladder_locale_valid "$loc"; then echo "OK $loc"; else echo "BAD $loc"; fi\n'
            "done\n"
        )
        valid = ["en", "de", "es", "eu", "fr", "it", "ja", "ko", "pt", "ru", "zh"]
        invalid = ["", "xx", "EN", "en_US", "../en"]
        proc = self.run_bash(script, input="\n".join(valid + invalid) + "\n")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for locale in valid:
            self.assertIn(f"OK {locale}", lines)
        for locale in invalid:
            self.assertIn(f"BAD {locale}", lines)

    # --- behavioral: env parsing + probe host ------------------------

    def _run_env_helpers(self, source: str, env_content: str) -> dict:
        helpers = "\n".join(
            _extract_function(source, name)
            for name in (
                "thirteen_footladder_env_value",
                "thirteen_footladder_env_host",
                "thirteen_footladder_env_port",
                "thirteen_footladder_probe_host",
            )
        )
        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / "thirteen-footladder.env"
            env_file.write_text(env_content, encoding="utf-8")
            script = (
                helpers
                + f'\nTHIRTEEN_FOOTLADDER_ENV_FILE="{env_file}"\n'
                + 'THIRTEEN_FOOTLADDER_HOST="127.0.0.1"\n'
                + 'THIRTEEN_FOOTLADDER_PORT="18156"\n'
                + 'printf "host=%s\\n" "$(thirteen_footladder_env_host)"\n'
                + 'printf "port=%s\\n" "$(thirteen_footladder_env_port)"\n'
                + 'printf "probe=%s\\n" "$(thirteen_footladder_probe_host "$(thirteen_footladder_env_host)")"\n'
            )
            result = self.run_bash(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )

    def test_env_helpers_default_and_values(self) -> None:
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                out = self._run_env_helpers(
                    source,
                    "THIRTEEN_FOOTLADDER_HOST=127.0.0.1\nTHIRTEEN_FOOTLADDER_PORT=18156\n",
                )
                self.assertEqual(
                    out, {"host": "127.0.0.1", "port": "18156", "probe": "127.0.0.1"}
                )
                out = self._run_env_helpers(
                    source,
                    "THIRTEEN_FOOTLADDER_HOST=0.0.0.0\nTHIRTEEN_FOOTLADDER_PORT=19000\n",
                )
                self.assertEqual(out["host"], "0.0.0.0")
                self.assertEqual(out["port"], "19000")
                self.assertEqual(out["probe"], "127.0.0.1")
                out = self._run_env_helpers(
                    source,
                    "THIRTEEN_FOOTLADDER_HOST=192.168.31.10\nTHIRTEEN_FOOTLADDER_PORT=18156\n",
                )
                self.assertEqual(out["probe"], "192.168.31.10")
                out = self._run_env_helpers(
                    source,
                    "THIRTEEN_FOOTLADDER_HOST=bad host\nTHIRTEEN_FOOTLADDER_PORT=abc\n",
                )
                self.assertEqual(out["host"], "127.0.0.1")
                self.assertEqual(out["port"], "18156")

    def test_health_probe_checks_200_and_title(self) -> None:
        fn = _extract_function(self.installer, "thirteen_footladder_health_once")
        body = b"<html><head><title>13ft Ladder</title></head><body>ok</body></html>"

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args) -> None:
                return

        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        sock.close()
        server = HTTPServer(("127.0.0.1", port), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            script = (
                fn + f'\nthirteen_footladder_health_once "http://127.0.0.1:{port}/"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            script_bad = (
                fn + '\nthirteen_footladder_health_once "http://127.0.0.1:1/"\n'
            )
            proc_bad = self.run_bash(script_bad)
            self.assertNotEqual(proc_bad.returncode, 0)
        finally:
            server.shutdown()
            server.server_close()

    def test_rollback_helper_calls_tap_pkg_rollback_and_probe(self) -> None:
        for name, source in (("ct", self.ct),):
            with self.subTest(source=name):
                fn = _extract_function(source, "thirteen_footladder_rollback_and_probe")
                script = (
                    'tap_pkg_rollback(){ echo "rollback:$1"; return 0; }\n'
                    'ln(){ echo "ln:$*"; }\n'
                    'systemctl(){ echo "systemctl:$*"; return 0; }\n'
                    'msg_error(){ echo "error:$*"; }\n'
                    'thirteen_footladder_wait_for_health(){ echo "probe"; return 0; }\n'
                    + fn
                    + "\nthirteen_footladder_rollback_and_probe\n"
                )
                proc = self.run_bash(script)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertIn("rollback:thirteen-footladder", proc.stdout)
                self.assertIn("systemctl:restart thirteen-footladder", proc.stdout)
                self.assertIn("probe", proc.stdout)
                self.assertIn("Rolled back", proc.stdout)

    # --- metadata ----------------------------------------------------

    def test_catalog_metadata_contract(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "13 Foot Ladder (13ft)")
        self.assertEqual(meta["slug"], "13-footladder")
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertEqual(meta["interface_port"], 18156)
        self.assertEqual(meta["documentation"], "https://github.com/wasi-master/13ft")
        self.assertEqual(meta["website"], "https://github.com/wasi-master/13ft")
        self.assertIsNone(meta["logo"])
        self.assertEqual(
            meta["config_path"], "/opt/thirteen-footladder/thirteen-footladder.env"
        )
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        self.assertIn(
            18156, [int(x) for x in re.findall(r"\b(\d{4,5})\b", meta["description"])]
        )
        self.assertIn("unauthenticated", meta["description"])
        self.assertIn("thirteen-footladder", meta["description"])
        methods = meta["install_methods"]
        self.assertEqual(len(methods), 1)
        self.assertEqual(methods[0]["type"], "default")
        self.assertEqual(methods[0]["script"], "ct/13-footladder.sh")
        self.assertEqual(
            methods[0]["resources"],
            {"cpu": 1, "ram": 512, "hdd": 4, "os": "Debian", "version": "13"},
        )
        self.assertIn('var_cpu="${var_cpu:-1}"', self.ct)
        self.assertIn('var_ram="${var_ram:-512}"', self.ct)
        self.assertIn('var_disk="${var_disk:-4}"', self.ct)
        notes = " ".join(note["text"] for note in meta["notes"])
        self.assertIn("no default credentials", notes)
        self.assertIn("unauthenticated", notes)
        self.assertIn("MIT", notes)
        self.assertIn("terms of service", notes)
        self.assertIn("mode 0600", notes)
        self.assertIn("preserved", notes)
        self.assertIn("127.0.0.1:18156", notes)
        self.assertIn("TLS reverse proxy", notes)
        self.assertIn("0.5.0", notes)
        self.assertIn("thirteen-footladder-latest", notes)
        self.assertIn("fail closed", notes)
        self.assertIn("setup_uv", notes)
        self.assertIn("thirteen-footladder", notes)
        self.assertTrue(
            all(note["type"] in {"info", "warning"} for note in meta["notes"])
        )


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the native Huly LXC installer."""

from __future__ import annotations

import http.server
import json
import re
import shutil
import subprocess
import threading
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "huly-install.sh"
CT = REPO_ROOT / "ct" / "huly.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "huly.json"


def _extract_function(text: str, name: str) -> str:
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


class HulyInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    def test_no_tap_pkg_dependencies(self) -> None:
        for text in (self.installer, self.ct, META.read_text(encoding="utf-8")):
            self.assertNotIn("tap-pkg.func", text)
            self.assertNotIn("tap_pkg_", text)
            self.assertNotIn("homebrew-tap", text)

    def test_host_and_port_validation(self) -> None:
        fn = _extract_function(self.installer, "huly_host_valid")
        valid = ["127.0.0.1", "0.0.0.0", "localhost", "192.168.31.10"]
        invalid = ["10.0.0.256", "example.com", "host name", "1.2.3", ""]
        script = fn + '\nwhile IFS= read -r h; do\n  if huly_host_valid "$h"; then echo "OK $h"; else echo "BAD $h"; fi\ndone\n'
        proc = subprocess.run(["bash", "-c", script], input="\n".join(valid + invalid) + "\n", capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = proc.stdout.splitlines()
        for h in valid:
            self.assertIn(f"OK {h}", lines)
        for h in invalid:
            self.assertIn(f"BAD {h}", lines)

    def test_health_once_accepts_2xx_3xx_only(self) -> None:
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                code = int(self.path.lstrip("/") or "200")
                self.send_response(code)
                self.end_headers()

            def log_message(self, fmt: str, *args: object) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for name, source in (("install", self.installer), ("ct", self.ct)):
                fn = _extract_function(source, "huly_health_once")
                for code, expect_ok in ((200, True), (302, True), (502, False)):
                    with self.subTest(source=name, code=code):
                        proc = self.run_bash(fn + f'\nhuly_health_once "http://127.0.0.1:{port}/{code}"\n')
                        self.assertEqual(proc.returncode == 0, expect_ok, proc.stderr)
        finally:
            server.shutdown()
            server.server_close()

    def test_ct_contract_and_update_rollback(self) -> None:
        ztnet = (REPO_ROOT / "ct" / "ztnet.sh").read_text(encoding="utf-8")
        self.assertEqual(self.ct.splitlines()[:3], ztnet.splitlines()[:3])
        self.assertIn('NSAPP="huly"', self.ct)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_keyctl="${var_keyctl:-1}"', self.ct)
        self.assertIn("https://api.github.com/repos/hcengineering/huly-selfhost/tags?per_page=1", self.installer)
        self.assertIn("https://api.github.com/repos/hcengineering/huly-selfhost/tags?per_page=1", self.ct)
        self.assertIn(".[0].name", self.ct)
        self.assertIn("setup_docker", self.installer)
        self.assertIn("ExecStart=/usr/local/bin/huly up", self.installer)

        update_body = _extract_function(self.ct, "update_script")
        self.assertIn("huly_rollback_and_probe", update_body)
        self.assertIn("huly_wait_for_health", update_body)
        self.assertGreater(update_body.index("systemctl restart huly"), update_body.index("docker compose"))
        self.assertGreater(update_body.index("huly_wait_for_health"), update_body.index("systemctl restart huly"))
        self.assertGreater(update_body.index('>"$HULY_VERSION_FILE"'), update_body.index("huly_wait_for_health"))

    def test_secrets_generated_once_mode600_never_printed(self) -> None:
        self.assertGreaterEqual(self.installer.count("openssl rand -hex 32"), 3)
        self.assertIn('chmod 600 "$HULY_ENV_FILE"', self.installer)
        self.assertIn('chmod 600 "$HULY_CREDS_FILE"', self.installer)
        self.assertIn("secrets not regenerated", self.installer)
        for line in self.installer.splitlines():
            if re.search(r"\bmsg_(info|ok|error|warn)\b", line):
                for var in ("huly_secret", "huly_cr_password", "huly_rp_password", "ops_secret"):
                    self.assertNotIn(var, line, line)

    def test_metadata(self) -> None:
        self.assertEqual(self.meta["slug"], "huly")
        self.assertEqual(self.meta["interface_port"], 18119)
        self.assertEqual(self.meta["config_path"], "/opt/huly/huly.env")
        res = self.meta["install_methods"][0]["resources"]
        self.assertEqual((res["cpu"], res["ram"], res["hdd"]), (4, 8192, 32))


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for the Strix Inference installer remediation.

Covers the CodeRabbit findings on PR #56:
  * /dev/accel/accel0 is char device 261:0 (ACCEL_MAJOR), not 10:1; the ct
    script must derive the cgroup allowance from the host node,
  * the inference router must not drop chunked request bodies (a chunked
    POST has no Content-Length; the old _read_body returned b"" and the
    proxy forwarded an empty body),
  * strix-inference.json must use the editor's exact OS name "Debian",
  * the port-change note must mention updating the router backend URLs.

The router tests extract the embedded router from the installer heredoc
and drive it over raw sockets against a recording backend. Requires:
bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "strix-inference-install.sh"
CT = REPO_ROOT / "ct" / "strix-inference.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "strix-inference.json"

BACKEND_SRC = """
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        with open(sys.argv[2], "wb") as fh:
            fh.write(body)
        payload = b'{"ok":true}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
    def log_message(self, *a):
        pass

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
"""


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _wait_port(port: int, timeout: float = 15.0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1):
                return
        except OSError:
            time.sleep(0.1)
    raise AssertionError(f"port {port} never became connectable")


def _raw_request(port: int, payload: bytes) -> bytes:
    with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
        s.sendall(payload)
        s.settimeout(3)
        chunks = []
        try:
            while True:
                data = s.recv(65536)
                if not data:
                    break
                chunks.append(data)
        except socket.timeout:
            pass
        return b"".join(chunks)


def _extract_router(text: str) -> str:
    m = re.search(r"<<'PYEOF'.*?\n(.*?)\nPYEOF\n", text, re.DOTALL)
    if not m:
        raise AssertionError("router heredoc not found in installer")
    return m.group(1) + "\n"


class StrixRouterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text()
        cls.ct = CT.read_text()
        cls.meta = json.loads(META.read_text())

    def _start_stack(self, tmp: Path, max_body: str | None = None):
        backend_py = tmp / "backend.py"
        backend_py.write_text(BACKEND_SRC)
        router_py = tmp / "inference-router.py"
        router_py.write_text(_extract_router(self.installer))
        recorded = tmp / "body.bin"
        backend_port = _free_port()
        router_port = _free_port()
        backend = subprocess.Popen(
            ["python3", str(backend_py), str(backend_port), str(recorded)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        env = {
            "ROUTER_HOST": "127.0.0.1",
            "ROUTER_PORT": str(router_port),
            "CRUCIBLE_URL": f"http://127.0.0.1:{backend_port}",
            "ARTLITE_URL": f"http://127.0.0.1:{backend_port}",
            "PATH": "/usr/bin:/bin",
        }
        if max_body is not None:
            env["ROUTER_MAX_BODY_BYTES"] = max_body
        router = subprocess.Popen(
            ["python3", str(router_py)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        procs = [backend, router]
        try:
            _wait_port(backend_port)
            _wait_port(router_port)
        except Exception:
            for p in procs:
                p.terminate()
            raise

        def stop_all():
            for p in procs:
                p.terminate()
                p.wait(timeout=10)

        self.addCleanup(stop_all)
        return router_port, recorded

    def test_chunked_request_body_is_forwarded(self):
        with tempfile.TemporaryDirectory() as td:
            port, recorded = self._start_stack(Path(td))
            request = (
                b"POST /v1/chat/completions HTTP/1.1\r\n"
                b"Host: 127.0.0.1\r\n"
                b"Transfer-Encoding: chunked\r\n"
                b"Content-Type: application/json\r\n"
                b"\r\n"
                b"5\r\nhello\r\n"
                b"6;ext=1\r\n world\r\n"
                b"0\r\nX-Trailer: y\r\n\r\n"
            )
            response = _raw_request(port, request)
            self.assertIn(b"200", response.split(b"\r\n", 1)[0])
            self.assertEqual(recorded.read_bytes(), b"hello world")

    def test_malformed_chunk_after_json_body_is_rejected(self):
        # A bad chunk-size line after a complete JSON chunk must reject the
        # request (400), not forward the decoded prefix upstream as if the
        # body were complete.
        with tempfile.TemporaryDirectory() as td:
            port, recorded = self._start_stack(Path(td))
            request = (
                b"POST /v1/chat/completions HTTP/1.1\r\n"
                b"Host: 127.0.0.1\r\n"
                b"Transfer-Encoding: chunked\r\n"
                b"Content-Type: application/json\r\n"
                b"\r\n"
                b'8\r\n{"ok":1}\r\n'
                b"NOTHEX\r\n"
                b"trailing-garbage"
            )
            response = _raw_request(port, request)
            self.assertIn(b"400", response.split(b"\r\n", 1)[0])
            self.assertFalse(recorded.exists())

    def test_negative_chunk_size_is_rejected_before_read(self):
        # Regression (PRRT_kwDOT3k7I87ESuWe): int(b"-1", 16) is -1, which
        # passed the cap check (len(body) + size > cap is False for a
        # negative size) and read(-1) then blocked reading to EOF with no
        # limit. The 400 must arrive promptly, without waiting for EOF;
        # the socket is deliberately kept open after sending.
        with tempfile.TemporaryDirectory() as td:
            port, recorded = self._start_stack(Path(td))
            for size_line in (b"-1", b"-a"):
                request = (
                    b"POST /v1/chat/completions HTTP/1.1\r\n"
                    b"Host: 127.0.0.1\r\n"
                    b"Transfer-Encoding: chunked\r\n"
                    b"Content-Type: application/json\r\n"
                    b"\r\n"
                    + size_line + b"\r\n"
                    b"unbounded-body-that-never-ends"
                )
                with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
                    s.sendall(request)
                    s.settimeout(5)
                    response = b""
                    while b"\r\n" not in response:
                        chunk = s.recv(65536)
                        if not chunk:
                            break
                        response += chunk
                self.assertIn(b"400", response.split(b"\r\n", 1)[0])
            self.assertFalse(recorded.exists())

    def test_overs_body_is_rejected_with_413(self):
        # Bodies over MAX_BODY_BYTES (env-configurable) are rejected with
        # 413 before buffering completes, for both chunked and
        # Content-Length framing; the backend never sees the body.
        with tempfile.TemporaryDirectory() as td:
            port, recorded = self._start_stack(Path(td), max_body="16")
            chunked = (
                b"POST /v1/chat/completions HTTP/1.1\r\n"
                b"Host: 127.0.0.1\r\n"
                b"Transfer-Encoding: chunked\r\n"
                b"Content-Type: application/json\r\n"
                b"\r\n"
                b"20\r\n" + b"x" * 32 + b"\r\n0\r\n\r\n"
            )
            response = _raw_request(port, chunked)
            self.assertIn(b"413", response.split(b"\r\n", 1)[0])
            self.assertFalse(recorded.exists())

            body = b"x" * 32
            with_length = (
                b"POST /v1/chat/completions HTTP/1.1\r\n"
                b"Host: 127.0.0.1\r\n"
                b"Content-Type: application/json\r\n"
                + f"Content-Length: {len(body)}\r\n".encode()
                + b"\r\n"
                + body
            )
            response = _raw_request(port, with_length)
            self.assertIn(b"413", response.split(b"\r\n", 1)[0])
            self.assertFalse(recorded.exists())

    def test_body_at_cap_is_still_forwarded(self):
        with tempfile.TemporaryDirectory() as td:
            port, recorded = self._start_stack(Path(td), max_body="16")
            body = b"x" * 16
            request = (
                b"POST /v1/chat/completions HTTP/1.1\r\n"
                b"Host: 127.0.0.1\r\n"
                b"Content-Type: application/json\r\n"
                + f"Content-Length: {len(body)}\r\n".encode()
                + b"\r\n"
                + body
            )
            response = _raw_request(port, request)
            self.assertIn(b"200", response.split(b"\r\n", 1)[0])
            self.assertEqual(recorded.read_bytes(), body)

    def test_content_length_body_still_forwarded(self):
        with tempfile.TemporaryDirectory() as td:
            port, recorded = self._start_stack(Path(td))
            body = b'{"model":"x"}'
            request = (
                b"POST /v1/chat/completions HTTP/1.1\r\n"
                b"Host: 127.0.0.1\r\n"
                b"Content-Type: application/json\r\n"
                + f"Content-Length: {len(body)}\r\n".encode()
                + b"\r\n"
                + body
            )
            response = _raw_request(port, request)
            self.assertIn(b"200", response.split(b"\r\n", 1)[0])
            self.assertEqual(recorded.read_bytes(), body)

    # --- accel device allowance --------------------------------------------

    def test_accel_allowance_matches_host_accel_device(self):
        self.assertNotIn("c 10:1", self.ct)
        # Derived from the host node at install time (261:* hex), with the
        # standard accel0 numbers as fallback.
        self.assertIn("stat -c '%t:%T' /dev/accel/accel0", self.ct)
        self.assertIn("261", self.ct)

    # --- metadata ------------------------------------------------------------

    def test_metadata_os_and_router_url_guidance(self):
        resources = self.meta["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        notes = "\n".join(n["text"] for n in self.meta["notes"])
        self.assertIn("CRUCIBLE_URL", notes)
        self.assertIn("ARTLITE_URL", notes)
        self.assertIn("inference-router.service", notes)


if __name__ == "__main__":
    unittest.main()

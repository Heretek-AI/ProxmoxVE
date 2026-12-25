"""Black-box integration tests for the read-only GitHub API caching proxy."""

from __future__ import annotations

import http.client
import importlib
import json
import os
import sys
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import pytest

FACTORY_DIR = Path(__file__).resolve().parents[1]
if str(FACTORY_DIR) not in sys.path:
    sys.path.insert(0, str(FACTORY_DIR))


class MockUpstreamState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.requests: list[dict[str, Any]] = []
        self.redirect_target_hits = 0
        self.routes: dict[str, Any] = {}

    def record(self, method: str, path: str, headers: dict[str, str]) -> None:
        with self.lock:
            self.requests.append(
                {
                    "method": method,
                    "path": path,
                    "headers": {k.lower(): v for k, v in headers.items()},
                }
            )


def _start_mock_upstream(state: MockUpstreamState) -> ThreadingHTTPServer:
    class MockHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            return

        def _handle(self, method: str) -> None:
            if self.path.startswith("/codeload/"):
                with state.lock:
                    state.redirect_target_hits += 1
                body = b"tarball-bytes"
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if method != "HEAD":
                    self.wfile.write(body)
                return

            state.record(method, self.path, dict(self.headers.items()))
            handler = state.routes.get(self.path)
            if callable(handler):
                lowered_headers = {k.lower(): v for k, v in self.headers.items()}
                status, resp_headers, body = handler(method, lowered_headers)
            elif handler is not None:
                status, resp_headers, body = handler
            else:
                status = 200
                resp_headers = {"Content-Type": "application/json", "X-RateLimit-Remaining": "4999"}
                body = json.dumps({"path": self.path}).encode("utf-8")

            self.send_response(status)
            for key, val in resp_headers.items():
                self.send_header(key, val)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if method != "HEAD" and body:
                self.wfile.write(body)

        def do_GET(self) -> None:  # noqa: N802
            self._handle("GET")

        def do_HEAD(self) -> None:  # noqa: N802
            self._handle("HEAD")

    server = ThreadingHTTPServer(("127.0.0.1", 0), MockHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


@pytest.fixture()
def cache_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """Spin up a local mock upstream and an isolated gh_api_cache server."""

    state = MockUpstreamState()
    upstream = _start_mock_upstream(state)
    upstream_base = f"http://127.0.0.1:{upstream.server_port}"

    orig_open = urllib.request.OpenerDirector.open
    _unset = object()

    def _rewrite_github_url(url: str) -> str | None:
        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme == "https" and parsed.netloc == "api.github.com":
            suffix = urllib.parse.urlunsplit(("", "", parsed.path, parsed.query, parsed.fragment))
            return f"{upstream_base}{suffix}"
        return None

    def patched_open(
        self_opener: Any, fullurl: Any, data: Any = _unset, timeout: Any = _unset
    ) -> Any:
        kwargs: dict[str, Any] = {}
        if timeout is not _unset:
            kwargs["timeout"] = timeout
        if isinstance(fullurl, urllib.request.Request):
            rewritten = _rewrite_github_url(fullurl.full_url)
            if rewritten is not None:
                req_data = fullurl.data if data is _unset else data
                new_req = urllib.request.Request(
                    rewritten,
                    data=req_data,
                    headers=dict(fullurl.header_items()),
                    method=fullurl.get_method(),
                )
                return orig_open(self_opener, new_req, **kwargs)
        elif isinstance(fullurl, str):
            rewritten = _rewrite_github_url(fullurl)
            if rewritten is not None:
                fullurl = rewritten
        if data is not _unset:
            return orig_open(self_opener, fullurl, data=data, **kwargs)
        return orig_open(self_opener, fullurl, **kwargs)

    monkeypatch.setattr(urllib.request.OpenerDirector, "open", patched_open)

    orig_https_conn = http.client.HTTPSConnection

    class _PatchedHTTPSConnection(http.client.HTTPConnection):
        def __new__(
            cls, host: str, port: int | None = None, *args: Any, **kwargs: Any
        ) -> Any:
            if host == "api.github.com":
                conn_kwargs: dict[str, Any] = {}
                if "timeout" in kwargs:
                    conn_kwargs["timeout"] = kwargs["timeout"]
                return http.client.HTTPConnection("127.0.0.1", upstream.server_port, **conn_kwargs)
            return orig_https_conn(host, port, *args, **kwargs)

    monkeypatch.setattr(http.client, "HTTPSConnection", _PatchedHTTPSConnection)

    def start_proxy(
        *,
        ttl: int = 600,
        max_bytes: int = 10 * 1024 * 1024,
        token: str = "test-token-alpha",
    ) -> tuple[ThreadingHTTPServer, Path, Path]:
        cache_dir = tmp_path / f"cache-{time.monotonic_ns()}"
        cache_dir.mkdir(parents=True, exist_ok=True)
        token_file = tmp_path / f"github-token-{time.monotonic_ns()}.env"
        token_file.write_text(f"GH_TOKEN={token}\n", encoding="utf-8")

        monkeypatch.setenv("FACTORY_GH_CACHE_HOST", "127.0.0.1")
        monkeypatch.setenv("FACTORY_GH_CACHE_PORT", "0")
        monkeypatch.setenv("FACTORY_GH_CACHE_DIR", str(cache_dir))
        monkeypatch.setenv("FACTORY_GH_CACHE_TTL", str(ttl))
        monkeypatch.setenv("FACTORY_GH_CACHE_MAX_BYTES", str(max_bytes))
        monkeypatch.setenv("FACTORY_GH_TOKEN_FILE", str(token_file))

        import gh_api_cache  # noqa: PLC0415

        importlib.reload(gh_api_cache)

        captured: list[ThreadingHTTPServer] = []
        orig_init = ThreadingHTTPServer.__init__

        def capturing_init(self_srv: Any, server_address: Any, RequestHandlerClass: Any, *a: Any, **kw: Any) -> None:
            orig_init(self_srv, server_address, RequestHandlerClass, *a, **kw)
            captured.append(self_srv)

        ready = threading.Event()
        errors: list[BaseException] = []

        def run_server() -> None:
            try:
                gh_api_cache.main()
            except BaseException as exc:  # pragma: no cover - surfaced in test
                errors.append(exc)
            finally:
                ready.set()

        orig_serve_forever = ThreadingHTTPServer.serve_forever

        def signaling_serve_forever(self_srv: Any, *a: Any, **kw: Any) -> None:
            ready.set()
            return orig_serve_forever(self_srv, *a, **kw)

        with monkeypatch.context() as mp:
            mp.setattr(ThreadingHTTPServer, "__init__", capturing_init)
            mp.setattr(ThreadingHTTPServer, "serve_forever", signaling_serve_forever)
            factory_fn = getattr(gh_api_cache, "create_server", None) or getattr(
                gh_api_cache, "build_server", None
            )
            if callable(factory_fn):
                srv = factory_fn()
                t = threading.Thread(target=orig_serve_forever, args=(srv,), daemon=True)
                t.start()
            else:
                t = threading.Thread(target=run_server, daemon=True)
                t.start()
                assert ready.wait(timeout=5), "gh_api_cache server did not start"
                assert not errors, f"gh_api_cache raised: {errors[0]!r}"
                srv = captured[-1]

        servers.append(srv)
        return srv, cache_dir, token_file

    servers: list[ThreadingHTTPServer] = []
    try:
        yield start_proxy, state, upstream_base
    finally:
        for srv in servers:
            srv.shutdown()
            srv.server_close()
        upstream.shutdown()
        upstream.server_close()


def _raw_request(
    port: int,
    method: str,
    target: str,
    headers: dict[str, str] | None = None,
) -> tuple[int, dict[str, str], bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request(method, target, headers=headers or {})
        resp = conn.getresponse()
        body = resp.read()
        resp_headers = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, resp_headers, body
    finally:
        conn.close()


def test_healthz_and_metrics(cache_env: Any) -> None:
    start_proxy, _, _ = cache_env
    srv, _, _ = start_proxy(token="secret-should-not-leak")

    status, headers, body = _raw_request(srv.server_port, "GET", "/healthz")
    assert status == 200
    assert json.loads(body) == {"status": "ok"}
    assert "secret-should-not-leak" not in body.decode("utf-8")
    assert "authorization" not in headers

    status, headers, body = _raw_request(srv.server_port, "GET", "/metrics")
    assert status == 200
    metrics = json.loads(body)
    for key in (
        "hits",
        "misses",
        "revalidated",
        "errors",
        "cache_entries",
        "token_mtime",
        "rate_limit_remaining",
    ):
        assert key in metrics
    assert "secret-should-not-leak" not in body.decode("utf-8")


@pytest.mark.parametrize("method", ["POST", "PUT", "PATCH", "DELETE"])
def test_non_readonly_methods_return_405(cache_env: Any, method: str) -> None:
    start_proxy, state, _ = cache_env
    srv, _, _ = start_proxy()

    status, _, _ = _raw_request(srv.server_port, method, "/repos/Heretek-AI/ProxmoxVE")
    assert status == 405
    assert len(state.requests) == 0


@pytest.mark.parametrize(
    "bad_target",
    [
        "/../etc/passwd",
        "/repos/Heretek-AI/../../user",
        "/user",
        "/orgs/Heretek-AI/../../../user",
        "/repos/Heretek-AI/ProxmoxVE\\..\\..\\user",
        "http://evil.example/repos/Heretek-AI/ProxmoxVE",
        "//evil.example/repos/Heretek-AI/ProxmoxVE",
    ],
)
def test_path_traversal_and_ssrf_rejected(cache_env: Any, bad_target: str) -> None:
    start_proxy, state, _ = cache_env
    srv, _, _ = start_proxy()

    status, _, _ = _raw_request(srv.server_port, "GET", bad_target)
    assert status in (400, 403)
    assert len(state.requests) == 0


def test_cache_miss_then_hit_and_head(cache_env: Any) -> None:
    start_proxy, state, _ = cache_env
    state.routes["/repos/Heretek-AI/ProxmoxVE"] = (
        200,
        {"Content-Type": "application/json", "X-RateLimit-Remaining": "4998"},
        b'{"full_name":"Heretek-AI/ProxmoxVE"}',
    )
    srv, _, _ = start_proxy()

    status1, hdrs1, body1 = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE")
    assert status1 == 200
    assert hdrs1.get("x-cache") == "MISS"
    assert json.loads(body1) == {"full_name": "Heretek-AI/ProxmoxVE"}
    assert len(state.requests) == 1

    status2, hdrs2, body2 = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE")
    assert status2 == 200
    assert hdrs2.get("x-cache") == "HIT"
    assert body2 == body1
    assert len(state.requests) == 1

    status_head, _, body_head = _raw_request(srv.server_port, "HEAD", "/repos/Heretek-AI/ProxmoxVE")
    assert status_head == 200
    assert body_head == b""

    _, _, metrics_raw = _raw_request(srv.server_port, "GET", "/metrics")
    metrics = json.loads(metrics_raw)
    assert metrics["misses"] >= 1
    assert metrics["hits"] >= 1
    assert metrics["cache_entries"] >= 1


def test_etag_revalidation_returns_304_revalidated(cache_env: Any) -> None:
    start_proxy, state, _ = cache_env
    calls = 0

    def release_handler(method: str, req_headers: dict[str, str]) -> tuple[int, dict[str, str], bytes]:
        nonlocal calls
        calls += 1
        if calls == 1:
            return (
                200,
                {"Content-Type": "application/json", "ETag": '"v1-etag"'},
                b'{"tag_name":"v1.0.0"}',
            )
        assert req_headers.get("if-none-match") == '"v1-etag"'
        return 304, {"ETag": '"v1-etag"'}, b""

    state.routes["/repos/Heretek-AI/ProxmoxVE/releases/latest"] = release_handler
    srv, _, _ = start_proxy(ttl=1)

    s1, h1, b1 = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/releases/latest")
    assert s1 == 200
    assert h1.get("x-cache") == "MISS"
    assert json.loads(b1) == {"tag_name": "v1.0.0"}

    time.sleep(1.15)

    s2, h2, b2 = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/releases/latest")
    assert s2 == 200
    assert h2.get("x-cache") == "REVALIDATED"
    assert b2 == b1
    assert calls == 2

    s3, h3, b3 = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/releases/latest")
    assert s3 == 200
    assert h3.get("x-cache") == "HIT"
    assert b3 == b1
    assert calls == 2


def test_redirect_not_followed_and_location_preserved(cache_env: Any) -> None:
    start_proxy, state, upstream_base = cache_env
    redirect_location = f"{upstream_base}/codeload/ProxmoxVE-main.tar.gz"
    state.routes["/repos/Heretek-AI/ProxmoxVE/tarball/main"] = (
        302,
        {"Location": redirect_location},
        b"",
    )
    srv, _, _ = start_proxy()

    status, headers, _ = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/tarball/main")
    assert status == 302
    assert headers.get("location") == redirect_location
    assert state.redirect_target_hits == 0


def test_max_cache_bytes_cap_prevents_oversized_caching(cache_env: Any) -> None:
    start_proxy, state, _ = cache_env
    oversized = b"A" * 1024
    state.routes["/repos/Heretek-AI/ProxmoxVE/contents/big.bin"] = (
        200,
        {"Content-Type": "application/octet-stream"},
        oversized,
    )
    state.routes["/repos/Heretek-AI/ProxmoxVE/contents/small.txt"] = (
        200,
        {"Content-Type": "text/plain"},
        b"ok",
    )
    srv, _, _ = start_proxy(max_bytes=256)

    _, h_big1, _ = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/contents/big.bin")
    _, h_big2, _ = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/contents/big.bin")
    assert h_big1.get("x-cache") != "HIT"
    assert h_big2.get("x-cache") != "HIT"

    s_sm1, h_sm1, b_sm1 = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/contents/small.txt")
    s_sm2, h_sm2, b_sm2 = _raw_request(srv.server_port, "GET", "/repos/Heretek-AI/ProxmoxVE/contents/small.txt")
    assert s_sm1 == 200 and h_sm1.get("x-cache") == "MISS"
    assert s_sm2 == 200 and h_sm2.get("x-cache") == "HIT"
    assert b_sm1 == b_sm2 == b"ok"


def test_dynamic_token_reload_on_mtime_change_and_no_secret_leak(cache_env: Any) -> None:
    start_proxy, state, _ = cache_env
    srv, _, token_file = start_proxy(token="test-token-alpha")

    s1, h1, b1 = _raw_request(srv.server_port, "GET", "/rate_limit?step=1")
    assert s1 == 200
    assert state.requests[-1]["headers"].get("authorization") == "Bearer test-token-alpha"
    assert "authorization" not in h1
    assert "test-token-alpha" not in json.dumps(h1) + b1.decode("utf-8", errors="replace")

    token_file.write_text("GH_TOKEN=test-token-beta\n", encoding="utf-8")
    stat = token_file.stat()
    os.utime(token_file, ns=(stat.st_atime_ns, stat.st_mtime_ns + 2_000_000_000))

    s2, h2, b2 = _raw_request(srv.server_port, "GET", "/rate_limit?step=2")
    assert s2 == 200
    assert state.requests[-1]["headers"].get("authorization") == "Bearer test-token-beta"
    assert "authorization" not in h2
    assert "test-token-beta" not in json.dumps(h2) + b2.decode("utf-8", errors="replace")

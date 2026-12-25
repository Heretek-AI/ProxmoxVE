#!/usr/bin/env python3
"""Read-only caching proxy for api.github.com used by factory test shards.

Serves GET and HEAD requests only for allowlisted GitHub REST API prefixes
(/repos/, /users/, /orgs/, /rate_limit) plus /healthz and /metrics.
Rejects write methods (405), SSRF/path-traversal attempts (400/403), uses
http.client.HTTPSConnection against the fixed api.github.com host (never
following 301/302/303/307/308 redirects so release tarballs on
codeload.github.com are never buffered), dynamically reloads GH_TOKEN via
st_mtime_ns, and caches responses <= MAX_BYTES atomically on disk with ETag
(If-None-Match) revalidation.
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import os
from pathlib import Path
import posixpath
import re
import signal
import sys
import tempfile
import threading
import time
from typing import Any, Callable
import urllib.parse

DEFAULT_HOST = "192.168.31.150"
DEFAULT_PORT = 8081
DEFAULT_CACHE_DIR = "/var/cache/factory-gh-api"
DEFAULT_TTL = 600
DEFAULT_MAX_BYTES = 10 * 1024 * 1024  # 10 MiB
DEFAULT_TOKEN_FILE = "/etc/factory/github-token.env"
DEFAULT_UPSTREAM_TIMEOUT = 30
UPSTREAM_HOST = "api.github.com"

ALLOWED_METHODS = frozenset({"GET", "HEAD"})
ALLOWED_PREFIXES = ("/repos/", "/users/", "/orgs/")
ALLOWED_EXACT_PATHS = frozenset({"/rate_limit"})
CACHEABLE_STATUSES = frozenset({200, 301, 302, 303, 307, 308})

_LOG_CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")
_CACHE_KEY_RE = re.compile(r"^[0-9a-f]{64}$")
_SAFE_CONTENT_TYPES = frozenset({
    "application/json",
    "text/plain",
    "application/octet-stream",
})
_SAFE_SEGMENT_CHAR_MAP: dict[str, str] = {
    c: c
    for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~@+:,-"
}
_SAFE_QUERY_KEY_MAP: dict[str, str] = {
    c: c for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"
}
_SAFE_QUERY_VAL_MAP: dict[str, str] = {
    c: c
    for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~@+:/* ,=-"
}

HOP_BY_HOP_AND_SENSITIVE_HEADERS = frozenset({
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "authorization",
    "set-cookie",
    "cookie",
    "content-length",
    "x-cache",
    "x-content-type-options",
    "content-security-policy",
})

logger = logging.getLogger("gh_api_cache")


def _sanitize_log(value: Any) -> str:
    return _LOG_CONTROL_RE.sub(" ", str(value))


def _sanitize_header_value(value: str) -> str:
    return _LOG_CONTROL_RE.sub("", value).strip()


def _safe_content_type(raw_ct: str | None) -> str:
    if not raw_ct:
        return "application/octet-stream"
    media_type = _sanitize_header_value(raw_ct).split(";", 1)[0].strip().lower()
    if media_type in _SAFE_CONTENT_TYPES:
        return media_type
    if media_type.startswith("application/vnd.github") and media_type.endswith("+json"):
        return media_type
    return "application/octet-stream"


def _resolve_safe_cache_dir(cache_dir: Path | str) -> Path:
    raw = Path(cache_dir)
    if ".." in raw.parts:
        raise ValueError("cache_dir must not contain '..' segments")
    resolved = Path(os.path.realpath(raw))
    allowed_roots = (
        Path(os.path.realpath("/var/cache")),
        Path(os.path.realpath(tempfile.gettempdir())),
        Path(os.path.realpath("/tmp")),
        Path(os.path.realpath("/var/tmp")),
    )
    for root in allowed_roots:
        try:
            rel = os.path.relpath(resolved, root)
        except ValueError:
            continue
        if rel != ".." and not rel.startswith(".." + os.sep):
            return resolved
    raise ValueError(f"cache_dir {resolved} is outside allowed cache roots")


class TokenLoader:
    """Dynamically reloads GH_TOKEN from an env file using st_mtime_ns."""

    def __init__(self, token_file: Path | str) -> None:
        raw = Path(token_file)
        if ".." in raw.parts:
            raise ValueError("token_file must not contain '..' segments")
        self.token_file = Path(os.path.realpath(raw))
        self._lock = threading.Lock()
        self._mtime_ns: int | None = None
        self._token: str = ""

    @staticmethod
    def _parse_env_token(text: str) -> str:
        fallback = ""
        for raw_line in text.splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip().strip('"').strip("'")
            if key == "GH_TOKEN":
                return val
            if key == "GITHUB_TOKEN" and not fallback:
                fallback = val
        return fallback

    def _refresh_locked(self) -> None:
        try:
            st = self.token_file.stat()
        except OSError:
            self._mtime_ns = None
            self._token = ""
            return
        if self._mtime_ns != st.st_mtime_ns:
            try:
                content = self.token_file.read_text(encoding="utf-8")
                self._token = self._parse_env_token(content)
                self._mtime_ns = st.st_mtime_ns
            except OSError:
                self._mtime_ns = None
                self._token = ""

    def get_token_and_mtime(self) -> tuple[str, int | None]:
        with self._lock:
            self._refresh_locked()
            return self._token, self._mtime_ns


class PathValidationError(Exception):
    """Raised when a request target fails SSRF or allowlist validation."""

    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.message = message


def validate_and_build_upstream_path(raw_target: str) -> tuple[str, str]:
    """Validate request target against SSRF/traversal and return (safe_path, safe_query).

    Reconstructs both path segments and query pairs from strict allowlisted
    character maps and percent-encoding so no raw untrusted string reaches the
    upstream HTTP client.
    """
    if not raw_target:
        raise PathValidationError(400, "Empty request target")
    if "\\" in raw_target or "\x00" in raw_target or "\r" in raw_target or "\n" in raw_target:
        raise PathValidationError(400, "Illegal characters in request target")

    parsed = urllib.parse.urlsplit(raw_target)
    if parsed.scheme or parsed.netloc:
        raise PathValidationError(403, "Absolute URIs and explicit hosts are forbidden")
    if not raw_target.startswith("/"):
        raise PathValidationError(400, "Request target must be an origin-form path")
    if any(ch in parsed.query for ch in ("\r", "\n", "\x00")):
        raise PathValidationError(400, "Illegal characters in query string")

    decoded_path = urllib.parse.unquote(parsed.path)
    if "\\" in decoded_path or "\x00" in decoded_path or "\r" in decoded_path or "\n" in decoded_path:
        raise PathValidationError(400, "Illegal characters in decoded path")

    # Reject any '..' traversal segment before normpath collapses it.
    if ".." in parsed.path.split("/") or ".." in decoded_path.split("/"):
        raise PathValidationError(403, "Path traversal is forbidden")

    collapsed = re.sub(r"/+", "/", parsed.path)
    norm_path = posixpath.normpath(collapsed)
    if norm_path.startswith("//"):
        norm_path = "/" + norm_path.lstrip("/")

    if not (norm_path in ALLOWED_EXACT_PATHS or any(norm_path.startswith(p) for p in ALLOWED_PREFIXES)):
        raise PathValidationError(403, f"Path not in allowlist: {norm_path}")

    raw_segments = [s for s in norm_path.split("/") if s]
    clean_segments: list[str] = []
    for seg in raw_segments:
        unquoted_seg = urllib.parse.unquote(seg)
        if not unquoted_seg or unquoted_seg in (".", ".."):
            raise PathValidationError(403, "Invalid path segment")
        try:
            rebuilt_seg = "".join(_SAFE_SEGMENT_CHAR_MAP[ch] for ch in unquoted_seg)
        except KeyError as exc:
            raise PathValidationError(400, "Disallowed character in path segment") from exc
        clean_segments.append(urllib.parse.quote(rebuilt_seg, safe=""))

    safe_path = "/" + "/".join(clean_segments)
    if not (safe_path in ALLOWED_EXACT_PATHS or any(safe_path.startswith(p) for p in ALLOWED_PREFIXES)):
        raise PathValidationError(403, f"Path not in allowlist: {safe_path}")

    clean_pairs: list[tuple[str, str]] = []
    if parsed.query:
        for qk, qv in urllib.parse.parse_qsl(parsed.query, keep_blank_values=True):
            try:
                rebuilt_k = "".join(_SAFE_QUERY_KEY_MAP[ch] for ch in qk)
                rebuilt_v = "".join(_SAFE_QUERY_VAL_MAP[ch] for ch in qv)
            except KeyError as exc:
                raise PathValidationError(400, "Disallowed character in query parameter") from exc
            clean_pairs.append((rebuilt_k, rebuilt_v))
    safe_query = urllib.parse.urlencode(clean_pairs)

    return safe_path, safe_query


class CacheStore:
    """Thread-safe atomic disk cache with ETag metadata."""

    def __init__(self, cache_dir: Path | str, ttl: int, max_bytes: int) -> None:
        self.cache_dir = _resolve_safe_cache_dir(cache_dir)
        self.ttl = max(0, int(ttl))
        self.max_bytes = max(0, int(max_bytes))
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        self._locks_guard = threading.Lock()
        self._key_locks: dict[str, threading.Lock] = {}

    def lock_for(self, key: str) -> threading.Lock:
        with self._locks_guard:
            lock = self._key_locks.get(key)
            if lock is None:
                lock = threading.Lock()
                self._key_locks[key] = lock
            return lock

    @staticmethod
    def make_key(method: str, path_and_query: str, accept_header: str) -> str:
        raw = f"{method.upper()} {path_and_query} {accept_header.strip()}".encode("utf-8")
        return hashlib.sha256(raw).hexdigest()

    def _safe_child(self, filename: str) -> Path:
        target = Path(os.path.realpath(self.cache_dir / filename))
        if target.parent != self.cache_dir:
            raise ValueError(f"Cache path escapes cache_dir: {filename}")
        return target

    @staticmethod
    def _validate_key(key: str) -> str:
        if not _CACHE_KEY_RE.fullmatch(key):
            raise ValueError("Invalid cache key")
        return key

    def _meta_path(self, key: str) -> Path:
        valid_key = self._validate_key(key)
        return self._safe_child(f"{valid_key}.meta.json")

    def _body_path(self, key: str) -> Path:
        valid_key = self._validate_key(key)
        return self._safe_child(f"{valid_key}.body")

    def read_entry(self, key: str) -> tuple[dict[str, Any], bytes] | None:
        meta_path = self._meta_path(key)
        body_path = self._body_path(key)
        if not meta_path.is_file() or not body_path.is_file():
            return None
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
            body = body_path.read_bytes()
            if not isinstance(meta, dict) or "status" not in meta or "expires_at" not in meta:
                return None
            return meta, body
        except (OSError, ValueError):
            return None

    def write_entry(
        self,
        key: str,
        *,
        status: int,
        headers: list[list[str]],
        etag: str | None,
        body: bytes,
        method: str,
        path_and_query: str,
        content_length: str | None = None,
    ) -> None:
        now = time.time()
        meta = {
            "status": int(status),
            "headers": headers,
            "etag": etag,
            "cached_at": now,
            "expires_at": now + self.ttl,
            "method": method,
            "path": path_and_query,
            "size": len(body),
            "content_length": content_length,
        }
        valid_key = self._validate_key(key)
        tid = threading.get_ident()
        pid = os.getpid()
        body_tmp = self._safe_child(f"{valid_key}.body.tmp.{pid}.{tid}")
        meta_tmp = self._safe_child(f"{valid_key}.meta.json.tmp.{pid}.{tid}")
        try:
            body_tmp.write_bytes(body)
            os.replace(body_tmp, self._body_path(key))
            meta_tmp.write_text(json.dumps(meta, separators=(",", ":")), encoding="utf-8")
            os.replace(meta_tmp, self._meta_path(key))
        finally:
            for tmp in (body_tmp, meta_tmp):
                try:
                    if tmp.exists():
                        tmp.unlink()
                except OSError:
                    pass

    def refresh_expiry(self, key: str, meta: dict[str, Any], new_etag: str | None = None) -> None:
        updated = dict(meta)
        now = time.time()
        updated["cached_at"] = now
        updated["expires_at"] = now + self.ttl
        if new_etag:
            updated["etag"] = new_etag
        valid_key = self._validate_key(key)
        tid = threading.get_ident()
        pid = os.getpid()
        meta_tmp = self._safe_child(f"{valid_key}.meta.json.tmp.{pid}.{tid}")
        try:
            meta_tmp.write_text(json.dumps(updated, separators=(",", ":")), encoding="utf-8")
            os.replace(meta_tmp, self._meta_path(key))
        finally:
            try:
                if meta_tmp.exists():
                    meta_tmp.unlink()
            except OSError:
                pass

    def count_entries(self) -> int:
        try:
            with os.scandir(self.cache_dir) as it:
                return sum(1 for entry in it if entry.name.endswith(".meta.json") and entry.is_file())
        except OSError:
            return 0


class CacheMetrics:
    """Thread-safe counters and last observed upstream rate-limit state."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.hits = 0
        self.misses = 0
        self.revalidated = 0
        self.errors = 0
        self.rate_limit_remaining: int | None = None

    def inc_hit(self) -> None:
        with self._lock:
            self.hits += 1

    def inc_miss(self) -> None:
        with self._lock:
            self.misses += 1

    def inc_revalidated(self) -> None:
        with self._lock:
            self.revalidated += 1

    def inc_error(self) -> None:
        with self._lock:
            self.errors += 1

    def update_rate_limit(self, headers: Any) -> None:
        if headers is None:
            return
        val = headers.get("X-RateLimit-Remaining")
        if val is None:
            return
        try:
            parsed = int(str(val).strip())
        except ValueError:
            return
        with self._lock:
            self.rate_limit_remaining = parsed

    def snapshot(self, *, cache_entries: int, token_mtime: int | None) -> dict[str, Any]:
        with self._lock:
            return {
                "hits": self.hits,
                "misses": self.misses,
                "revalidated": self.revalidated,
                "errors": self.errors,
                "cache_entries": cache_entries,
                "token_mtime": token_mtime,
                "rate_limit_remaining": self.rate_limit_remaining,
            }


def _sanitize_headers(raw_headers: Any) -> list[list[str]]:
    cleaned: list[list[str]] = []
    if raw_headers is None:
        return cleaned
    items = raw_headers.items() if hasattr(raw_headers, "items") else list(raw_headers)
    saw_content_type = False
    for k, v in items:
        kl = str(k).lower()
        if kl in HOP_BY_HOP_AND_SENSITIVE_HEADERS:
            continue
        if kl == "content-type":
            if not saw_content_type:
                cleaned.append(["Content-Type", _safe_content_type(str(v))])
                saw_content_type = True
            continue
        cleaned.append([_sanitize_header_value(str(k)), _sanitize_header_value(str(v))])
    if not saw_content_type:
        cleaned.append(["Content-Type", "application/octet-stream"])
    return cleaned


def _get_header_ci(headers: list[list[str]], name: str) -> str | None:
    target = name.lower()
    for k, v in headers:
        if k.lower() == target:
            return v
    return None


def _read_bounded(fp: Any, max_bytes: int) -> tuple[bytes, bool]:
    """Read up to max_bytes + 1 bytes in chunks.

    Returns (data, exceeded_limit). If exceeded_limit is True, caller must
    stream the rest from fp without caching.
    """
    chunks: list[bytes] = []
    total = 0
    limit = max_bytes + 1
    while total < limit:
        to_read = min(65536, limit - total)
        chunk = fp.read(to_read)
        if not chunk:
            return b"".join(chunks), False
        chunks.append(chunk)
        total += len(chunk)
    return b"".join(chunks), True


class ProxyApp:
    """Shared state and request execution for the GitHub API cache server."""

    def __init__(
        self,
        *,
        cache_dir: Path | str = DEFAULT_CACHE_DIR,
        ttl: int = DEFAULT_TTL,
        max_bytes: int = DEFAULT_MAX_BYTES,
        token_file: Path | str = DEFAULT_TOKEN_FILE,
        upstream_timeout: float = DEFAULT_UPSTREAM_TIMEOUT,
        connection_factory: Callable[[float], http.client.HTTPConnection] | None = None,
    ) -> None:
        self.store = CacheStore(cache_dir=cache_dir, ttl=ttl, max_bytes=max_bytes)
        self.tokens = TokenLoader(token_file=token_file)
        self.metrics = CacheMetrics()
        self.upstream_timeout = float(upstream_timeout)
        self._connection_factory = connection_factory

    def open_connection(self) -> http.client.HTTPConnection:
        if self._connection_factory is not None:
            return self._connection_factory(self.upstream_timeout)
        return http.client.HTTPSConnection(UPSTREAM_HOST, timeout=self.upstream_timeout)


class GitHubApiCacheHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "FactoryGHApiCache/1.0"

    @property
    def app(self) -> ProxyApp:
        return self.server.app  # type: ignore[attr-defined]

    def log_message(self, format: str, *args: Any) -> None:
        # Never log incoming/outgoing headers (such as Authorization) or raw control chars.
        logger.info("%s - %s", _sanitize_log(self.client_address[0]), _sanitize_log(format % args))

    def _send_json(
        self,
        status: int,
        payload: dict[str, Any],
        *,
        extra_headers: dict[str, str] | None = None,
        head_only: bool = False,
    ) -> None:
        body = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'none'")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        if not head_only:
            self.wfile.write(body)
        self.close_connection = True

    def _send_cached_or_buffered(
        self,
        *,
        status: int,
        headers: list[list[str]],
        body: bytes,
        x_cache: str,
        head_only: bool,
        content_length_override: str | None = None,
    ) -> None:
        self.send_response(status)
        sent_ct = False
        for k, v in headers:
            kl = k.lower()
            if kl in ("x-content-type-options", "content-security-policy"):
                continue
            if kl == "content-type":
                if not sent_ct:
                    self.send_header("Content-Type", _safe_content_type(v))
                    sent_ct = True
                continue
            self.send_header(_sanitize_header_value(k), _sanitize_header_value(v))
        if not sent_ct:
            self.send_header("Content-Type", "application/octet-stream")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'none'")
        self.send_header("X-Cache", x_cache)
        if head_only:
            if content_length_override is not None:
                self.send_header("Content-Length", _sanitize_header_value(content_length_override))
        else:
            self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if not head_only and body:
            self.wfile.write(body)
        self.close_connection = True

    def _handle_method_not_allowed(self) -> None:
        self._send_json(
            405,
            {"error": "Method Not Allowed", "allowed": ["GET", "HEAD"]},
            extra_headers={"Allow": "GET, HEAD"},
        )

    def send_error(self, code: int, message: str | None = None, explain: str | None = None) -> None:
        if code == 501:
            self._handle_method_not_allowed()
            return
        self._send_json(code, {"error": message or "Error"})

    def do_POST(self) -> None:
        self._handle_method_not_allowed()

    def do_PUT(self) -> None:
        self._handle_method_not_allowed()

    def do_PATCH(self) -> None:
        self._handle_method_not_allowed()

    def do_DELETE(self) -> None:
        self._handle_method_not_allowed()

    def do_OPTIONS(self) -> None:
        self._handle_method_not_allowed()

    def do_TRACE(self) -> None:
        self._handle_method_not_allowed()

    def do_CONNECT(self) -> None:
        self._handle_method_not_allowed()

    def do_HEAD(self) -> None:
        self._handle_read_request(head_only=True)

    def do_GET(self) -> None:
        self._handle_read_request(head_only=False)

    def _handle_read_request(self, *, head_only: bool) -> None:
        parsed_raw = urllib.parse.urlsplit(self.path)
        if not parsed_raw.scheme and not parsed_raw.netloc:
            if parsed_raw.path == "/healthz":
                self._send_json(200, {"status": "ok"}, head_only=head_only)
                return
            if parsed_raw.path == "/metrics":
                _, token_mtime = self.app.tokens.get_token_and_mtime()
                snapshot = self.app.metrics.snapshot(
                    cache_entries=self.app.store.count_entries(),
                    token_mtime=token_mtime,
                )
                self._send_json(200, snapshot, head_only=head_only)
                return

        try:
            safe_path, safe_query = validate_and_build_upstream_path(self.path)
        except PathValidationError as exc:
            self._send_json(exc.status, {"error": exc.message}, head_only=head_only)
            return

        method = "HEAD" if head_only else "GET"
        path_and_query = safe_path + (f"?{safe_query}" if safe_query else "")
        accept_header = _sanitize_header_value(self.headers.get("Accept", "application/vnd.github+json"))
        if not accept_header:
            accept_header = "application/vnd.github+json"
        cache_key = self.app.store.make_key(method, path_and_query, accept_header)

        with self.app.store.lock_for(cache_key):
            cached = self.app.store.read_entry(cache_key)
            now = time.time()

            if cached is not None:
                meta, body = cached
                if now < float(meta.get("expires_at", 0)):
                    self.app.metrics.inc_hit()
                    self._send_cached_or_buffered(
                        status=int(meta["status"]),
                        headers=list(meta.get("headers", [])),
                        body=body,
                        x_cache="HIT",
                        head_only=head_only,
                        content_length_override=meta.get("content_length"),
                    )
                    return

                etag = meta.get("etag")
                if etag:
                    revalidated_result = self._fetch_and_handle(
                        head_only=head_only,
                        path_and_query=path_and_query,
                        accept_header=accept_header,
                        cache_key=cache_key,
                        if_none_match=_sanitize_header_value(str(etag)),
                        stale_cached=(meta, body),
                    )
                    if revalidated_result:
                        return

            self._fetch_and_handle(
                head_only=head_only,
                path_and_query=path_and_query,
                accept_header=accept_header,
                cache_key=cache_key,
                if_none_match=None,
                stale_cached=None,
            )

    def _build_upstream_headers(
        self,
        *,
        accept_header: str,
        if_none_match: str | None = None,
    ) -> dict[str, str]:
        headers: dict[str, str] = {
            "Accept": accept_header or "application/vnd.github+json",
            "Accept-Encoding": "identity",
            "User-Agent": "heretek-factory-gh-api-cache/1.0",
        }
        raw_api_ver = self.headers.get("X-GitHub-Api-Version")
        if raw_api_ver:
            api_ver = _sanitize_header_value(raw_api_ver)
            if api_ver:
                headers["X-GitHub-Api-Version"] = api_ver
        token, _ = self.app.tokens.get_token_and_mtime()
        if token:
            headers["Authorization"] = f"Bearer {_sanitize_header_value(token)}"
        if if_none_match:
            headers["If-None-Match"] = _sanitize_header_value(if_none_match)
        return headers

    def _fetch_and_handle(
        self,
        *,
        head_only: bool,
        path_and_query: str,
        accept_header: str,
        cache_key: str,
        if_none_match: str | None,
        stale_cached: tuple[dict[str, Any], bytes] | None,
    ) -> bool:
        req_method = "HEAD" if head_only else "GET"
        headers = self._build_upstream_headers(
            accept_header=accept_header,
            if_none_match=if_none_match,
        )

        conn: http.client.HTTPConnection | None = None
        try:
            conn = self.app.open_connection()
            conn.request(req_method, path_and_query, headers=headers)
            resp = conn.getresponse()
            status = resp.status
            raw_headers = resp.headers
        except (http.client.HTTPException, OSError, TimeoutError) as exc:
            if conn is not None:
                try:
                    conn.close()
                except Exception:  # noqa: BLE001
                    pass
            self.app.metrics.inc_error()
            logger.warning(
                "Upstream request failed for %s: %s",
                _sanitize_log(path_and_query),
                type(exc).__name__,
            )
            self._send_json(
                502,
                {"error": "Upstream request failed", "detail": type(exc).__name__},
                head_only=head_only,
            )
            return True

        try:
            self.app.metrics.update_rate_limit(raw_headers)

            if status == 304 and stale_cached is not None:
                meta, cached_body = stale_cached
                new_etag = raw_headers.get("ETag") if raw_headers is not None else None
                self.app.store.refresh_expiry(cache_key, meta, new_etag=new_etag)
                self.app.metrics.inc_revalidated()
                self._send_cached_or_buffered(
                    status=int(meta["status"]),
                    headers=list(meta.get("headers", [])),
                    body=cached_body,
                    x_cache="REVALIDATED",
                    head_only=head_only,
                    content_length_override=meta.get("content_length"),
                )
                return True

            if status >= 500:
                self.app.metrics.inc_error()
            else:
                self.app.metrics.inc_miss()

            safe_headers = _sanitize_headers(raw_headers)
            upstream_content_length = raw_headers.get("Content-Length") if raw_headers is not None else None

            if head_only or status == 204:
                body = b""
                exceeded = False
            else:
                body, exceeded = _read_bounded(resp, self.app.store.max_bytes)

            if not exceeded:
                if status in CACHEABLE_STATUSES and len(body) <= self.app.store.max_bytes:
                    etag = _get_header_ci(safe_headers, "ETag")
                    self.app.store.write_entry(
                        cache_key,
                        status=status,
                        headers=safe_headers,
                        etag=etag,
                        body=body,
                        method=req_method,
                        path_and_query=path_and_query,
                        content_length=upstream_content_length,
                    )
                self._send_cached_or_buffered(
                    status=status,
                    headers=safe_headers,
                    body=body,
                    x_cache="MISS",
                    head_only=head_only,
                    content_length_override=upstream_content_length,
                )
                return True

            # Response exceeded max_bytes: stream remaining bytes without caching.
            self.send_response(status)
            for k, v in safe_headers:
                self.send_header(k, v)
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy", "default-src 'none'")
            self.send_header("X-Cache", "MISS")
            if upstream_content_length is not None:
                self.send_header("Content-Length", _sanitize_header_value(str(upstream_content_length)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            while True:
                chunk = resp.read(65536)
                if not chunk:
                    break
                self.wfile.write(chunk)
            self.close_connection = True
            return True
        finally:
            if conn is not None:
                try:
                    conn.close()
                except Exception:  # noqa: BLE001
                    pass


class GitHubApiCacheServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address: tuple[str, int], app: ProxyApp) -> None:
        self.app = app
        super().__init__(server_address, GitHubApiCacheHandler)


def _env_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    return int(raw)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default=os.environ.get("FACTORY_GH_CACHE_HOST", DEFAULT_HOST))
    parser.add_argument("--port", type=int, default=_env_int("FACTORY_GH_CACHE_PORT", DEFAULT_PORT))
    parser.add_argument("--cache-dir", default=os.environ.get("FACTORY_GH_CACHE_DIR", DEFAULT_CACHE_DIR))
    parser.add_argument("--ttl", type=int, default=_env_int("FACTORY_GH_CACHE_TTL", DEFAULT_TTL))
    parser.add_argument("--max-bytes", type=int, default=_env_int("FACTORY_GH_CACHE_MAX_BYTES", DEFAULT_MAX_BYTES))
    parser.add_argument("--token-file", default=os.environ.get("FACTORY_GH_TOKEN_FILE", DEFAULT_TOKEN_FILE))
    return parser.parse_args(argv)


def create_server(
    *,
    host: str | None = None,
    port: int | None = None,
    cache_dir: Path | str | None = None,
    ttl: int | None = None,
    max_bytes: int | None = None,
    token_file: Path | str | None = None,
) -> GitHubApiCacheServer:
    resolved_host = host if host is not None else os.environ.get("FACTORY_GH_CACHE_HOST", DEFAULT_HOST)
    resolved_port = port if port is not None else _env_int("FACTORY_GH_CACHE_PORT", DEFAULT_PORT)
    resolved_cache_dir = cache_dir if cache_dir is not None else os.environ.get("FACTORY_GH_CACHE_DIR", DEFAULT_CACHE_DIR)
    resolved_ttl = ttl if ttl is not None else _env_int("FACTORY_GH_CACHE_TTL", DEFAULT_TTL)
    resolved_max_bytes = max_bytes if max_bytes is not None else _env_int("FACTORY_GH_CACHE_MAX_BYTES", DEFAULT_MAX_BYTES)
    resolved_token_file = token_file if token_file is not None else os.environ.get("FACTORY_GH_TOKEN_FILE", DEFAULT_TOKEN_FILE)
    app = ProxyApp(
        cache_dir=resolved_cache_dir,
        ttl=resolved_ttl,
        max_bytes=resolved_max_bytes,
        token_file=resolved_token_file,
    )
    return GitHubApiCacheServer((resolved_host, resolved_port), app)


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    args = parse_args([] if argv is None else argv)
    server = create_server(
        host=args.host,
        port=args.port,
        cache_dir=args.cache_dir,
        ttl=args.ttl,
        max_bytes=args.max_bytes,
        token_file=args.token_file,
    )

    def _shutdown(signum: int, _frame: Any) -> None:
        logger.info("Received signal %d; shutting down", signum)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    logger.info(
        "gh_api_cache listening on %s:%d cache_dir=%s ttl=%ds max_bytes=%d",
        args.host,
        args.port,
        args.cache_dir,
        args.ttl,
        args.max_bytes,
    )
    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

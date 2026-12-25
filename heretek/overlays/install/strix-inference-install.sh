#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jaedync/crucible-strix-halo

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zstd \
  python3 \
  build-essential \
  cmake \
  libdrm-dev
msg_ok "Installed Dependencies"

msg_info "Installing uv"
if ! command -v uv >/dev/null 2>&1; then
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 300 https://astral.sh/uv/install.sh | sh
  ln -sf "$HOME/.local/bin/uv" /usr/local/bin/uv
fi
msg_ok "Installed uv"

msg_info "Installing Crucible and Artlite"
curl -fsSL "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func" -o /usr/local/bin/heretek-tap-pkg.func
# shellcheck source=/dev/null
source /usr/local/bin/heretek-tap-pkg.func
tap_pkg_install crucible latest "${TAP_ARCH:-linux-x86_64}" || exit 1
tap_pkg_install artlite latest "${TAP_ARCH:-linux-x86_64}" || exit 1
msg_ok "Installed Crucible and Artlite"

mkdir -p /opt/crucible/models /var/lib/crucible/kv-cache /opt/artlite

msg_info "Configuring Crucible"
cat <<EOF >/opt/crucible/crucible.env
# Crucible GPU engine settings. Apply changes with: systemctl restart crucible-llm
# Options are listed by: crucible serve --help

# Model checkpoint or Hugging Face repo id. No model is downloaded by this
# installer; point this at a local checkpoint or a repo id the engine can load.
CRUCIBLE_MODEL=ProCreations/Qwen4-35B-A3B-EXL3-5.05bpw

CRUCIBLE_HOST=127.0.0.1
CRUCIBLE_PORT=13309
CRUCIBLE_PLE_HOST=1
# Server options after "serve <model>", for example: --ctx 32768 --spec 7 --lookup 7
CRUCIBLE_ARGS=--vision --state-dir /var/lib/crucible/kv-cache
EOF
msg_ok "Configured Crucible"

msg_info "Configuring Artlite"
cat <<'EOF' >/opt/artlite/artlite.env
# Artlite NPU engine settings. Apply changes with: systemctl restart artlite-npu
# The server runs in multi-model (router) mode: with no single model it serves
# every model in ARTLITE_MODELS_DIR and loads it on first request. Put GGUF
# model files there (for example Qwen3-Embedding, Qwen3-Reranker-4B,
# vllm-sr/Decision-2.0-Kai-0.6B and LFM3-Audio); this installer downloads none.

ARTLITE_HOST=127.0.0.1
ARTLITE_PORT=13307
ARTLITE_MODELS_DIR=/opt/artlite/models
# Server options, for example: --models-max 2
ARTLITE_ARGS=
EOF
mkdir -p /opt/artlite/models
msg_ok "Configured Artlite"

if [[ -c /dev/accel/accel0 && -x /opt/artlite/current/bin/artlite-probe ]]; then
  msg_info "Probing NPU (/dev/accel/accel0)"
  /opt/artlite/current/bin/artlite-probe || msg_warn "Artlite probe failed; check journalctl -fu artlite-npu after first start"
  msg_ok "Probed NPU"
else
  msg_warn "No /dev/accel/accel0 in container; Artlite NPU routes need the accel passthrough from the host"
fi

msg_info "Creating Services"
cat <<'EOF' >/etc/systemd/system/crucible-llm.service
[Unit]
Description=Crucible LLM inference server (Strix Halo iGPU)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/crucible/crucible.env
ExecStart=/opt/crucible/current/bin/crucible serve ${CRUCIBLE_MODEL} --host ${CRUCIBLE_HOST} --port ${CRUCIBLE_PORT} $CRUCIBLE_ARGS
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=10
LimitNOFILE=65535
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/artlite-npu.service
[Unit]
Description=Artlite NPU inference server (XDNA 2)
After=network-online.target crucible-llm.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/artlite/artlite.env
Environment=ARTLITE_MODELS_DIR=${ARTLITE_MODELS_DIR}
ExecStartPre=/bin/true
ExecStart=/opt/artlite/current/bin/artlite-server --host ${ARTLITE_HOST} --port ${ARTLITE_PORT} --models-dir ${ARTLITE_MODELS_DIR} $ARTLITE_ARGS
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=10
LimitNOFILE=65535
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/inference-router.service
[Unit]
Description=Strix inference router (:13310 to Crucible and Artlite)
After=network-online.target crucible-llm.service artlite-npu.service
Wants=network-online.target crucible-llm.service artlite-npu.service

[Service]
Type=simple
Environment=ROUTER_HOST=0.0.0.0
Environment=ROUTER_PORT=13310
Environment=ROUTER_MAX_BODY_BYTES=67108864
Environment=CRUCIBLE_URL=http://127.0.0.1:13309
Environment=ARTLITE_URL=http://127.0.0.1:13307
ExecStart=/usr/bin/python3 /usr/local/bin/inference-router.py
TimeoutStartSec=infinity
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Services"

msg_info "Writing Inference Router"
cat <<'PYEOF' >/usr/local/bin/inference-router.py
#!/usr/bin/env python3
"""Unified Strix Halo inference router.

Chat completions and Anthropic messages go to Crucible on the iGPU.
Embeddings, rerank, decisions (systemone/classify) and audio go to Artlite
on the NPU. /v1/models and /health merge both backends. Everything else is
forwarded unchanged (method, path, query, headers, body) with streamed
responses, so streaming chat completions and SSE audio pass through.
Only the Python 3 standard library is used.
"""
import http.client
import json
import os
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ.get("ROUTER_HOST", "0.0.0.0")
try:
    PORT = int(os.environ.get("ROUTER_PORT", "13310"))
except ValueError:
    PORT = 13310
# Cap on buffered request bodies. Chat/audio payloads can be large, but an
# unbounded buffer lets any client exhaust router memory; reject over-cap
# requests with 413 before the body is fully buffered.
try:
    MAX_BODY_BYTES = int(os.environ.get("ROUTER_MAX_BODY_BYTES", str(64 * 1024 * 1024)))
except ValueError:
    MAX_BODY_BYTES = 64 * 1024 * 1024
if MAX_BODY_BYTES <= 0:
    MAX_BODY_BYTES = 64 * 1024 * 1024
CRUCIBLE = urllib.parse.urlparse(os.environ.get("CRUCIBLE_URL", "http://127.0.0.1:13309"))
ARTLITE = urllib.parse.urlparse(os.environ.get("ARTLITE_URL", "http://127.0.0.1:13307"))

GPU_PATHS = ("/v1/chat/completions", "/v1/messages")
NPU_PATHS = (
    "/v1/embeddings",
    "/v1/rerank",
    "/v1/systemone",
    "/classify",
    "/v1/audio/transcriptions",
    "/v1/audio/speech",
)
HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailer", "transfer-encoding", "upgrade",
}


def backend_for(path):
    if path in GPU_PATHS:
        return CRUCIBLE
    return ARTLITE


def send_json(handler, status, payload):
    body = json.dumps(payload).encode()
    handler.send_response(status)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(body)))
    handler.end_headers()
    if handler.command != "HEAD":
        handler.wfile.write(body)


def fetch_json(backend, path):
    """Return (status, parsed json) or (0, None) when unreachable."""
    try:
        conn = http.client.HTTPConnection(backend.hostname, backend.port or 80, timeout=10)
        try:
            conn.request("GET", path)
            resp = conn.getresponse()
            raw = resp.read()
        finally:
            conn.close()
    except OSError:
        return 0, None
    try:
        return resp.status, json.loads(raw or b"{}")
    except ValueError:
        return resp.status, None


class BodyError(Exception):
    """Request body framing or size is invalid; `status` is the reply code."""

    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _read_body(self):
        # Chunked transfer has no Content-Length; decode it so the body is
        # forwarded instead of silently becoming an empty request upstream.
        # Framing is validated strictly: a malformed chunk-size line (or a
        # short read/truncated chunk) rejects the request instead of
        # forwarding the decoded prefix as if the body were complete.
        # Bodies are capped at MAX_BODY_BYTES; over-cap requests are
        # rejected with 413 before the full body is buffered.
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            body = bytearray()
            while True:
                size_line = self.rfile.readline(65536)
                if not size_line:
                    raise BodyError(400, "truncated chunked body")
                try:
                    size = int(size_line.split(b";")[0].strip(), 16)
                except ValueError:
                    raise BodyError(400, "malformed chunk-size line")
                # int() accepts a leading '-': a negative size would pass
                # the cap check below (len(body) + size > cap is False)
                # and read(-1) would block reading to EOF unbounded.
                if size < 0:
                    raise BodyError(400, "malformed chunk-size line")
                if size == 0:
                    # Consume trailers up to the blank line.
                    while True:
                        trailer = self.rfile.readline(65536)
                        if trailer in (b"\r\n", b"\n", b""):
                            break
                    break
                if len(body) + size > MAX_BODY_BYTES:
                    raise BodyError(413, "request body too large")
                chunk = self.rfile.read(size)
                if len(chunk) != size:
                    raise BodyError(400, "truncated chunk data")
                body += chunk
                crlf = self.rfile.read(2)  # trailing CRLF after each chunk
                if len(crlf) != 2:
                    raise BodyError(400, "truncated chunk terminator")
            return bytes(body)
        length = self.headers.get("Content-Length")
        if length is None:
            return b""
        try:
            n = int(length)
        except ValueError:
            raise BodyError(400, "invalid Content-Length")
        if n < 0:
            raise BodyError(400, "invalid Content-Length")
        if n > MAX_BODY_BYTES:
            raise BodyError(413, "request body too large")
        body = self.rfile.read(n) if n > 0 else b""
        if len(body) != n:
            raise BodyError(400, "truncated body")
        return body

    def _merged_models(self):
        data = []
        seen = set()
        for backend in (CRUCIBLE, ARTLITE):
            status, payload = fetch_json(backend, "/v1/models")
            if status != 200 or not isinstance(payload, dict):
                continue
            for item in payload.get("data") or []:
                if not isinstance(item, dict):
                    continue
                mid = item.get("id")
                if mid in seen:
                    continue
                seen.add(mid)
                data.append(item)
        return {"object": "list", "data": data}

    def _merged_health(self):
        backends = {}
        healthy = 0
        for name, backend in (("crucible", CRUCIBLE), ("artlite", ARTLITE)):
            status, payload = fetch_json(backend, "/health")
            if status == 200 and isinstance(payload, dict):
                backends[name] = payload
                healthy += 1
            elif status:
                backends[name] = {"status": "error", "http_status": status}
            else:
                backends[name] = {"status": "unreachable"}
        overall = "ok" if healthy == 2 else ("degraded" if healthy == 1 else "error")
        return {"status": overall, "backends": backends}

    def _proxy(self, backend, path):
        try:
            body = self._read_body() if self.command in ("POST", "PUT", "PATCH") else b""
        except BodyError as exc:
            self.close_connection = True
            send_json(self, exc.status, {"error": {"message": exc.message}})
            return
        headers = {}
        for key, value in self.headers.items():
            if key.lower() in HOP_BY_HOP or key.lower() in ("host", "content-length"):
                continue
            headers[key] = value
        conn = http.client.HTTPConnection(backend.hostname, backend.port or 80, timeout=3600)
        try:
            conn.request(self.command, path, body=body or None, headers=headers)
            resp = conn.getresponse()
        except OSError as exc:
            send_json(self, 502, {"error": {"message": "backend unreachable: %s" % exc}})
            return
        try:
            self.send_response(resp.status, resp.reason)
            has_length = False
            for key, value in resp.getheaders():
                if key.lower() in HOP_BY_HOP:
                    continue
                if key.lower() == "content-length":
                    has_length = True
                self.send_header(key, value)
            if not has_length and resp.chunked:
                self.send_header("Transfer-Encoding", "chunked")
            elif not has_length:
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()
            if self.command != "HEAD":
                if resp.chunked:
                    while True:
                        chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                    self.wfile.write(b"0\r\n\r\n")
                else:
                    while True:
                        chunk = resp.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
            self.wfile.flush()
        finally:
            conn.close()

    def _handle(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path == "/health" and self.command == "GET":
            send_json(self, 200, self._merged_health())
            return
        if path == "/v1/models" and self.command == "GET":
            send_json(self, 200, self._merged_models())
            return
        if path in GPU_PATHS or path in NPU_PATHS:
            self._proxy(backend_for(path), self.path)
            return
        send_json(
            self, 404,
            {"error": {"message": "no route for %s %s" % (self.command, path)}},
        )

    do_GET = _handle
    do_POST = _handle
    do_PUT = _handle
    do_PATCH = _handle
    do_DELETE = _handle
    do_HEAD = _handle
    do_OPTIONS = _handle


if __name__ == "__main__":
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
PYEOF
chmod +x /usr/local/bin/inference-router.py
msg_ok "Wrote Inference Router"

systemctl enable -q crucible-llm artlite-npu inference-router
# First start downloads/loads models and JIT-compiles Artlite kernels.
systemctl start --no-block crucible-llm artlite-npu inference-router
msg_ok "Started Services"

motd_ssh
customize
cleanup_lxc

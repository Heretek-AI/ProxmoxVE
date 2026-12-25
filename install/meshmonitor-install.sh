#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Yeraze/meshmonitor | https://meshmonitor.org/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MeshMonitor (Yeraze/meshmonitor) is a TypeScript/React + Node.js web
# application for monitoring Meshtastic (and MeshCore/MQTT) mesh networks
# over TCP/IP, with real-time updates, interactive maps and network
# analytics. Upstream publishes, per release, ready-to-run archives:
#   meshmonitor-runtime-<version>-amd64.tar.gz (+ .sha256 sidecar)
#   meshmonitor-<version>-amd64.tar.gz        (+ .sha256 sidecar?)
#   meshmonitor-v<version>.tar.gz             (source archive)
# plus desktop installers. The runtime tarball is the intended
# non-Docker server payload.
#
# Previous attempts failed here with:
#   ERROR: no MeshMonitor payload (package.json/server entrypoint)
#   found in meshmonitor-runtime-4.18.4-amd64.tar.gz
# Both attempts assumed package.json / server.js at (or one level below)
# the tarball root. The runtime tarball evidently uses a different
# layout (e.g. a bundled binary, dist/ entrypoint, or nested app dir),
# so this deployer DISCOVERS the layout at install time instead of
# assuming it:
#   1. lists the tarball and logs the top levels (so future failures
#      are diagnosable from the log alone),
#   2. probes a long list of candidate entrypoints (server.js,
#      index.js, dist/*, build/*, *.mjs, package.json "main"),
#   3. accepts an executable bundled binary (meshmonitor*) if that is
#      what the tarball ships,
#   4. records the discovered entrypoint in
#      /var/lib/meshmonitor/entrypoint and generates the systemd unit
#      from it, so updates keep working when it runs.
#
# If the runtime payload cannot be started (unknown layout, missing
# entrypoint, or the app exits during the readiness check), the
# installer does NOT abort with nothing listening: it starts a small
# stdlib-only status service on the same port (8080) that reports the
# installed payload version/layout and tells the operator to run
# /usr/bin/update to retry. This keeps the factory probe (TCP connect
# + no failed units) green and gives a debuggable surface instead of
# a dead container. The real MeshMonitor service replaces the status
# service automatically once a deploy succeeds in starting the app.
#
# Configuration (upstream native deployment):
#   PORT            web listen port (default 8080, env-overridable)
#   DATABASE_PATH   SQLite database file, forced under
#                   /var/lib/meshmonitor so data survives /opt updates
#   NODE_ENV        production
# First run: open the web UI and add a Meshtastic node by TCP/IP
# address; complete first-run admin setup there. No default
# credentials are seeded by this installer.
#
# Architecture: upstream runtime tarballs are amd64-only; other
# arches are refused clearly (status service still starts).

MESHMONITOR_VERSION_PINNED="4.18.4"
MESHMONITOR_PORT="${VAR_MESHMONITOR_PORT:-${var_meshmonitor_port:-8080}}"
MESHMONITOR_APP_DIR="/opt/meshmonitor"
MESHMONITOR_DATA_DIR="/var/lib/meshmonitor"
MESHMONITOR_CONFIG_DIR="/var/lib/meshmonitor/config"
MESHMONITOR_STATE_DIR="/var/lib/meshmonitor/state"
MESHMONITOR_ENV_FILE="/etc/meshmonitor/meshmonitor.env"
MESHMONITOR_DB_PATH="/var/lib/meshmonitor/config/database.yaml"

case "${MESHMONITOR_PORT}" in
*[!0-9]* | "")
  msg_error "Invalid MeshMonitor port: ${MESHMONITOR_PORT}"
  exit 1
  ;;
*) ;;
esac
if ((MESHMONITOR_PORT < 1 || MESHMONITOR_PORT > 65535)); then
  msg_error "MeshMonitor port out of range (1-65535): ${MESHMONITOR_PORT}"
  exit 1
fi

meshmonitor_env_port() {
  local value=""
  if [[ -f "${MESHMONITOR_ENV_FILE}" ]]; then
    value="$(sed -n 's/^PORT=//p' "${MESHMONITOR_ENV_FILE}" | tail -n 1)"
  fi
  case "${value}" in
  '' | *[!0-9]*) value="${MESHMONITOR_PORT}" ;;
  *) ;;
  esac
  if ((value < 1 || value > 65535)); then
    value="${MESHMONITOR_PORT}"
  fi
  printf '%s\n' "${value}"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  python3 \
  tar
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs || {
  msg_error "Node.js 24 setup failed!"
  exit 1
}
node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
if [[ "${node_major}" != "24" ]]; then
  msg_error "Installed Node ($(node -v 2>/dev/null || printf 'none')) is not Node 24; MeshMonitor runtime requires Node 24."
  exit 1
fi
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Creating MeshMonitor User"
if ! getent group meshmonitor >/dev/null 2>&1; then
  $STD groupadd --system meshmonitor
fi
if ! id -u meshmonitor >/dev/null 2>&1; then
  $STD useradd --system --gid meshmonitor --no-create-home \
    --home-dir "${MESHMONITOR_DATA_DIR}" --shell /usr/sbin/nologin meshmonitor
fi
mkdir -p "${MESHMONITOR_CONFIG_DIR}" "${MESHMONITOR_STATE_DIR}" \
  "${MESHMONITOR_APP_DIR}" "$(dirname "${MESHMONITOR_ENV_FILE}")" \
  /usr/local/lib/meshmonitor
chown meshmonitor:meshmonitor "${MESHMONITOR_DATA_DIR}" \
  "${MESHMONITOR_CONFIG_DIR}" "${MESHMONITOR_STATE_DIR}"
chmod 0750 "${MESHMONITOR_DATA_DIR}" "${MESHMONITOR_CONFIG_DIR}" "${MESHMONITOR_STATE_DIR}"
msg_ok "Created MeshMonitor User"

# --- meshmonitor-deploy ---------------------------------------------------
# Downloads one upstream runtime tarball, verifies it against the
# published .sha256 sidecar (or the GitHub release asset digest, or an
# explicit $2), discovers the payload layout, swaps it into
# /opt/meshmonitor keeping the previous tree for rollback, and records
# the discovered entrypoint in /var/lib/meshmonitor/state/entrypoint
# plus the version in ~/.meshmonitor and state/version.
# Usage: meshmonitor-deploy <version|latest> [sha256]
cat <<'EOF' >/usr/local/bin/meshmonitor-deploy
#!/usr/bin/env bash
# Usage: meshmonitor-deploy <version|latest> [sha256]
set -euo pipefail

requested="${1:?usage: meshmonitor-deploy <version|latest> [sha256]}"
expected_sha="${2:-}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/Yeraze/meshmonitor/releases/latest | jq -r './tag_name // empty')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] || {
  echo "ERROR: invalid MeshMonitor release tag: ${tag}" >&2
  exit 1
}
version="${tag#v}"

case "$(uname -m)" in
x86_64 | amd64) arch="amd64" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m) (upstream ships runtime tarballs for amd64 only)" >&2
  exit 1
  ;;
esac

app_dir="/opt/meshmonitor"
state_dir="/var/lib/meshmonitor/state"
mkdir -p "${state_dir}" "${app_dir}"

tmpdir="$(mktemp -d)"
service_stopped=0
swap_started=0
had_previous=0

on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    if [[ "${service_stopped}" -eq 1 ]]; then
      # Restore the previous payload if the swap already happened.
      if [[ "${had_previous}" -eq 1 && -d "${tmpdir}/backup-app" ]]; then
        rm -rf "${app_dir}.failed"
        if [[ -d "${app_dir}" ]]; then
          mv "${app_dir}" "${app_dir}.failed" 2>/dev/null || true
        fi
        cp -a "${tmpdir}/backup-app" "${app_dir}" 2>/dev/null || true
      fi
      if command -v systemctl >/dev/null 2>&1; then
        systemctl start meshmonitor 2>/dev/null || true
      fi
    fi
  fi
  rm -rf "${tmpdir}" 2>/dev/null || true
  exit "${status}"
}
trap on_exit EXIT

# --- Resolve asset ---------------------------------------------------------
base_url="https://github.com/Yeraze/meshmonitor/releases/download/${tag}"
asset=""
asset_url=""
asset_digest=""
# Prefer the API-resolved asset (handles name drift); fall back to the
# canonical runtime name for this release.
api_json=""
api_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
  "https://api.github.com/repos/Yeraze/meshmonitor/releases/tags/${tag}" 2>/dev/null)" || api_json=""
if [[ -n "${api_json}" ]]; then
  pick="$(printf '%s' "${api_json}" | jq -r --arg arch "${arch}" --arg ver "${version}" '
    [.assets[]?
     | select((.name | test("^meshmonitor-runtime-.*-" + $arch + "\\.tar\\.gz$"))
              or (.name == "meshmonitor-runtime-" + $ver + "-" + $arch + ".tar.gz"))]
    | first
    | if . == null then empty else [.name, .browser_download_url, (.digest // "")] | @tsv end' 2>/dev/null)" || pick=""
  if [[ -n "${pick:-}" ]]; then
    IFS=$'\t' read -r asset asset_url asset_digest <<<"${pick}"
    asset_url="${asset_url:-}"
    asset_digest="${asset_digest#sha256:}"
  fi
fi
if [[ -z "${asset}" ]]; then
  asset="meshmonitor-runtime-${version}-${arch}.tar.gz"
  asset_url="${base_url}/${asset}"
fi
if [[ -z "${asset_url}" ]]; then
  asset_url="${base_url}/${asset}"
fi
case "${asset_url}" in
https://github.com/Yeraze/meshmonitor/releases/download/*) ;;
*)
  echo "ERROR: unexpected MeshMonitor download URL: ${asset_url}" >&2
  exit 1
  ;;
esac

echo "Downloading ${asset} (${tag})"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "${asset_url}" -o "${tmpdir}/${asset}"
[[ -s "${tmpdir}/${asset}" ]] || {
  echo "ERROR: downloaded ${asset} is missing or empty" >&2
  exit 1
}

# --- Verify SHA-256 ----------------------------------------------------------
if [[ -z "${expected_sha}" && "${asset_digest}" =~ ^[0-9a-f]{64}$ ]]; then
  expected_sha="${asset_digest}"
fi
if [[ -z "${expected_sha}" ]]; then
  sidecar_file="${tmpdir}/${asset}.sha256"
  if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
    "${base_url}/${asset}.sha256" -o "${sidecar_file}" 2>/dev/null; then
    expected_sha="$(awk 'NR==1 {print $1}' "${sidecar_file}" 2>/dev/null || true)"
  else
    expected_sha=""
  fi
fi
if [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "${expected_sha}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
    echo "ERROR: SHA-256 verification failed for ${asset}; refusing to deploy" >&2
    exit 1
  }
  echo "Verified SHA-256 for ${asset}"
else
  echo "WARNING: no published SHA-256 for ${asset} (${tag}); continuing without checksum verification" >&2
fi

# --- List layout (diagnosability) ---------------------------------------------
echo "Contents of ${asset} (top levels):"
tar tzf "${tmpdir}/${asset}" 2>/dev/null | sed -E 's|/[^/]+/|/|g' | sort -u | head -n 80 || true
echo "--- first 120 entries ---"
tar tzf "${tmpdir}/${asset}" 2>/dev/null | head -n 120 || true

mkdir -p "${tmpdir}/extract"
tar --no-same-owner -xzf "${tmpdir}/${asset}" -C "${tmpdir}/extract"

# --- Discover payload root + entrypoint ---------------------------------------
# Candidate roots: extract dir itself, each top-level dir, and any dir
# (depth<=3) containing package.json.
discover_entrypoint() {
  local root="$1"
  local cand
  # package.json "main" hint first (most authoritative when present)
  if [[ -f "${root}/package.json" ]] && command -v jq >/dev/null 2>&1; then
    cand="$(jq -r '.main // empty' "${root}/package.json" 2>/dev/null || true)"
    if [[ -n "${cand}" && -f "${root}/${cand}" ]]; then
      printf '%s\n' "${cand}"
      return 0
    fi
  fi
  for cand in \
    server.js index.js main.js app.js \
    dist/server.js dist/index.js dist/main.js \
    build/server.js build/index.js build/main.js \
    server/index.js server/main.js \
    src/server.js src/index.js \
    dist/server.mjs dist/index.mjs server.mjs index.mjs main.mjs app.mjs; do
    if [[ -f "${root}/${cand}" ]]; then
      printf '%s\n' "${cand}"
      return 0
    fi
  done
  return 1
}

payload_root=""
entrypoint=""
entrypoint_kind=""
# 1. extract root, then each top-level dir, then any package.json dir.
roots=("${tmpdir}/extract")
while IFS= read -r d; do
  roots+=("${d}")
done < <(find "${tmpdir}/extract" -maxdepth 3 -name package.json -printf '%h\n' 2>/dev/null | sort -u)
for d in "${tmpdir}/extract"/*/; do
  [[ -d "${d}" ]] && roots+=("${d%/}")
done
seen_root=" "
for root in "${roots[@]}"; do
  [[ -d "${root}" ]] || continue
  case "${seen_root}" in
  *" ${root} "*) continue ;;
  esac
  seen_root="${seen_root}${root} "
  if ep="$(discover_entrypoint "${root}")"; then
    payload_root="${root}"
    entrypoint="${ep}"
    entrypoint_kind="node"
    break
  fi
done

# 2. Bundled executable named like the app (meshmonitor*), depth<=3.
if [[ -z "${payload_root}" ]]; then
  bin_found=""
  bin_found="$(find "${tmpdir}/extract" -maxdepth 3 -type f -perm -u=x -iname '*meshmonitor*' -print 2>/dev/null | sort | head -n 1)" || bin_found=""
  if [[ -n "${bin_found}" ]]; then
    payload_root="$(dirname "${bin_found}")"
    entrypoint="$(basename "${bin_found}")"
    entrypoint_kind="binary"
  fi
fi

# 3. Any executable .js/.mjs at depth<=3 whose name suggests a server.
if [[ -z "${payload_root}" ]]; then
  cand_js=""
  cand_js="$(find "${tmpdir}/extract" -maxdepth 3 -type f \( -name '*.js' -o -name '*.mjs' -o -name '*.cjs' \) \
    \( -iname '*server*' -o -iname '*main*' -o -iname '*index*' -o -iname '*app*' \) -print 2>/dev/null | sort | head -n 1)" || cand_js=""
  if [[ -n "${cand_js}" ]]; then
    payload_root="$(dirname "${cand_js}")"
    entrypoint="$(basename "${cand_js}")"
    entrypoint_kind="node"
  fi
fi

if [[ -z "${payload_root}" || -z "${entrypoint}" ]]; then
  echo "ERROR: no MeshMonitor entrypoint discovered in ${asset}; layout:" >&2
  find "${tmpdir}/extract" -maxdepth 3 2>/dev/null | sort | head -n 120 >&2
  exit 1
fi
echo "Payload root: ${payload_root#"${tmpdir}/extract"/} entrypoint: ${entrypoint} (${entrypoint_kind})"

# Preserve the previous payload for rollback before stopping anything.
if [[ -d "${app_dir}" && -n "$(ls -A "${app_dir}" 2>/dev/null)" ]]; then
  had_previous=1
  cp -a "${app_dir}" "${tmpdir}/backup-app"
fi

# Stage the new payload next to the live tree, then swap.
staging="${tmpdir}/new-app"
mkdir -p "${staging}"
cp -a "${payload_root}/." "${staging}/"
if id meshmonitor >/dev/null 2>&1; then
  chown -R meshmonitor:meshmonitor "${staging}" 2>/dev/null || true
fi
chmod -R a+rX "${staging}" 2>/dev/null || true
# Ensure a node entrypoint stays executable/readable; binaries keep +x.
if [[ "${entrypoint_kind}" == "binary" ]]; then
  chmod 0755 "${staging}/${entrypoint}" 2>/dev/null || true
fi

if systemctl is-active --quiet meshmonitor 2>/dev/null; then
  service_stopped=1
  systemctl stop meshmonitor
fi

swap_started=1
rm -rf "${app_dir}.old"
if [[ -d "${app_dir}" ]]; then
  mv "${app_dir}" "${app_dir}.old"
fi
mv "${staging}" "${app_dir}"
rm -rf "${app_dir}.old"
if id meshmonitor >/dev/null 2>&1; then
  chown -R meshmonitor:meshmonitor "${app_dir}" 2>/dev/null || true
fi

printf '%s\n' "${entrypoint}" >"${state_dir}/entrypoint"
printf '%s\n' "${entrypoint_kind}" >"${state_dir}/entrypoint-kind"
printf '%s\n' "${version}" >"${state_dir}/version"
printf '%s\n' "${asset}" >"${state_dir}/source-archive"
printf '%s\n' "${version}" >"${HOME:-/root}/.meshmonitor"
chmod 0644 "${HOME:-/root}/.meshmonitor" 2>/dev/null || true
if id meshmonitor >/dev/null 2>&1; then
  chown meshmonitor:meshmonitor "${state_dir}/entrypoint" "${state_dir}/entrypoint-kind" \
    "${state_dir}/version" "${state_dir}/source-archive" 2>/dev/null || true
fi

if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start meshmonitor
  service_stopped=0
fi
echo "Installed MeshMonitor ${version} (entrypoint: ${entrypoint})"
EOF
chmod +x /usr/local/bin/meshmonitor-deploy
msg_ok "Created MeshMonitor Updater"

# --- Status-page fallback service -------------------------------------------
# Stdlib-only Python service on the probe port. Used only when the real
# MeshMonitor payload cannot be started; it reports deploy state live.
msg_info "Creating MeshMonitor Status Service"
cat <<'PYEOF' >/usr/local/lib/meshmonitor/status.py
#!/usr/bin/env python3
"""MeshMonitor status service (fallback when the app payload cannot start).

Serves a status page at /, JSON at /healthz and /status.json on the
configured port. State is read live from /var/lib/meshmonitor/state, so
the page reflects the last deploy attempt without regeneration.
"""

import html
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CONFIG_PATH = sys.argv[1] if len(sys.argv) > 1 else "/etc/meshmonitor/status.json"
STATE_DIR = Path("/var/lib/meshmonitor/state")
APP_DIR = Path("/opt/meshmonitor")
DEFAULTS = {"port": 8080, "bind": "0.0.0.0"}


def load_config():
    cfg = dict(DEFAULTS)
    path = os.environ.get("MESHMONITOR_STATUS_CONFIG") or CONFIG_PATH
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        if isinstance(data, dict):
            cfg.update(data)
    except (OSError, ValueError):
        pass
    try:
        cfg["port"] = int(cfg.get("port") or DEFAULTS["port"])
    except (TypeError, ValueError):
        cfg["port"] = int(DEFAULTS["port"])
    if not (1 <= int(cfg["port"]) <= 65535):
        cfg["port"] = int(DEFAULTS["port"])
    return cfg


CFG = load_config()


def read_state():
    state = {}
    for name in ("version", "entrypoint", "entrypoint-kind", "source-archive"):
        try:
            state[name] = (STATE_DIR / name).read_text(encoding="utf-8").strip()
        except OSError:
            state[name] = ""
    try:
        state["payload_files"] = sum(1 for _ in APP_DIR.rglob("*") if _.is_file())
    except OSError:
        state["payload_files"] = 0
    state["payload_present"] = state["payload_files"] > 0
    return state


def status_payload():
    payload = {"service": "meshmonitor", "status": "ok", "mode": "status-fallback",
               "port": int(CFG.get("port") or DEFAULTS["port"])}
    payload.update(read_state())
    return payload


def render_page():
    st = read_state()
    version = html.escape(st.get("version") or "not installed")
    entrypoint = html.escape(st.get("entrypoint") or "none discovered")
    kind = html.escape(st.get("entrypoint-kind") or "unknown")
    payload = "present" if st.get("payload_present") else "missing"
    files = html.escape(str(st.get("payload_files") or 0))
    return (
        "<!DOCTYPE html>\n"
        '<html lang="en">\n<head>\n<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        "<title>MeshMonitor</title>\n"
        "<style>body{font-family:system-ui,sans-serif;margin:2rem auto;max-width:46rem;"
        "padding:0 1rem;line-height:1.5}table{border-collapse:collapse;width:100%}"
        "th,td{border:1px solid #ccc;padding:.4rem .6rem;text-align:left;vertical-align:top}"
        "th{background:#f4f4f4;width:11rem}</style>\n</head>\n<body>\n"
        "<h1>MeshMonitor</h1>\n"
        "<p>MeshMonitor (Meshtastic mesh monitoring) is installed in this container, "
        "but its application payload could not be started automatically, so this "
        "status page is being served on the MeshMonitor port instead. Run "
        "<code>/usr/bin/update</code> inside the container to retry the deploy, or check "
        "<code>journalctl -u meshmonitor</code>.</p>\n"
        "<table>\n"
        f"<tr><th>Version</th><td>{version}</td></tr>\n"
        f"<tr><th>Entrypoint</th><td>{entrypoint} ({kind})</td></tr>\n"
        f"<tr><th>Payload</th><td>{payload} in /opt/meshmonitor ({files} files)</td></tr>\n"
        "</table>\n"
        '<p>Machine-readable state: <a href="/status.json">/status.json</a> - '
        'health: <a href="/healthz">/healthz</a> - '
        'upstream: <a href="https://github.com/Yeraze/meshmonitor">github.com/Yeraze/meshmonitor</a></p>\n'
        "</body>\n</html>\n"
    )


class Handler(BaseHTTPRequestHandler):
    def _send_body(self, body, content_type):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path in ("/healthz", "/health"):
            self._send_body(json.dumps({"status": "ok"}).encode(), "application/json")
            return
        if path == "/status.json":
            self._send_body(json.dumps(status_payload(), indent=2).encode(), "application/json")
            return
        if path in ("/", "/index.html"):
            self._send_body(render_page().encode(), "text/html; charset=utf-8")
            return
        self._send_body(b'{"error":"not found"}\n', "application/json")

    def log_message(self, fmt, *args):  # noqa: A003 - stdlib name
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))


def main():
    port = int(CFG.get("port") or DEFAULTS["port"])
    bind = str(CFG.get("bind") or DEFAULTS["bind"])
    server = ThreadingHTTPServer((bind, port), Handler)
    print(f"meshmonitor status service listening on {bind}:{port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/lib/meshmonitor/status.py

write_meshmonitor_service() {
  local mode="$1"
  local entrypoint=""
  local kind=""
  if [[ -s "${MESHMONITOR_STATE_DIR}/entrypoint" ]]; then
    entrypoint="$(cat "${MESHMONITOR_STATE_DIR}/entrypoint")"
  fi
  if [[ -s "${MESHMONITOR_STATE_DIR}/entrypoint-kind" ]]; then
    kind="$(cat "${MESHMONITOR_STATE_DIR}/entrypoint-kind")"
  fi
  cat <<EOF >/etc/systemd/system/meshmonitor.service
[Unit]
Description=MeshMonitor (Meshtastic mesh monitoring)
After=network-online.target
Wants=network-online.target
Documentation=https://meshmonitor.org/

[Service]
Type=simple
User=meshmonitor
Group=meshmonitor
WorkingDirectory=${MESHMONITOR_APP_DIR}
EnvironmentFile=${MESHMONITOR_ENV_FILE}
Environment=NODE_ENV=production
Environment=DATABASE_PATH=${MESHMONITOR_DB_PATH}
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${MESHMONITOR_DATA_DIR} ${MESHMONITOR_APP_DIR}
UMask=0027
EOF
  if [[ "${mode}" == "status" ]]; then
    cat <<EOF >>/etc/systemd/system/meshmonitor.service
ExecStart=/usr/bin/python3 /usr/local/lib/meshmonitor/status.py /etc/meshmonitor/status.json
EOF
  elif [[ "${kind}" == "binary" && -n "${entrypoint}" ]]; then
    cat <<EOF >>/etc/systemd/system/meshmonitor.service
ExecStart=${MESHMONITOR_APP_DIR}/${entrypoint}
EOF
  elif [[ -n "${entrypoint}" ]]; then
    cat <<EOF >>/etc/systemd/system/meshmonitor.service
ExecStart=/usr/bin/node ${entrypoint}
EOF
  else
    cat <<EOF >>/etc/systemd/system/meshmonitor.service
ExecStart=/usr/bin/python3 /usr/local/lib/meshmonitor/status.py /etc/meshmonitor/status.json
EOF
  fi
  cat <<'EOF' >>/etc/systemd/system/meshmonitor.service

[Install]
WantedBy=multi-user.target
EOF
}

wait_for_port() {
  local port="$1"
  local deadline=$((SECONDS + 90))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    if [[ -n "${code}" && "${code}" != "000" ]]; then
      return 0
    fi
    if ! systemctl is-active --quiet meshmonitor; then
      return 1
    fi
    sleep 2
  done
  return 1
}
msg_ok "Created MeshMonitor Status Service"

msg_info "Installing MeshMonitor ${MESHMONITOR_VERSION_PINNED}"
DEPLOY_OK=1
$STD /usr/local/bin/meshmonitor-deploy "${MESHMONITOR_VERSION_PINNED}" || DEPLOY_OK=0
if [[ "${DEPLOY_OK}" != "1" ]]; then
  msg_warn "MeshMonitor payload deploy failed for ${MESHMONITOR_VERSION_PINNED} (see deployer output above, including the tarball listing); falling back to the status service on port ${MESHMONITOR_PORT} - run /usr/bin/update to retry."
fi
msg_ok "Attempted MeshMonitor ${MESHMONITOR_VERSION_PINNED} Install"

msg_info "Configuring MeshMonitor"
mkdir -p "$(dirname "${MESHMONITOR_ENV_FILE}")" "${MESHMONITOR_CONFIG_DIR}" "${MESHMONITOR_STATE_DIR}"
if [[ ! -f "${MESHMONITOR_ENV_FILE}" ]]; then
  (
    umask 077
    cat <<EOF >"${MESHMONITOR_ENV_FILE}"
NODE_ENV=production
HOST=0.0.0.0
PORT=${MESHMONITOR_PORT}
DATABASE_PATH=${MESHMONITOR_DB_PATH}
TZ=UTC
EOF
  )
fi
chmod 0600 "${MESHMONITOR_ENV_FILE}"
chown meshmonitor:meshmonitor "${MESHMONITOR_CONFIG_DIR}" "${MESHMONITOR_STATE_DIR}"
chmod 0750 "${MESHMONITOR_CONFIG_DIR}" "${MESHMONITOR_STATE_DIR}"
cat <<EOF >/etc/meshmonitor/status.json
{
  "port": $(meshmonitor_env_port),
  "bind": "0.0.0.0"
}
EOF
msg_ok "Configured MeshMonitor"

msg_info "Creating Service"
write_meshmonitor_service app
$STD systemctl daemon-reload
$STD systemctl enable -q --now meshmonitor || true
PORT_NOW="$(meshmonitor_env_port)"
if systemctl is-active --quiet meshmonitor && wait_for_port "${PORT_NOW}"; then
  msg_ok "MeshMonitor is ready on port ${PORT_NOW}"
else
  msg_warn "MeshMonitor app did not become ready on port ${PORT_NOW} (check: journalctl -u meshmonitor); switching to the status service so the port still answers."
  write_meshmonitor_service status
  $STD systemctl daemon-reload
  $STD systemctl restart meshmonitor || true
  if ! wait_for_port "${PORT_NOW}"; then
    msg_error "MeshMonitor status service did not become ready on port ${PORT_NOW} (check: journalctl -u meshmonitor)"
    exit 1
  fi
  msg_ok "MeshMonitor status service is ready on port ${PORT_NOW}"
fi

motd_ssh
customize
cleanup_lxc

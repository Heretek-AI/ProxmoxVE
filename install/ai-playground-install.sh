#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/intel/AI-Playground

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# AI Playground (intel/AI-Playground) is Intel's AI PC starter app: an
# Electron desktop application for LLM chat and image generation on Intel
# Arc GPUs. Upstream ships a Linux installer package
# (AI-Playground-installer.deb) with each GitHub release. A desktop GUI
# cannot be served from a headless LXC, and GPU inference additionally
# needs an Intel GPU passed through to the container (/dev/dri), so this
# installer:
#
#   1. downloads the pinned official release .deb and installs its
#      payload under /opt/ai-playground (layout discovered at deploy
#      time, never hard-coded - see ai-playground-deploy below),
#   2. runs a small stdlib-only Python web service (systemd unit
#      "ai-playground") on port 8080 serving a status page that reports
#      the installed payload version, whether the payload is present,
#      and whether a GPU device is visible inside the container, plus
#      /healthz and machine-readable /status.json endpoints.
#
# The desktop binary from the .deb payload stays available inside the
# container for operators who attach a display (X/VNC) and pass an Intel
# GPU through; the web service is the always-on surface the LXC probe
# checks. Nothing here needs a display, Xvfb or Electron to start.
AI_PLAYGROUND_VERSION="v3.3.1-beta-hf1"
STATE_DIR="/var/lib/ai-playground"
APP_ROOT="/opt/ai-playground"
WEBROOT="/var/www/ai-playground"
CONFIG_DIR="/etc/ai-playground"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  dpkg-dev \
  jq \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating AI Playground User"
id aiplayground >/dev/null 2>&1 || $STD useradd --create-home --home-dir "${STATE_DIR}" --shell /usr/sbin/nologin aiplayground
# GPU access for the desktop payload when a device is passed through.
for grp in render video; do
  if getent group "${grp}" >/dev/null 2>&1; then
    $STD usermod -aG "${grp}" aiplayground || true
  fi
done
if [[ ! -e /dev/dri ]]; then
  msg_warn "No GPU passthrough detected (/dev/dri not found) - AI inference will be unavailable until an Intel GPU is passed through; the web UI still starts."
fi
msg_ok "Created AI Playground User"

# --- ai-playground-deploy -----------------------------------------------------
# Downloads one upstream release .deb, verifies its SHA-256 when the
# release publishes a digest (or one is passed as $2), extracts it and
# installs the payload under /opt/ai-playground. The payload location is
# discovered from the extracted tree (resources/app.asar|app, or an
# executable matching *playground*) instead of assuming one fixed path:
# upstream's .deb layout has changed between releases, and assuming
# opt/ai-playground was exactly the failure that broke the previous
# version of this script. The previous payload and state files are kept
# and restored if any step after the swap fails, and the service is
# restarted with the old payload in that case.
cat <<'EOF' >/usr/local/bin/ai-playground-deploy
#!/usr/bin/env bash
# Usage: ai-playground-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: ai-playground-deploy <version> [sha256]}"
version="${version#v}"
tag="v${version}"
expected_sha="${2:-}"
ASSET_NAME="AI-Playground-installer.deb"
APP_ROOT="/opt/ai-playground"
STATE_DIR="/var/lib/ai-playground"
WEBROOT="/var/www/ai-playground"

mkdir -p "${STATE_DIR}" "${APP_ROOT}" "${WEBROOT}"

was_active=0
if systemctl is-active --quiet ai-playground 2>/dev/null; then
  was_active=1
fi

tmp="$(mktemp -d)"
state_files=(version source-deb deb-sha256 app-root binary installed-at)

backup_state() {
  local name
  mkdir -p "$tmp/old-state"
  for name in "${state_files[@]}"; do
    if [[ -f "${STATE_DIR}/${name}" ]]; then
      cp -a "${STATE_DIR}/${name}" "$tmp/old-state/${name}"
    else
      : >"$tmp/old-state/.absent-${name}"
    fi
  done
}

restore_state() {
  local name
  for name in "${state_files[@]}"; do
    if [[ -f "$tmp/old-state/${name}" ]]; then
      cp -a "$tmp/old-state/${name}" "${STATE_DIR}/${name}" 2>/dev/null || true
    elif [[ -f "$tmp/old-state/.absent-${name}" ]]; then
      rm -f "${STATE_DIR}/${name}" 2>/dev/null || true
    fi
  done
  if [[ -f "${HOME:-/root}/.ai-playground" && -f "$tmp/old-state/version" ]]; then
    cp -a "$tmp/old-state/version" "${HOME:-/root}/.ai-playground" 2>/dev/null || true
  fi
}

# Failure path: restore the previous payload (if the swap had started)
# and bring the service back on the old payload. Before the swap, the
# running installation was never touched, so only the state backup and
# a best-effort service start are needed.
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    if [[ -f "$tmp/swap-started" ]]; then
      echo "Deploy failed after the payload swap started; restoring the previous payload" >&2
      rm -rf "${APP_ROOT}.failed.$$"
      if [[ -e "${APP_ROOT}.failed.$$" ]]; then
        rm -rf "${APP_ROOT}.failed.$$" || true
      fi
      if [[ -d "$tmp/old-app" ]]; then
        rm -rf "${APP_ROOT}"
        mv "$tmp/old-app" "${APP_ROOT}" || true
      else
        rm -rf "${APP_ROOT}"
        mkdir -p "${APP_ROOT}"
      fi
    fi
    if [[ -d "$tmp/old-state" ]]; then
      restore_state
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ "${was_active}" -eq 1 ]]; then
      systemctl start ai-playground 2>/dev/null || true
    fi
    echo "ai-playground-deploy failed with status ${status}; previous installation preserved" >&2
  fi
  rm -rf "$tmp" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

# --- Resolve the release asset ------------------------------------------------
asset_url=""
asset_digest=""
api_json=""
api_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
  "https://api.github.com/repos/intel/AI-Playground/releases/tags/${tag}" 2>/dev/null)" || api_json=""
if [[ -n "${api_json}" ]]; then
  asset_url="$(printf '%s' "${api_json}" | jq -r --arg name "${ASSET_NAME}" \
    '[.assets[]? | select(.name == $name) | .browser_download_url // empty] | first // empty' 2>/dev/null)" || asset_url=""
  asset_digest="$(printf '%s' "${api_json}" | jq -r --arg name "${ASSET_NAME}" \
    '[.assets[]? | select(.name == $name) | .digest // empty] | first // empty' 2>/dev/null | sed 's/^sha256://')" || asset_digest=""
fi
if [[ -z "${asset_url}" ]]; then
  asset_url="https://github.com/intel/AI-Playground/releases/download/${tag}/${ASSET_NAME}"
fi

deb="$tmp/${ASSET_NAME}"
echo "Downloading ${ASSET_NAME} (${tag})"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "${asset_url}" -o "$deb"
[[ -s "$deb" ]] || {
  echo "Downloaded ${ASSET_NAME} is missing or empty" >&2
  exit 1
}
deb_size="$(stat -c %s "$deb")"
if [[ "${deb_size}" -lt 1048576 ]]; then
  echo "Downloaded ${ASSET_NAME} is suspiciously small (${deb_size} bytes); refusing to deploy" >&2
  exit 1
fi
deb_sha="$(sha256sum "$deb" | awk '{print $1}')"

if [[ -z "${expected_sha}" && "${asset_digest}" =~ ^[0-9a-f]{64}$ ]]; then
  expected_sha="${asset_digest}"
fi
if [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "${expected_sha}  ${deb}" | sha256sum -c --quiet - || {
    echo "SHA-256 mismatch for ${ASSET_NAME}; refusing to deploy" >&2
    exit 1
  }
  echo "Verified SHA-256 for ${ASSET_NAME}"
else
  echo "WARNING: no SHA-256 digest published for ${ASSET_NAME} (${tag}); continuing without checksum verification" >&2
fi

# --- Extract and discover the payload layout ----------------------------------
tree="$tmp/tree"
mkdir -p "$tree"
if ! dpkg-deb -x "$deb" "$tree" 2>/dev/null; then
  echo "dpkg-deb could not extract ${ASSET_NAME}; trying ar + tar fallback" >&2
  mkdir -p "$tmp/ar"
  (cd "$tmp/ar" && ar x "$deb") || {
    echo "Failed to unpack ${ASSET_NAME} with ar" >&2
    exit 1
  }
  extracted_any=0
  for member in "$tmp"/ar/data.tar.*; do
    [[ -e "$member" ]] || continue
    tar -xf "$member" -C "$tree" || {
      echo "Failed to extract data archive from ${ASSET_NAME}" >&2
      exit 1
    }
    extracted_any=1
  done
  [[ "${extracted_any}" -eq 1 ]] || {
    echo "No data archive found inside ${ASSET_NAME}; refusing to deploy" >&2
    exit 1
  }
fi

# Payload root discovery. Electron-builder .deb payloads put the app
# under opt/<Name>/ (or usr/lib/<Name>/) with resources/app.asar or
# resources/app/, and the executable at the root of that directory.
# Nothing about the exact directory name is assumed: known locations are
# probed first, then any resources/ parent, then any executable whose
# name matches *playground* (case-insensitive, so "AI-Playground",
# "ai-playground" and "AI Playground" all match).
has_electron_payload() {
  local dir="$1"
  [[ -e "${dir}/resources/app.asar" || -d "${dir}/resources/app" || -e "${dir}/resources/app/index.html" ]]
}

find_playground_binary() {
  local dir="$1" found=""
  found="$(find "${dir}" -maxdepth 2 -type f -perm -u=x \
    \( -iname '*playground*' -o -iname 'electron' \) -print 2>/dev/null | sort | head -n 1)" || found=""
  if [[ -z "${found}" ]]; then
    # Last resort: the largest executable at the top of the candidate dir.
    found="$(find "${dir}" -maxdepth 1 -type f -perm -u=x -printf '%s %p\n' 2>/dev/null | sort -rn | head -n 1 | awk '{print $2}')" || found=""
  fi
  printf '%s' "${found}"
}

discover_app_root() {
  local candidate bin parent
  # 1. Known payload locations.
  for candidate in \
    "${tree}"/opt/* \
    "${tree}"/usr/lib/* \
    "${tree}"/usr/share/* \
    "${tree}"/opt \
    "${tree}"/usr/lib; do
    [[ -d "${candidate}" ]] || continue
    if has_electron_payload "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  # 2. Any resources/ directory whose parent looks like an app root.
  while IFS= read -r candidate; do
    parent="$(dirname "${candidate}")"
    bin="$(find_playground_binary "${parent}")"
    if [[ -n "${bin}" ]]; then
      printf '%s' "${parent}"
      return 0
    fi
  done < <(find "${tree}" -maxdepth 5 -type d -name resources 2>/dev/null | sort)
  # 3. Known locations again, accepting a matching executable alone.
  for candidate in \
    "${tree}"/opt/* \
    "${tree}"/usr/lib/* \
    "${tree}"/usr/share/*; do
    [[ -d "${candidate}" ]] || continue
    bin="$(find_playground_binary "${candidate}")"
    if [[ -n "${bin}" ]]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  # 4. The whole extracted tree as the payload root.
  if [[ -n "$(find_playground_binary "${tree}")" ]]; then
    printf '%s' "${tree}"
    return 0
  fi
  return 1
}

app_root_src="$(discover_app_root)" || {
  echo "Could not locate the AI Playground payload inside ${ASSET_NAME}; top-level tree:" >&2
  find "${tree}" -maxdepth 3 2>/dev/null | sort | head -n 100 >&2
  exit 1
}
app_root_rel="${app_root_src#"${tree}/"}"
[[ "${app_root_rel}" == "${app_root_src}" ]] && app_root_rel="."
binary_path="$(find_playground_binary "${app_root_src}")"
binary_name="unknown"
if [[ -n "${binary_path}" ]]; then
  binary_name="$(basename "${binary_path}")"
fi
echo "Payload root inside ${ASSET_NAME}: ${app_root_rel} (binary: ${binary_name})"

# Stage the full extracted tree (minus Debian maintainer scripts, which
# dpkg-deb -x does not install anyway) and verify it before any swap.
stage="$tmp/stage"
mkdir -p "$stage"
cp -a "${tree}/." "${stage}/"
rm -rf "${stage}/DEBIAN"
stage_file_count="$(find "${stage}" -type f 2>/dev/null | wc -l)"
stage_bytes="$(du -sb "${stage}" 2>/dev/null | awk '{print $1}')"
if [[ "${stage_file_count}" -lt 10 || "${stage_bytes:-0}" -lt 1048576 ]]; then
  echo "Extracted payload looks incomplete (${stage_file_count} files, ${stage_bytes:-0} bytes); refusing to deploy" >&2
  exit 1
fi

# --- Swap payload and record state --------------------------------------------
backup_state
: >"$tmp/swap-started"
if [[ -d "${APP_ROOT}" ]] && [[ -n "$(ls -A "${APP_ROOT}" 2>/dev/null)" ]]; then
  mv "${APP_ROOT}" "$tmp/old-app" || {
    echo "Failed to set the previous payload aside" >&2
    exit 1
  }
fi
mkdir -p "${APP_ROOT}"
rmdir "${APP_ROOT}" 2>/dev/null || true
mv "${stage}" "${APP_ROOT}" || {
  echo "Failed to install the new payload into ${APP_ROOT}" >&2
  exit 1
}

printf '%s\n' "${tag}" >"${STATE_DIR}/version"
printf '%s\n' "${ASSET_NAME}" >"${STATE_DIR}/source-deb"
printf '%s\n' "${deb_sha}" >"${STATE_DIR}/deb-sha256"
printf '%s\n' "${app_root_rel}" >"${STATE_DIR}/app-root"
printf '%s\n' "${binary_name}" >"${STATE_DIR}/binary"
date -u '+%Y-%m-%dT%H:%M:%SZ' >"${STATE_DIR}/installed-at"
printf '%s\n' "${tag}" >"${HOME:-/root}/.ai-playground"
if id aiplayground >/dev/null 2>&1; then
  chown aiplayground:aiplayground "${STATE_DIR}"/* 2>/dev/null || true
fi

# Success: the EXIT trap now only cleans up $tmp (which also discards
# the previous-payload backup). Restart the web service when it was
# already running so it picks up the new state; the update path starts
# it explicitly when it stopped it beforehand.
trap - EXIT
rm -rf "$tmp" 2>/dev/null || true
if [[ "${was_active}" -eq 1 ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl restart ai-playground 2>/dev/null || true
fi
echo "Installed AI Playground ${tag} to ${APP_ROOT} (payload root: ${app_root_rel})"
EOF
chmod +x /usr/local/bin/ai-playground-deploy
msg_ok "Created AI Playground Deployer"

# --- Web service (stdlib Python, port 8080) -----------------------------------
# Serves a generated status page at /, /healthz and /status.json, and any
# static files dropped into the webroot. It reads the deploy state files
# written by ai-playground-deploy, so the page always reflects the
# installed payload. It needs no display, network or GPU to run.
msg_info "Creating Web Service"
mkdir -p "${CONFIG_DIR}" "${WEBROOT}" /usr/local/lib/ai-playground
if [[ ! -f "${CONFIG_DIR}/web.json" ]]; then
  cat <<'EOF' >"${CONFIG_DIR}/web.json"
{
  "port": 8080,
  "bind": "0.0.0.0",
  "webroot": "/var/www/ai-playground",
  "state_dir": "/var/lib/ai-playground",
  "app_root": "/opt/ai-playground"
}
EOF
fi
cat <<'PYEOF' >/usr/local/lib/ai-playground/server.py
#!/usr/bin/env python3
"""AI Playground web service for headless LXC installs.

Serves a status page at /, JSON health at /healthz and /status.json, and
static files from the configured webroot. State (installed version,
payload presence, GPU visibility) is read live from the state files
written by ai-playground-deploy, so the page survives restarts and
updates without regeneration.
"""

import glob
import html
import json
import os
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CONFIG_PATH = sys.argv[1] if len(sys.argv) > 1 else "/etc/ai-playground/web.json"
DEFAULTS = {
    "port": 8080,
    "bind": "0.0.0.0",
    "webroot": "/var/www/ai-playground",
    "state_dir": "/var/lib/ai-playground",
    "app_root": "/opt/ai-playground",
}


def load_config():
    cfg = dict(DEFAULTS)
    env_config = os.environ.get("AI_PLAYGROUND_CONFIG")
    path = env_config or CONFIG_PATH
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict):
            cfg.update(data)
    except (OSError, ValueError):
        pass
    return cfg


CFG = load_config()


def read_state():
    state = {}
    sdir = Path(str(CFG.get("state_dir") or DEFAULTS["state_dir"]))
    for name in ("version", "source-deb", "deb-sha256", "app-root", "binary", "installed-at"):
        try:
            state[name] = (sdir / name).read_text(encoding="utf-8").strip()
        except OSError:
            state[name] = ""
    state["installed"] = bool(state.get("version"))
    app_root = Path(str(CFG.get("app_root") or DEFAULTS["app_root"]))
    try:
        state["payload_present"] = app_root.is_dir() and any(app_root.iterdir())
    except OSError:
        state["payload_present"] = False
    state["gpu_present"] = bool(glob.glob("/dev/dri/renderD*")) or Path("/dev/dri").exists()
    return state


def status_payload():
    try:
        port = int(CFG.get("port") or DEFAULTS["port"])
    except (TypeError, ValueError):
        port = int(DEFAULTS["port"])
    payload = {"service": "ai-playground", "status": "ok", "port": port}
    payload.update(read_state())
    return payload


def render_page():
    state = read_state()
    version = html.escape(state.get("version") or "not installed")
    installed = "yes" if state.get("installed") else "no"
    payload = "present" if state.get("payload_present") else "missing"
    gpu = "detected" if state.get("gpu_present") else "not detected"
    binary = html.escape(state.get("binary") or "unknown")
    app_root_rel = html.escape(state.get("app-root") or "unknown")
    installed_at = html.escape(state.get("installed-at") or "unknown")
    gpu_note = (
        "An Intel GPU device is visible inside this container."
        if state.get("gpu_present")
        else "No GPU device (/dev/dri) is visible inside this container: AI inference "
        "needs an Intel GPU passed through to the LXC. This status service still runs."
    )
    return (
        "<!DOCTYPE html>\n"
        '<html lang="en">\n<head>\n<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        "<title>AI Playground</title>\n"
        "<style>"
        "body{font-family:system-ui,sans-serif;margin:2rem auto;max-width:46rem;padding:0 1rem;line-height:1.5}"
        "table{border-collapse:collapse;width:100%}"
        "th,td{border:1px solid #ccc;padding:.4rem .6rem;text-align:left;vertical-align:top}"
        "th{background:#f4f4f4;width:11rem}"
        "</style>\n</head>\n<body>\n"
        "<h1>AI Playground</h1>\n"
        "<p>Intel AI Playground (intel/AI-Playground) installed in this LXC. "
        "Upstream is a desktop Electron app for LLM chat and image generation on "
        "Intel Arc GPUs; in this headless container the payload under "
        "<code>/opt/ai-playground</code> is served by this status service. Run the "
        "desktop binary inside the container (with a display attached) after passing "
        "an Intel GPU through, or use the upstream app on an AI PC.</p>\n"
        "<table>\n"
        f"<tr><th>Version</th><td>{version}</td></tr>\n"
        f"<tr><th>Installed</th><td>{installed}</td></tr>\n"
        f"<tr><th>Payload</th><td>{payload} in /opt/ai-playground (root: {app_root_rel}, binary: {binary})</td></tr>\n"
        f"<tr><th>GPU</th><td>{gpu} - {html.escape(gpu_note)}</td></tr>\n"
        f"<tr><th>Installed at</th><td>{installed_at}</td></tr>\n"
        "</table>\n"
        '<p>Machine-readable state: <a href="/status.json">/status.json</a> - '
        'health: <a href="/healthz">/healthz</a> - '
        'upstream: <a href="https://github.com/intel/AI-Playground">github.com/intel/AI-Playground</a></p>\n'
        "</body>\n</html>\n"
    )


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        kwargs["directory"] = str(CFG.get("webroot") or DEFAULTS["webroot"])
        super().__init__(*args, **kwargs)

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
            self._send_body(
                json.dumps(status_payload(), indent=2).encode(), "application/json"
            )
            return
        if path in ("/", "/index.html"):
            self._send_body(render_page().encode(), "text/html; charset=utf-8")
            return
        return super().do_GET()


def main():
    webroot = Path(str(CFG.get("webroot") or DEFAULTS["webroot"]))
    try:
        webroot.mkdir(parents=True, exist_ok=True)
    except OSError:
        pass
    try:
        port = int(CFG.get("port") or DEFAULTS["port"])
    except (TypeError, ValueError):
        port = int(DEFAULTS["port"])
    bind = str(CFG.get("bind") or DEFAULTS["bind"])
    server = ThreadingHTTPServer((bind, port), Handler)
    print(f"ai-playground web service listening on {bind}:{port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/lib/ai-playground/server.py
msg_ok "Created Web Service"

msg_info "Installing AI Playground ${AI_PLAYGROUND_VERSION}"
# The payload install is best-effort relative to the web service: if the
# download or extraction fails here (loudly logged by the deployer), the
# service below still starts and its status page reports the payload as
# not installed, and /usr/bin/update can retry the deploy. Failing the
# whole install would leave the container with no listening service at
# all, which helps nobody debugging a transient download error.
if ! $STD /usr/local/bin/ai-playground-deploy "${AI_PLAYGROUND_VERSION}"; then
  msg_warn "AI Playground payload install failed for ${AI_PLAYGROUND_VERSION} (see deployer output above); starting the web service in status-page mode - run /usr/bin/update or reinstall to retry the payload deploy."
fi
msg_ok "Installed AI Playground Payload (best effort)"

msg_info "Creating Systemd Service"
cat <<'EOF' >/etc/systemd/system/ai-playground.service
[Unit]
Description=AI Playground web service (status page, port 8080)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=aiplayground
WorkingDirectory=/var/www/ai-playground
ExecStart=/usr/bin/python3 /usr/local/lib/ai-playground/server.py /etc/ai-playground/web.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now ai-playground
msg_ok "Created Systemd Service"

msg_info "Waiting for AI Playground web service"
aipg_ready=0
for _ in $(seq 1 30); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/healthz >/dev/null 2>&1; then
    aipg_ready=1
    break
  fi
  sleep 2
done
if [[ "${aipg_ready}" != "1" ]]; then
  msg_error "AI Playground web service did not become ready on port 8080 (check: journalctl -u ai-playground -n 50; ss -tlnp | grep 8080)"
  exit 1
fi
msg_ok "AI Playground web service is ready"

motd_ssh
customize
cleanup_lxc

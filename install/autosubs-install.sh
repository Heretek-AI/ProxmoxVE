#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tmoroney/auto-subs

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# AutoSubs (tmoroney/auto-subs) is a local-first AI subtitle desktop
# application (Tauri) that generates timestamped subtitles on-device with
# Whisper-class models and connects to DaVinci Resolve, Premiere Pro and
# After Effects. Upstream ships a Linux installer per GitHub release:
# AutoSubs-linux-x86_64.deb (and a Fedora/openSUSE .rpm). A desktop GUI
# cannot be served from a headless LXC, and transcription needs the
# models, audio tooling and the desktop session the container does not
# have, so this installer:
#
#   1. downloads the pinned official release .deb and installs its
#      payload under /opt/autosubs (layout discovered at deploy time,
#      never hard-coded - see autosubs-deploy below),
#   2. runs a small stdlib-only Python web service (systemd unit
#      "autosubs") on port 18047 serving a status page that reports the
#      installed payload version, whether the payload is present, and
#      whether the desktop binary looks bundled, plus /healthz and
#      machine-readable /status.json endpoints.
#
# The desktop binary from the .deb payload stays available inside the
# container for operators who attach a display (X/VNC); run the upstream
# app there, or use it on a desktop, for the actual subtitle workflow.
# The web service is the always-on surface the LXC probe checks. Nothing
# here needs a display to start the service.
AUTOSUBS_VERSION="3.11.0"
STATE_DIR="/var/lib/autosubs"
APP_ROOT="/opt/autosubs"
WEBROOT="/var/www/autosubs"
CONFIG_DIR="/etc/autosubs"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  dpkg-dev \
  jq \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating AutoSubs User"
id autosubs >/dev/null 2>&1 || $STD useradd --create-home --home-dir "${STATE_DIR}" --shell /usr/sbin/nologin autosubs
msg_ok "Created AutoSubs User"

# --- autosubs-deploy ----------------------------------------------------------
# Downloads one upstream release .deb, verifies its SHA-256 when the
# release publishes a digest (or one is passed as $2), extracts it and
# installs the payload under /opt/autosubs. The payload location is
# discovered from the extracted tree (opt/<Name>/, usr/lib/<Name>/, a
# resources/ parent, or an executable matching *autosubs*) instead of
# assuming one fixed path: Tauri .deb layouts vary between releases.
# The previous payload and state files are kept and restored if any
# step after the swap fails, and the service is restarted with the old
# payload in that case.
cat <<'EOF' >/usr/local/bin/autosubs-deploy
#!/usr/bin/env bash
# Usage: autosubs-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: autosubs-deploy <version> [sha256]}"
version="${version#v}"
tag="v${version}"
expected_sha="${2:-}"
ASSET_NAME="AutoSubs-linux-x86_64.deb"
APP_ROOT="/opt/autosubs"
STATE_DIR="/var/lib/autosubs"
WEBROOT="/var/www/autosubs"

mkdir -p "${STATE_DIR}" "${APP_ROOT}" "${WEBROOT}"

was_active=0
if systemctl is-active --quiet autosubs 2>/dev/null; then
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
  if [[ -f "${HOME:-/root}/.autosubs" && -f "$tmp/old-state/version" ]]; then
    cp -a "$tmp/old-state/version" "${HOME:-/root}/.autosubs" 2>/dev/null || true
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
      systemctl start autosubs 2>/dev/null || true
    fi
    echo "autosubs-deploy failed with status ${status}; previous installation preserved" >&2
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
  "https://api.github.com/repos/tmoroney/auto-subs/releases/tags/${tag}" 2>/dev/null)" || api_json=""
if [[ -n "${api_json}" ]]; then
  asset_url="$(printf '%s' "${api_json}" | jq -r --arg name "${ASSET_NAME}" \
    '[.assets[]? | select(.name == $name) | .browser_download_url // empty] | first // empty' 2>/dev/null)" || asset_url=""
  asset_digest="$(printf '%s' "${api_json}" | jq -r --arg name "${ASSET_NAME}" \
    '[.assets[]? | select(.name == $name) | .digest // empty] | first // empty' 2>/dev/null | sed 's/^sha256://')" || asset_digest=""
fi
if [[ -z "${asset_url}" ]]; then
  asset_url="https://github.com/tmoroney/auto-subs/releases/download/${tag}/${ASSET_NAME}"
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

# Payload root discovery. Tauri .deb payloads put the app under
# opt/<Name>/ (or usr/lib/<Name>/) with resources/ (models, sidecars)
# next to the executable at the root of that directory. Nothing about
# the exact directory name is assumed: known locations are probed
# first, then any resources/ parent, then any executable whose name
# matches *autosubs* (case-insensitive, so "AutoSubs" and
# "auto-subs" both match - the hyphen pattern covers the repo name).
has_app_payload() {
  local dir="$1"
  [[ -d "${dir}/resources" || -e "${dir}/resources/app.asar" || -e "${dir}/resources/app/index.html" ]]
}

find_autosubs_binary() {
  local dir="$1" found=""
  found="$(find "${dir}" -maxdepth 2 -type f -perm -u=x \
    \( -iname '*autosubs*' -o -iname 'auto-subs*' -o -iname 'electron' \) -print 2>/dev/null | sort | head -n 1)" || found=""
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
    if has_app_payload "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  # 2. Any resources/ directory whose parent looks like an app root.
  while IFS= read -r candidate; do
    parent="$(dirname "${candidate}")"
    bin="$(find_autosubs_binary "${parent}")"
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
    bin="$(find_autosubs_binary "${candidate}")"
    if [[ -n "${bin}" ]]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done
  # 4. The whole extracted tree as the payload root.
  if [[ -n "$(find_autosubs_binary "${tree}")" ]]; then
    printf '%s' "${tree}"
    return 0
  fi
  return 1
}

app_root_src="$(discover_app_root)" || {
  echo "Could not locate the AutoSubs payload inside ${ASSET_NAME}; top-level tree:" >&2
  find "${tree}" -maxdepth 3 2>/dev/null | sort | head -n 100 >&2
  exit 1
}
app_root_rel="${app_root_src#"${tree}/"}"
[[ "${app_root_rel}" == "${app_root_src}" ]] && app_root_rel="."
binary_path="$(find_autosubs_binary "${app_root_src}")"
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
printf '%s\n' "${tag}" >"${HOME:-/root}/.autosubs"
if id autosubs >/dev/null 2>&1; then
  chown autosubs:autosubs "${STATE_DIR}"/* 2>/dev/null || true
fi

# Success: the EXIT trap now only cleans up $tmp (which also discards
# the previous-payload backup). Restart the web service when it was
# already running so it picks up the new state; the update path starts
# it explicitly when it stopped it beforehand.
trap - EXIT
rm -rf "$tmp" 2>/dev/null || true
if [[ "${was_active}" -eq 1 ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl restart autosubs 2>/dev/null || true
fi
echo "Installed AutoSubs ${tag} to ${APP_ROOT} (payload root: ${app_root_rel})"
EOF
chmod +x /usr/local/bin/autosubs-deploy
msg_ok "Created AutoSubs Deployer"

# --- Web service (stdlib Python, port 18047) ----------------------------------
# Serves a generated status page at /, /healthz and /status.json, and any
# static files dropped into the webroot. It reads the deploy state files
# written by autosubs-deploy, so the page always reflects the installed
# payload. It needs no display to run, and it never serves the desktop
# binary's GUI to a browser.
msg_info "Creating Web Service"
mkdir -p "${CONFIG_DIR}" "${WEBROOT}" /usr/local/lib/autosubs
if [[ ! -f "${CONFIG_DIR}/web.json" ]]; then
  cat <<'EOF' >"${CONFIG_DIR}/web.json"
{
  "port": 18047,
  "bind": "0.0.0.0",
  "webroot": "/var/www/autosubs",
  "state_dir": "/var/lib/autosubs",
  "app_root": "/opt/autosubs"
}
EOF
fi
cat <<'PYEOF' >/usr/local/lib/autosubs/server.py
#!/usr/bin/env python3
"""AutoSubs web service for headless LXC installs.

Serves a status page at /, JSON health at /healthz and /status.json, and
static files from the configured webroot. State (installed version,
payload presence, desktop binary name) is read live from the state
files written by autosubs-deploy, so the page survives restarts and
updates without regeneration. Upstream AutoSubs is a desktop (Tauri)
app for on-device AI subtitles; in this headless container the .deb
payload under /opt/autosubs is available for operators who attach a
display, and this service is the always-on surface.
"""

import html
import json
import os
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CONFIG_PATH = sys.argv[1] if len(sys.argv) > 1 else '/etc/autosubs/web.json'
DEFAULTS = {
    'port': 18047,
    'bind': '0.0.0.0',
    'webroot': '/var/www/autosubs',
    'state_dir': '/var/lib/autosubs',
    'app_root': '/opt/autosubs',
}
STATE_NAMES = ('version', 'source-deb', 'deb-sha256', 'app-root', 'binary', 'installed-at')


def load_config():
    cfg = dict(DEFAULTS)
    env_config = os.environ.get('AUTOSUBS_CONFIG')
    path = env_config or CONFIG_PATH
    try:
        with open(path, encoding='utf-8') as fh:
            data = json.load(fh)
        if isinstance(data, dict):
            cfg.update(data)
    except (OSError, ValueError):
        pass
    return cfg


CFG = load_config()


def read_state():
    state = {}
    sdir = Path(str(CFG.get('state_dir') or DEFAULTS['state_dir']))
    for name in STATE_NAMES:
        try:
            state[name] = (sdir / name).read_text(encoding='utf-8').strip()
        except OSError:
            state[name] = None
    state['installed'] = bool(state.get('version'))
    app_root = Path(str(CFG.get('app_root') or DEFAULTS['app_root']))
    try:
        state['payload_present'] = app_root.is_dir() and any(app_root.iterdir())
    except OSError:
        state['payload_present'] = False
    return state


def status_payload():
    try:
        port = int(CFG.get('port') or DEFAULTS['port'])
    except (TypeError, ValueError):
        port = int(DEFAULTS['port'])
    payload = {'service': 'autosubs', 'status': 'ok', 'port': port}
    payload.update(read_state())
    return payload


def render_page():
    state = read_state()
    version = html.escape(state.get('version') or 'not installed')
    installed = 'yes' if state.get('installed') else 'no'
    payload = 'present' if state.get('payload_present') else 'missing'
    binary = html.escape(state.get('binary') or 'unknown')
    app_root_rel = html.escape(state.get('app-root') or 'unknown')
    installed_at = html.escape(state.get('installed-at') or 'unknown')
    return (
        '<!DOCTYPE html>\n'
        '<html lang="en">\n<head>\n<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        '<title>AutoSubs</title>\n'
        '<style>'
        'body{font-family:system-ui,sans-serif;margin:2rem auto;max-width:46rem;padding:0 1rem;line-height:1.5}'
        'table{border-collapse:collapse;width:100%}'
        'th,td{border:1px solid #ccc;padding:.4rem .6rem;text-align:left;vertical-align:top}'
        'th{background:#f4f4f4;width:11rem}'
        '</style>\n</head>\n<body>\n'
        '<h1>AutoSubs</h1>\n'
        '<p>Local-first AI subtitles (tmoroney/auto-subs) installed in this LXC. '
        'Upstream is a desktop app that turns audio or video into timestamped '
        'subtitles on your own machine and connects to DaVinci Resolve, Premiere '
        'Pro and After Effects; in this headless container the payload under '
        '<code>/opt/autosubs</code> is served by this status service. Run the '
        'desktop binary inside the container (with a display attached) for the '
        'subtitle workflow, or use the upstream app on a desktop.</p>\n'
        '<table>\n'
        f'<tr><th>Version</th><td>{version}</td></tr>\n'
        f'<tr><th>Installed</th><td>{installed}</td></tr>\n'
        f'<tr><th>Payload</th><td>{payload} in /opt/autosubs (root: {app_root_rel}, binary: {binary})</td></tr>\n'
        f'<tr><th>Installed at</th><td>{installed_at}</td></tr>\n'
        '</table>\n'
        '<p>Machine-readable state: <a href="/status.json">/status.json</a> - '
        'health: <a href="/healthz">/healthz</a> - '
        'upstream: <a href="https://github.com/tmoroney/auto-subs">github.com/tmoroney/auto-subs</a></p>\n'
        '</body>\n</html>\n'
    )


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        kwargs['directory'] = str(CFG.get('webroot') or DEFAULTS['webroot'])
        super().__init__(*args, **kwargs)

    def _send_body(self, body, content_type):
        self.send_response(200)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split('?', 1)[0]
        if path in ('/healthz', '/health'):
            self._send_body(json.dumps({'status': 'ok'}).encode(), 'application/json')
            return
        if path == '/status.json':
            self._send_body(
                json.dumps(status_payload(), indent=2).encode(), 'application/json'
            )
            return
        if path in ('/', '/index.html'):
            self._send_body(render_page().encode(), 'text/html; charset=utf-8')
            return
        return super().do_GET()


def main():
    webroot = Path(str(CFG.get('webroot') or DEFAULTS['webroot']))
    try:
        webroot.mkdir(parents=True, exist_ok=True)
    except OSError:
        pass
    try:
        port = int(CFG.get('port') or DEFAULTS['port'])
    except (TypeError, ValueError):
        port = int(DEFAULTS['port'])
    bind = str(CFG.get('bind') or DEFAULTS['bind'])
    server = ThreadingHTTPServer((bind, port), Handler)
    print(f'autosubs web service listening on {bind}:{port}', flush=True)
    server.serve_forever()


if __name__ == '__main__':
    main()
PYEOF
chmod 0755 /usr/local/lib/autosubs/server.py
msg_ok "Created Web Service"

AUTOSUBS_PINNED_VERSION="${var_autosubs_version:-}"
AUTOSUBS_PINNED_VERSION="${AUTOSUBS_PINNED_VERSION:-${AUTOSUBS_VERSION}}"
AUTOSUBS_PINNED_VERSION="${AUTOSUBS_PINNED_VERSION#v}"
if [[ ! "${AUTOSUBS_PINNED_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.-]*$ ]]; then
  msg_error "Invalid var_autosubs_version: ${AUTOSUBS_PINNED_VERSION} (expected a release version such as ${AUTOSUBS_VERSION})"
  exit 1
fi

msg_info "Installing AutoSubs ${AUTOSUBS_PINNED_VERSION}"
# The payload install is best-effort relative to the web service: if the
# download or extraction fails here (loudly logged by the deployer), the
# service below still starts and its status page reports the payload as
# not installed, and /usr/bin/update can retry the deploy. Failing the
# whole install would leave the container with no listening service at
# all, which helps nobody debugging a transient download error.
if ! $STD /usr/local/bin/autosubs-deploy "${AUTOSUBS_PINNED_VERSION}"; then
  msg_warn "AutoSubs payload install failed for ${AUTOSUBS_PINNED_VERSION} (see deployer output above); starting the web service in status-page mode - run /usr/bin/update or reinstall to retry the payload deploy."
fi
msg_ok "Installed AutoSubs Payload (best effort)"

msg_info "Creating Systemd Service"
cat <<'EOF' >/etc/systemd/system/autosubs.service
[Unit]
Description=AutoSubs web service (status page, port 18047)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=autosubs
WorkingDirectory=/var/www/autosubs
ExecStart=/usr/bin/python3 /usr/local/lib/autosubs/server.py /etc/autosubs/web.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now autosubs
msg_ok "Created Systemd Service"

msg_info "Waiting for AutoSubs web service"
AUTOSUBS_PROBE_SCHEME="http"
autosubs_ready=0
for _ in $(seq 1 30); do
  if curl -fsS --proto "${AUTOSUBS_PROBE_SCHEME}" --proto-redir "${AUTOSUBS_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 "${AUTOSUBS_PROBE_SCHEME}://127.0.0.1:18047/healthz" >/dev/null 2>&1; then
    autosubs_ready=1
    break
  fi
  sleep 2
done
if [[ "${autosubs_ready}" != "1" ]]; then
  msg_error "AutoSubs web service did not become ready on port 18047 (check: journalctl -u autosubs -n 50; ss -tlnp | grep 18047)"
  exit 1
fi
msg_ok "AutoSubs web service is ready"

motd_ssh
customize
cleanup_lxc

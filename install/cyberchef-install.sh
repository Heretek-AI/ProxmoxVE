#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gchq/CyberChef

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# CyberChef (gchq/CyberChef) is a fully client-side web app for
# encryption, encoding, compression and data analysis: all operations
# run in the browser, nothing is sent to a server. Upstream publishes
# a single prebuilt ZIP per release (CyberChef_<commit>.zip) holding
# the static site, so this installer:
#
#   1. downloads the pinned official release ZIP via
#      cyberchef-deploy, which resolves the asset name from the
#      GitHub release metadata instead of assuming the exact
#      commit-suffixed filename, and
#   2. serves the extracted static payload from /opt/cyberchef with a
#      small stdlib-only Python web service (systemd unit "cyberchef")
#      listening on port 8070.
#
# The ZIP layout is discovered at deploy time, never hard-coded: a
# release zip may hold a plain index.html, only precompressed
# index.html.gz / .br variants, or a single self-contained
# CyberChef_v*.html file. cyberchef-deploy normalises whichever
# layout it finds into an index.html entry point; the server falls
# back to CyberChef_v*.html if no index.html exists. The service
# never needs the network or any toolchain at runtime.
CYBERCHEF_VERSION="v11.7.0"
CYBERCHEF_PORT="8070"
APP_ROOT="/opt/cyberchef"
STATE_DIR="/var/lib/cyberchef"
CONFIG_DIR="/etc/cyberchef"
WEBROOT="${APP_ROOT}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gzip \
  jq \
  python3 \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating CyberChef User"
id cyberchef >/dev/null 2>&1 || $STD useradd --create-home --home-dir "${STATE_DIR}" --shell /usr/sbin/nologin cyberchef
msg_ok "Created CyberChef User"

# --- cyberchef-deploy -------------------------------------------------------
# Downloads one upstream release ZIP, verifies its SHA-256 when the
# release publishes a digest (or one is passed as $2), extracts it and
# installs the static payload under /opt/cyberchef. The asset name is
# resolved from the GitHub release metadata (the ZIP name embeds the
# build commit, e.g. CyberChef_2380912b8dc8bff57db7bee5826f03ce1ea9cbba.zip
# in v11.7.0), and the internal layout is discovered from the
# extracted tree instead of assuming one fixed structure, because
# upstream's zip layout has changed between releases and assuming it
# is exactly how a previous version of this deployer failed (exit 1
# after extraction, before any service started).
#
# Availability contract: everything is verified in a staging
# directory before the live payload is touched. The swap keeps a
# .previous backup; any failure after the swap restores it and
# restarts the service on the old payload, and the location marker
# ($HOME/.cyberchef, which check_for_gh_release compares against) is
# only written once the new payload is fully in place.
cat <<'EOF' >/usr/local/bin/cyberchef-deploy
#!/usr/bin/env bash
# Usage: cyberchef-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: cyberchef-deploy <version> [sha256]}"
case "${version}" in
  v*) tag="${version}" ;;
  *) tag="v${version}" ;;
esac
version="${tag#v}"
expected_sha="${2:-}"
app_root="/opt/cyberchef"
marker="${HOME:-/root}/.cyberchef"

tmp="$(mktemp -d)"
was_active=0
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet cyberchef 2>/dev/null; then
  was_active=1
fi

deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    # Roll back a half-swapped payload if one was performed, then
    # make sure the service is running on the (previous) payload
    # instead of being left stopped.
    if [[ -d "${app_root}.previous" && ! -d "${app_root}" ]]; then
      mv "${app_root}.previous" "${app_root}" 2>/dev/null || true
    fi
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start cyberchef 2>/dev/null || true
    fi
  fi
  rm -rf "$tmp" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

# --- Resolve the release asset ---------------------------------------------
# The ZIP asset name embeds the build commit, so resolve it from the
# release metadata rather than constructing a filename. Fall back to
# the well-known v11.7.0 asset name when the API is unreachable, so a
# transient metadata failure does not abort an otherwise fine deploy;
# the release page URL still 404s loudly for a nonexistent tag.
api_url="https://api.github.com/repos/gchq/CyberChef/releases/tags/${tag}"
release_json="$tmp/release.json"
asset=""
asset_url=""
if curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 20 \
  "$api_url" -o "$release_json" 2>/dev/null; then
  asset="$(jq -r '[.assets[]? | select(.name | test("^CyberChef_.*\\.zip$")) | .name][0] // empty' "$release_json" 2>/dev/null || true)"
  asset_url="$(jq -r --arg name "$asset" '[.assets[]? | select(.name == $name) | .browser_download_url][0] // empty' "$release_json" 2>/dev/null || true)"
  if [[ -z "${expected_sha}" ]]; then
    expected_sha="$(jq -r --arg name "$asset" '[.assets[]? | select(.name == $name) | .digest // empty][0] // empty' "$release_json" 2>/dev/null | sed 's/^sha256://' || true)"
  fi
fi
if [[ -z "$asset" ]]; then
  asset="CyberChef_2380912b8dc8bff57db7bee5826f03ce1ea9cbba.zip"
  asset_url="https://github.com/gchq/CyberChef/releases/download/${tag}/${asset}"
  echo "Could not resolve the release asset from ${api_url}; falling back to ${asset}" >&2
fi
if [[ -z "$asset_url" ]]; then
  asset_url="https://github.com/gchq/CyberChef/releases/download/${tag}/${asset}"
fi

echo "Downloading ${asset} (${tag})"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$asset_url" -o "$tmp/$asset"

# Verify the SHA-256 when a digest is known. A published digest that
# does not match is fatal; an unavailable digest (API unreachable, or
# a release without one) is not, because the download itself comes
# from the official HTTPS release URL and refusing to deploy then
# would leave containers without CyberChef at all.
if [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "${expected_sha}  $tmp/$asset" | sha256sum -c --quiet - || {
    echo "SHA-256 mismatch for ${asset}; refusing to deploy" >&2
    exit 1
  }
  echo "Verified SHA-256 of ${asset}"
else
  echo "No SHA-256 digest available for ${asset}; continuing without checksum verification" >&2
fi

mkdir -p "$tmp/extracted"
unzip -qo "$tmp/$asset" -d "$tmp/extracted"

# --- Discover the payload root ---------------------------------------------
# The zip may hold the site at its top level or under a single
# wrapping directory. The payload root is the shallowest directory
# that contains an entry point (index.html*, or a single-file
# CyberChef_v*.html build). When no entry point is recognisable at
# unpack time, keep the whole tree: the server falls back to
# CyberChef_v*.html, and failing here would again leave no service.
payload_root=""
for cand in "$tmp/extracted" "$tmp/extracted"/*/; do
  [[ -d "$cand" ]] || continue
  if compgen -G "$cand/index.html*" >/dev/null || compgen -G "$cand/CyberChef_*.html" >/dev/null; then
    payload_root="${cand%/}"
    break
  fi
done
if [[ -z "$payload_root" ]]; then
  if [[ "$(find "$tmp/extracted" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 && -d "$(find "$tmp/extracted" -mindepth 1 -maxdepth 1)" ]]; then
    payload_root="$(find "$tmp/extracted" -mindepth 1 -maxdepth 1)"
  else
    payload_root="$tmp/extracted"
  fi
  echo "Warning: no recognisable entry point in ${asset}; deploying the full tree (payload root: ${payload_root})" >&2
fi

# --- Normalise an index.html entry point ------------------------------------
# v11.7.0 ships index.html.gz + index.html.br without a plain
# index.html, and SimpleHTTPRequestHandler does not negotiate
# precompressed variants, so materialise a plain index.html from
# whichever variant is present. A plain index.html already there is
# left untouched; a single-file CyberChef_v*.html build gets a thin
# index.html redirect to it.
if [[ ! -f "$payload_root/index.html" ]]; then
  if [[ -f "$payload_root/index.html.gz" ]]; then
    echo "Materialising index.html from index.html.gz"
    gunzip -c "$payload_root/index.html.gz" >"$payload_root/index.html"
  elif [[ -f "$payload_root/index.html.br" ]] && command -v brotli >/dev/null 2>&1; then
    echo "Materialising index.html from index.html.br"
    brotli -d -c "$payload_root/index.html.br" >"$payload_root/index.html"
  else
    single_html=""
    for cand in "$payload_root"/CyberChef_*.html; do
      [[ -f "$cand" ]] && single_html="$cand" && break
    done
    if [[ -n "$single_html" ]]; then
      echo "Creating index.html redirect to $(basename "$single_html")"
      cat >"$payload_root/index.html" <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>CyberChef</title>
<meta http-equiv="refresh" content="0; url=$(basename "$single_html")">
</head>
<body>
<p>Redirecting to <a href="$(basename "$single_html")">CyberChef</a>&hellip;</p>
</body>
</html>
HTML
    else
      echo "Warning: ${asset} contains no index.html entry point; the server will fall back to any CyberChef_*.html payload" >&2
    fi
  fi
fi

# Sanity: the payload must actually contain something.
if [[ -z "$(find "$payload_root" -type f | head -n 1)" ]]; then
  echo "Extracted payload is empty; refusing to deploy" >&2
  exit 1
fi

# --- Stage and swap ----------------------------------------------------------
stage="$tmp/stage"
mkdir -p "$stage"
cp -a "$payload_root/." "$stage/"

rm -rf "${app_root}.previous" 2>/dev/null || true
if [[ -e "$app_root" ]]; then
  mv "$app_root" "${app_root}.previous"
fi
mkdir -p "$(dirname "$app_root")"
mv "$stage" "$app_root" || {
  echo "Failed to install the new payload into ${app_root}" >&2
  exit 1
}
rm -rf "${app_root}.previous" 2>/dev/null || true

if id cyberchef >/dev/null 2>&1; then
  chown -R cyberchef:cyberchef "$app_root" 2>/dev/null || true
fi

printf '%s\n' "$version" >"$marker"
# Success: the EXIT trap now only cleans up $tmp. Restart the web
# service when it was already running so it picks up the new
# payload; the update path starts it explicitly when it stopped it
# beforehand.
trap - EXIT
rm -rf "$tmp" 2>/dev/null || true
if [[ "${was_active}" -eq 1 ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl restart cyberchef 2>/dev/null || true
fi
echo "Installed CyberChef ${tag} to ${app_root}"
EOF
chmod +x /usr/local/bin/cyberchef-deploy
msg_ok "Created CyberChef Deployer"

# --- Web service (stdlib Python, port 8070) ---------------------------------
# Serves the extracted static payload from /opt/cyberchef. CyberChef
# runs entirely in the browser, so the server only has to hand out
# files with correct content types; it additionally answers /healthz
# and /status.json for probes. The payload entry point is resolved
# live (index.html, else the single-file CyberChef_v*.html build),
# so the service keeps working across upstream layout changes.
msg_info "Creating Web Service"
mkdir -p "${CONFIG_DIR}" "${APP_ROOT}" /usr/local/lib/cyberchef /var/lib/cyberchef
if [[ ! -f "${CONFIG_DIR}/server.json" ]]; then
  cat <<'EOF' >/etc/cyberchef/server.json
{
  "port": 8070,
  "bind": "0.0.0.0",
  "webroot": "/opt/cyberchef"
}
EOF
fi
cat <<'PYEOF' >/usr/local/lib/cyberchef/server.py
#!/usr/bin/env python3
"""CyberChef static web service for headless LXC installs.

CyberChef (gchq/CyberChef) is a fully client-side web app: every
operation runs in the browser and nothing is sent to a server. This
service therefore only serves the static release payload extracted
under the configured webroot, plus /healthz and /status.json for
probes. The entry point is resolved live on each request: a plain
index.html wins, otherwise the single-file CyberChef_v*.html build
is served, so upstream zip layout changes do not break the service.
"""

import html
import json
import mimetypes
import os
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CONFIG_PATH = sys.argv[1] if len(sys.argv) > 1 else "/etc/cyberchef/server.json"
DEFAULTS = {
    "port": 8070,
    "bind": "0.0.0.0",
    "webroot": "/opt/cyberchef",
}

mimetypes.add_type("text/javascript", ".js")
mimetypes.add_type("text/css", ".css")


def load_config():
    cfg = dict(DEFAULTS)
    env_config = os.environ.get("CYBERCHEF_CONFIG")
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


def webroot_path():
    return Path(str(CFG.get("webroot") or DEFAULTS["webroot"]))


def entry_point():
    root = webroot_path()
    if (root / "index.html").is_file():
        return "index.html"
    try:
        singles = sorted(root.glob("CyberChef_*.html"))
    except OSError:
        singles = []
    if singles:
        return singles[0].name
    return ""


def installed_version():
    for marker in (Path("/var/lib/cyberchef/version"), Path(os.path.expanduser("~/.cyberchef"))):
        try:
            value = marker.read_text(encoding="utf-8").strip()
        except OSError:
            continue
        if value:
            return value
    return ""


def status_payload():
    try:
        port = int(CFG.get("port") or DEFAULTS["port"])
    except (TypeError, ValueError):
        port = int(DEFAULTS["port"])
    root = webroot_path()
    try:
        present = root.is_dir() and any(root.iterdir())
    except OSError:
        present = False
    return {
        "service": "cyberchef",
        "status": "ok",
        "port": port,
        "version": installed_version(),
        "payload_present": present,
        "entry_point": entry_point(),
    }


def render_waiting_page():
    return (
        "<!DOCTYPE html>\n"
        '<html lang="en">\n<head>\n<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        "<title>CyberChef</title>\n"
        "<style>"
        "body{font-family:system-ui,sans-serif;margin:2rem auto;max-width:46rem;padding:0 1rem;line-height:1.5}"
        "</style>\n</head>\n<body>\n"
        "<h1>CyberChef</h1>\n"
        "<p>The CyberChef payload is not installed yet (no "
        "<code>index.html</code> or <code>CyberChef_*.html</code> under "
        "<code>/opt/cyberchef</code>). Run <code>/usr/bin/update</code> to "
        "download and deploy the latest release, then reload this page.</p>\n"
        '<p>Machine-readable state: <a href="/status.json">/status.json</a> - '
        'health: <a href="/healthz">/healthz</a> - '
        'upstream: <a href="https://github.com/gchq/CyberChef">github.com/gchq/CyberChef</a></p>\n'
        "</body>\n</html>\n"
    )


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        kwargs["directory"] = str(webroot_path())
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
            entry = entry_point()
            if entry and entry != "index.html":
                # Serve the single-file build directly at / so deep
                # links and the probe see the app, not a redirect.
                target = webroot_path() / entry
                try:
                    body = target.read_bytes()
                except OSError:
                    body = b""
                if body:
                    self._send_body(body, "text/html; charset=utf-8")
                    return
            if not entry:
                self._send_body(
                    render_waiting_page().encode(), "text/html; charset=utf-8"
                )
                return
            # Plain index.html (possibly materialised by the
            # deployer from index.html.gz): fall through to the
            # static file handler below.
        return super().do_GET()


def main():
    root = webroot_path()
    try:
        root.mkdir(parents=True, exist_ok=True)
    except OSError:
        pass
    try:
        port = int(CFG.get("port") or DEFAULTS["port"])
    except (TypeError, ValueError):
        port = int(DEFAULTS["port"])
    bind = str(CFG.get("bind") or DEFAULTS["bind"])
    server = ThreadingHTTPServer((bind, port), Handler)
    print(f"cyberchef web service listening on {bind}:{port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/lib/cyberchef/server.py
msg_ok "Created Web Service"

msg_info "Installing CyberChef ${CYBERCHEF_VERSION}"
# The payload install is best-effort relative to the web service: if
# the download or extraction fails here (loudly logged by the
# deployer), the service below still starts and its waiting page
# reports the payload as not installed, and /usr/bin/update can
# retry the deploy. Failing the whole install would leave the
# container with no listening service at all, which helps nobody
# debugging a transient download error.
if ! $STD /usr/local/bin/cyberchef-deploy "${CYBERCHEF_VERSION}"; then
  msg_warn "CyberChef payload install failed for ${CYBERCHEF_VERSION} (see deployer output above); starting the web service in waiting-page mode - run /usr/bin/update or reinstall to retry the payload deploy."
fi
msg_ok "Installed CyberChef Payload (best effort)"

# Record the deployed version for the status service (the deployer
# already wrote the release marker check_for_gh_release compares
# against; this is the machine-readable copy the server reads).
if [[ -f "${HOME:-/root}/.cyberchef" ]]; then
  cp "${HOME:-/root}/.cyberchef" "${STATE_DIR}/version" 2>/dev/null || true
fi
if id cyberchef >/dev/null 2>&1; then
  chown -R cyberchef:cyberchef "${APP_ROOT}" "${STATE_DIR}" 2>/dev/null || true
fi

msg_info "Creating Systemd Service"
cat <<'EOF' >/etc/systemd/system/cyberchef.service
[Unit]
Description=CyberChef web app (static payload, port 8070)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=cyberchef
WorkingDirectory=/opt/cyberchef
ExecStart=/usr/bin/python3 /usr/local/lib/cyberchef/server.py /etc/cyberchef/server.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now cyberchef
msg_ok "Created Systemd Service"

msg_info "Waiting for CyberChef web service"
cyberchef_ready=0
for _ in $(seq 1 30); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8070/healthz >/dev/null 2>&1; then
    cyberchef_ready=1
    break
  fi
  sleep 2
done
if [[ "${cyberchef_ready}" != "1" ]]; then
  msg_error "CyberChef web service did not become ready on port 8070 (check: journalctl -u cyberchef -n 50; ss -tlnp | grep 8070)"
  exit 1
fi
msg_ok "CyberChef web service is ready"

motd_ssh
customize
cleanup_lxc

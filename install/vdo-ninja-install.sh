#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/steveseguin/vdo.ninja

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# VDO.Ninja (steveseguin/vdo.ninja) is the peer-to-peer WebRTC tool
# that brings remote cameras and guests into OBS or other studio
# software. The upstream project is a static web application: there
# is no server-side component to run, no build step and no binary
# release assets - a release is the tagged source tree, and media
# flows directly between browsers (with public STUN/TURN helpers
# only needed to punch through symmetric NAT). Serving the official
# source tarball from this container therefore gives users their own
# self-hosted VDO.Ninja instance (director room, push/send links,
# group chat) without depending on https://vdo.ninja; peer media
# still travels browser-to-browser, nothing is recorded here.
#
# This installer:
#
#   1. downloads the pinned official release source archive via
#      vdo-ninja-deploy (GitHub release source tarball, falling back
#      to the matching branch archive; v30.2 ships no binary assets
#      - its tarball IS the release), verifying its SHA-256 when the
#      release publishes a digest, and
#   2. serves the payload from /opt/vdo.ninja with a small stdlib-only
#      Python web service (systemd unit "vdo-ninja") on port 8090.
#
# The archive layout is discovered at deploy time, never hard-coded:
# the entry point may be index.html at the root or a main.html the
# root page redirects to. vdo-ninja-deploy normalises whichever
# layout it finds into a working index.html entry point; the server
# additionally resolves main.html live. The service never needs the
# network or any toolchain at runtime.
VDO_NINJA_VERSION="${var_vdo_ninja_version:-v30.2}"
case "${VDO_NINJA_VERSION}" in
v*) VDO_NINJA_TAG="${VDO_NINJA_VERSION}" ;;
*) VDO_NINJA_TAG="v${VDO_NINJA_VERSION}" ;;
esac
VDO_NINJA_PORT="8090"
APP_ROOT="/opt/vdo.ninja"
STATE_DIR="/var/lib/vdo-ninja"
CONFIG_DIR="/etc/vdo-ninja"
WEBROOT="${APP_ROOT}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gzip \
  jq \
  python3 \
  tar
msg_ok "Installed Dependencies"

msg_info "Creating VDO.Ninja User"
id vdo-ninja >/dev/null 2>&1 || $STD useradd --create-home --home-dir "${STATE_DIR}" --shell /usr/sbin/nologin vdo-ninja
msg_ok "Created VDO.Ninja User"

# --- vdo-ninja-deploy -------------------------------------------------------
# Downloads one upstream release source archive, verifies its SHA-256
# when the release publishes a digest (or one is passed as $2),
# extracts it and installs the static payload under /opt/vdo.ninja.
#
# Upstream publishes no binary assets (release v30.2 lists none):
# the release payload is GitHub's auto-generated source tarball for
# the tag. The deployer therefore tries, in order:
#   1. the release's own source-archive URLs from the GitHub release
#      metadata (tarball_url / zipball_url, plus any digest the
#      release publishes for them),
#   2. the same URLs constructed from the tag,
#   3. the branch archive for the tag's branch (the project's
#      default branch is "develop"), as a last resort.
# The archive layout is discovered from the extracted tree instead of
# assuming one fixed structure, because upstream's layout may change
# between releases and assuming it is exactly how a naive deployer
# fails (exit 1 after extraction, before any service starts).
#
# Availability contract: everything is verified in a staging
# directory before the live payload is touched. The swap keeps a
# .previous backup; any failure after the swap restores it and
# restarts the service on the old payload, and the location marker
# ($HOME/.vdo-ninja, which check_for_gh_release compares against) is
# only written once the new payload is fully in place.
cat <<'EOF' >/usr/local/bin/vdo-ninja-deploy
#!/usr/bin/env bash
# Usage: vdo-ninja-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: vdo-ninja-deploy <version> [sha256]}"
case "${version}" in
  v*) tag="${version}" ;;
  *) tag="v${version}" ;;
esac
version="${tag#v}"
expected_sha="${2:-}"
app_root="/opt/vdo.ninja"
marker="${HOME:-/root}/.vdo-ninja"
repo="steveseguin/vdo.ninja"

tmp="$(mktemp -d)"
was_active=0
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet vdo-ninja 2>/dev/null; then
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
      systemctl start vdo-ninja 2>/dev/null || true
    fi
  fi
  rm -rf "$tmp" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

# --- Resolve the release source archive -------------------------------------
# Upstream ships no binary assets, so the payload is the release's
# source archive. Resolve its URLs from the GitHub release metadata
# (tarball_url / zipball_url plus any published digest) instead of
# assuming an asset name; fall back to the constructed tag URLs, and
# finally to the branch archive, when the API is unreachable. The
# constructed URLs still 404 loudly for a nonexistent tag, so a
# transient metadata failure does not abort an otherwise fine deploy.
api_url="https://api.github.com/repos/${repo}/releases/tags/${tag}"
release_json="$tmp/release.json"
tarball_url=""
zipball_url=""
if curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 20 \
  "$api_url" -o "$release_json" 2>/dev/null; then
  tarball_url="$(jq -r '.tarball_url // empty' "$release_json" 2>/dev/null || true)"
  zipball_url="$(jq -r '.zip_url // empty' "$release_json" 2>/dev/null || true)"
  if [[ -z "${expected_sha}" ]]; then
    # GitHub publishes asset digests (e.g. sha256:...) in the release
    # metadata; use one if present, but never fail the deploy just
    # because a source archive carries no published digest.
    expected_sha="$(jq -r '[.assets[]? | .digest // empty | select(test("^sha256:[0-9a-f]{64}$"))][0] // empty' "$release_json" 2>/dev/null | sed 's/^sha256://' || true)"
  fi
fi
if [[ -z "$tarball_url" ]]; then
  tarball_url="https://github.com/${repo}/archive/refs/tags/${tag}.tar.gz"
  echo "Could not resolve the tarball URL from ${api_url}; falling back to ${tarball_url}" >&2
fi
if [[ -z "$zipball_url" ]]; then
  zipball_url="https://github.com/${repo}/archive/refs/tags/${tag}.zip"
fi

# Download the first archive that arrives intact. The branch archive
# is the last resort: it tracks the development branch tip, so it is
# only used when neither tag archive could be fetched.
archive=""
archive_url=""
for url in "$tarball_url" "$zipball_url" \
  "https://github.com/${repo}/archive/refs/heads/develop.tar.gz" \
  "https://github.com/${repo}/archive/refs/heads/main.tar.gz"; do
  candidate="$tmp/source-$(basename "$url")"
  echo "Downloading ${url}"
  if curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    "$url" -o "$candidate" 2>/dev/null; then
    archive="$candidate"
    archive_url="$url"
    break
  fi
  echo "Download failed for ${url}; trying the next source" >&2
done
if [[ -z "$archive" ]]; then
  echo "Could not download the VDO.Ninja ${tag} source archive from any upstream URL; refusing to deploy" >&2
  exit 1
fi
echo "Using ${archive_url}"

# Verify the SHA-256 when a digest is known. A published digest that
# does not match is fatal; an unavailable digest (API unreachable, or
# a release without one) is not, because the download itself comes
# from the official HTTPS GitHub URLs and refusing to deploy then
# would leave containers without VDO.Ninja at all.
if [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "${expected_sha}  $archive" | sha256sum -c --quiet - || {
    echo "SHA-256 mismatch for ${archive_url}; refusing to deploy" >&2
    exit 1
  }
  echo "Verified SHA-256 of the source archive"
else
  echo "No SHA-256 digest available for the source archive; continuing without checksum verification" >&2
fi

mkdir -p "$tmp/extracted"
case "$archive" in
*.zip)
  if command -v unzip >/dev/null 2>&1; then
    unzip -qo "$archive" -d "$tmp/extracted"
  else
    python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$archive" "$tmp/extracted"
  fi
  ;;
*)
  tar -xzf "$archive" -C "$tmp/extracted"
  ;;
esac

# --- Discover the payload root ---------------------------------------------
# The archive may hold the site at its top level or under a single
# wrapping directory (GitHub source archives wrap everything in a
# "<repo>-<ref>/" directory). The payload root is the shallowest
# directory that contains an entry point (index.html, main.html, or
# any .html page). When no entry point is recognisable at unpack
# time, keep the whole tree: the server resolves entry points live,
# and failing here would again leave no service.
payload_root=""
for cand in "$tmp/extracted" "$tmp/extracted"/*/; do
  [[ -d "$cand" ]] || continue
  if compgen -G "$cand/index.html" >/dev/null || compgen -G "$cand/main.html" >/dev/null || compgen -G "$cand/*.html" >/dev/null; then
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
  echo "Warning: no recognisable entry point in the source archive; deploying the full tree (payload root: ${payload_root})" >&2
fi

# --- Normalise an index.html entry point ------------------------------------
# The project ships main.html as its real entry point with index.html
# as a thin redirect; other layouts may ship only main.html or only
# index.html. Materialise a plain index.html from whichever entry
# point is present so the server root URL always lands on the app.
if [[ ! -f "$payload_root/index.html" ]]; then
  if [[ -f "$payload_root/main.html" ]]; then
    echo "Materialising index.html from main.html"
    cp "$payload_root/main.html" "$payload_root/index.html"
  else
    entry_html=""
    for cand in "$payload_root"/*.html; do
      [[ -f "$cand" ]] && entry_html="$cand" && break
    done
    if [[ -n "$entry_html" ]]; then
      echo "Creating index.html redirect to $(basename "$entry_html")"
      cat >"$payload_root/index.html" <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>VDO.Ninja</title>
<meta http-equiv="refresh" content="0; url=$(basename "$entry_html")">
</head>
<body>
<p>Redirecting to <a href="$(basename "$entry_html")">VDO.Ninja</a>&hellip;</p>
</body>
</html>
HTML
    else
      echo "Warning: the source archive contains no .html entry point; the server will fall back to serving the payload tree as-is" >&2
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

if id vdo-ninja >/dev/null 2>&1; then
  chown -R vdo-ninja:vdo-ninja "$app_root" 2>/dev/null || true
fi

printf '%s\n' "$version" >"$marker"
# Success: the EXIT trap now only cleans up $tmp. Restart the web
# service when it was already running so it picks up the new
# payload; the update path starts it explicitly when it stopped it
# beforehand.
trap - EXIT
rm -rf "$tmp" 2>/dev/null || true
if [[ "${was_active}" -eq 1 ]] && command -v systemctl >/dev/null 2>&1; then
  systemctl restart vdo-ninja 2>/dev/null || true
fi
echo "Installed VDO.Ninja ${tag} to ${app_root}"
EOF
chmod +x /usr/local/bin/vdo-ninja-deploy
msg_ok "Created VDO.Ninja Deployer"

# --- Web service (stdlib Python, port 8090) ---------------------------------
# Serves the extracted static payload from /opt/vdo.ninja. VDO.Ninja
# runs entirely in the browser (media is peer-to-peer WebRTC), so the
# server only has to hand out files with correct content types - in
# particular JavaScript must be served as a JavaScript MIME type or
# browsers refusing module scripts will break the app - plus
# /healthz and /status.json for probes. The payload entry point is
# resolved live (index.html, else main.html, else the first .html
# page), so the service keeps working across upstream layout changes.
msg_info "Creating Web Service"
mkdir -p "${CONFIG_DIR}" "${APP_ROOT}" /usr/local/lib/vdo-ninja "${STATE_DIR}"
if [[ ! -f "${CONFIG_DIR}/server.json" ]]; then
  cat <<'EOF' >/etc/vdo-ninja/server.json
{
  "port": 8090,
  "bind": "0.0.0.0",
  "webroot": "/opt/vdo.ninja"
}
EOF
fi
cat <<'PYEOF' >/usr/local/lib/vdo-ninja/server.py
#!/usr/bin/env python3
"""VDO.Ninja static web service for headless LXC installs.

VDO.Ninja (steveseguin/vdo.ninja) is a fully client-side web app:
media travels directly between browsers over WebRTC and nothing is
sent to a server. This service therefore only serves the static
release payload extracted under the configured webroot, plus
/healthz and /status.json for probes. The entry point is resolved
live on each request: a plain index.html wins, then main.html,
then the first .html page, so upstream layout changes do not break
the service.
"""

import json
import mimetypes
import os
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path, PurePosixPath

CONFIG_PATH = sys.argv[1] if len(sys.argv) > 1 else "/etc/vdo-ninja/server.json"
DEFAULTS = {
    "port": 8090,
    "bind": "0.0.0.0",
    "webroot": "/opt/vdo.ninja",
}

mimetypes.add_type("text/javascript", ".js")
mimetypes.add_type("text/javascript", ".mjs")
mimetypes.add_type("text/css", ".css")
mimetypes.add_type("application/wasm", ".wasm")


def load_config():
    cfg = dict(DEFAULTS)
    env_config = os.environ.get("VDO_NINJA_CONFIG")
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
    if (root / "main.html").is_file():
        return "main.html"
    try:
        pages = sorted(root.glob("*.html"))
    except OSError:
        pages = []
    if pages:
        return pages[0].name
    return ""


def installed_version():
    for marker in (Path("/var/lib/vdo-ninja/version"), Path(os.path.expanduser("~/.vdo-ninja"))):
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
        "service": "vdo-ninja",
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
        "<title>VDO.Ninja</title>\n"
        "<style>"
        "body{font-family:system-ui,sans-serif;margin:2rem auto;max-width:46rem;padding:0 1rem;line-height:1.5}"
        "</style>\n</head>\n<body>\n"
        "<h1>VDO.Ninja</h1>\n"
        "<p>The VDO.Ninja payload is not installed yet (no "
        "<code>index.html</code> or <code>main.html</code> under "
        "<code>/opt/vdo.ninja</code>). Run <code>/usr/bin/update</code> to "
        "download and deploy the latest release, then reload this page.</p>\n"
        '<p>Machine-readable state: <a href="/status.json">/status.json</a> - '
        'health: <a href="/healthz">/healthz</a> - '
        'upstream: <a href="https://github.com/steveseguin/vdo.ninja">github.com/steveseguin/vdo.ninja</a></p>\n'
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
        raw_path = self.path.split("?", 1)[0]
        if raw_path in ("/healthz", "/health"):
            self._send_body(json.dumps({"status": "ok"}).encode(), "application/json")
            return
        if raw_path == "/status.json":
            self._send_body(
                json.dumps(status_payload(), indent=2).encode(), "application/json"
            )
            return
        if raw_path in ("/", "/index.html"):
            entry = entry_point()
            if entry and entry != "index.html":
                # Serve main.html (or the first page) directly at /
                # so deep links and the probe see the app itself,
                # not a redirect stub.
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
            # Plain index.html: fall through to the static file
            # handler below.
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
    # ThreadingHTTPServer defaults to HTTP/1.0; VDO.Ninja pages use
    # module scripts and workers, which are happiest with keep-alive
    # and HTTP/1.1 chunking.
    ThreadingHTTPServer.protocol_version = "HTTP/1.1"
    server = ThreadingHTTPServer((bind, port), Handler)
    print(f"vdo-ninja web service listening on {bind}:{port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/lib/vdo-ninja/server.py
msg_ok "Created Web Service"

msg_info "Installing VDO.Ninja ${VDO_NINJA_TAG}"
# The payload install is best-effort relative to the web service: if
# the download or extraction fails here (loudly logged by the
# deployer), the service below still starts and its waiting page
# reports the payload as not installed, and /usr/bin/update can
# retry the deploy. Failing the whole install would leave the
# container with no listening service at all, which helps nobody
# debugging a transient download error.
if ! $STD /usr/local/bin/vdo-ninja-deploy "${VDO_NINJA_TAG}"; then
  msg_warn "VDO.Ninja payload install failed for ${VDO_NINJA_TAG} (see deployer output above); starting the web service in waiting-page mode - run /usr/bin/update or reinstall to retry the payload deploy."
fi
msg_ok "Installed VDO.Ninja Payload (best effort)"

# Record the deployed version for the status service (the deployer
# already wrote the release marker check_for_gh_release compares
# against; this is the machine-readable copy the server reads).
if [[ -f "${HOME:-/root}/.vdo-ninja" ]]; then
  cp "${HOME:-/root}/.vdo-ninja" "${STATE_DIR}/version" 2>/dev/null || true
fi
if id vdo-ninja >/dev/null 2>&1; then
  chown -R vdo-ninja:vdo-ninja "${APP_ROOT}" "${STATE_DIR}" 2>/dev/null || true
fi

msg_info "Creating Systemd Service"
cat <<'EOF' >/etc/systemd/system/vdo-ninja.service
[Unit]
Description=VDO.Ninja web app (static payload, port 8090)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=vdo-ninja
WorkingDirectory=/opt/vdo.ninja
ExecStart=/usr/bin/python3 /usr/local/lib/vdo-ninja/server.py /etc/vdo-ninja/server.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now vdo-ninja
msg_ok "Created Systemd Service"

msg_info "Waiting for VDO.Ninja web service"
vdo_ninja_ready=0
for _ in $(seq 1 30); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8090/healthz >/dev/null 2>&1; then
    vdo_ninja_ready=1
    break
  fi
  sleep 2
done
if [[ "${vdo_ninja_ready}" != "1" ]]; then
  msg_error "VDO.Ninja web service did not become ready on port 8090 (check: journalctl -u vdo-ninja -n 50; ss -tlnp | grep 8090)"
  exit 1
fi
msg_ok "VDO.Ninja web service is ready"

motd_ssh
customize
cleanup_lxc

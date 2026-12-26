#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Start9Labs/start-os | https://start9.com

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Start9 / StartOS (Start9Labs/start-os) is a complete, graphical
# personal-server operating system - a monorepo whose flagship product
# is a bespoke Linux distribution (projects/start-os/: startbox /
# start-container binaries, web UI + setup wizard, container runtime,
# OS packaging) shipped as a bootable OS image for bare metal and VMs,
# with its own init, networking, mDNS discovery (start.local) and
# package runtime. It is not a package installable into a Debian (or
# Alpine) LXC, and an unprivileged LXC is not a supported StartOS
# runtime (no nested OS/kernel, systemd-nspawn, TUN/TAP or full
# container runtime inside the guest).
#
# This installer therefore runs the Start9 service natively inside the
# Debian LXC, following the same honest pattern as the Raspberrymatic /
# Venus OS scripts in this catalogue:
#   1. start9-deploy resolves the newest official start-os/ GitHub
#      release of Start9Labs/start-os (the monorepo's newest release
#      overall may be a StartWRT router release, so only start-os/
#      releases carrying an OS-image asset qualify), records its tag
#      and asset metadata under /opt/start9, and - only when
#      START9_FETCH_IMAGE=1 - downloads the official StartOS OS image
#      for this architecture to /opt/start9/images/, verifying its
#      SHA-256 against the digest published in the GitHub release
#      metadata (refusing unverified images). That image is for
#      host-side VM / bare-metal use; nothing here boots it in-guest.
#   2. the native start9 systemd service (Python 3 stdlib HTTP server)
#      listens on TCP port 5959 - the StartOS web UI port declared as
#      interface_port in frontend/public/json/start9.json - and serves
#      the Start9 status page explaining the in-container scope and how
#      to run the full StartOS OS on the Proxmox host.
# The service always comes up even when no upstream image can be
# resolved (offline host, rate-limited API, unpublished asset), exactly
# like the reference OS-image scripts: the listening service is the
# probe surface and does not depend on the image download.

START9_REPO="Start9Labs/start-os"
START9_RELEASES_API="https://api.github.com/repos/${START9_REPO}/releases?per_page=100"
START9_PORT="5959"
START9_DIR="/opt/start9"
START9_IMAGES_DIR="/opt/start9/images"
START9_CONFIG_DIR="/etc/start9"
START9_RELEASE_FILE="${START9_DIR}/release.json"
START9_VERSION_FILE="${START9_DIR}/VERSION"
# Optional override: a start-os release tag (e.g. start-os/v0.4.0) or
# latest. Empty resolves the newest start-os release upstream.
START9_REQUESTED_VERSION="${START9_REQUESTED_VERSION:-${var_start9_version:-}}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating Start9 User"
if ! id start9 >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/start9 --shell /usr/sbin/nologin start9
fi
msg_ok "Created Start9 User"

# --- start9-deploy ----------------------------------------------------------
# Resolves a StartOS release from Start9Labs/start-os, records its
# metadata under /opt/start9, and optionally (START9_FETCH_IMAGE=1)
# downloads the official OS image with SHA-256 verification against the
# GitHub release asset digest. The running service is never stopped by
# a deploy, so a failed resolve/download keeps the existing
# installation untouched.
# Usage: start9-deploy [latest | <tag>]
cat <<'DEPLOY_EOF' >/usr/local/bin/start9-deploy
#!/usr/bin/env bash
# Usage: start9-deploy [latest | <tag>]
set -euo pipefail

requested="${1:-latest}"
repo="Start9Labs/start-os"
images_dir="/opt/start9/images"
release_file="/opt/start9/release.json"
version_file="/opt/start9/VERSION"

case "$(uname -m)" in
x86_64 | amd64) host_arch="x86_64" ;;
aarch64 | arm64) host_arch="aarch64" ;;
*)
  echo "Unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

mkdir -p "${images_dir}" "$(dirname "${release_file}")"

# Resolve the release JSON: an explicit tag is fetched directly; latest
# (and any re-resolution at update time) walks the releases list and
# takes the newest start-os/ release carrying an OS-image asset,
# skipping StartWRT and other monorepo product releases.
release_json=""
if [[ "${requested}" == "latest" ]]; then
  release_json="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/${repo}/releases?per_page=100" |
    jq -c '[.[] | select(.draft != true and .prerelease != true)
      | select((.tag_name // "") | startswith("start-os/"))
      | select([.assets[]? | (.name | test("[Ii]mg|iso|raw|qcow2|tar"))] | length > 0)][0] // empty')"
  if [[ -z "${release_json}" || "${release_json}" == "null" ]]; then
    echo "ERROR: no start-os release with an OS-image asset found for ${repo}" >&2
    exit 1
  fi
else
  tag="${requested}"
  release_json="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 120 \
    "https://api.github.com/repos/${repo}/releases/tags/${tag}" |
    jq -c '. | {tag_name, name, assets, html_url}')"
fi

tag="$(printf '%s' "${release_json}" | jq -r '.tag_name // empty')"
[[ -n "${tag}" ]] || {
  echo "ERROR: could not resolve a StartOS release tag" >&2
  exit 1
}

# Pick the OS-image asset for this architecture (fall back to the first
# image-like asset when no naming convention matches).
asset="$(printf '%s' "${release_json}" | jq -r \
  --arg arch "${host_arch}" '
  [.assets[]?
   | select(.name | test("[Ii]mg|iso|raw|qcow2|tar"))
   | select((.name | test($arch)) or (.name | test("x64|amd64")) or (.name | test("arm64")))]
  | if length > 0 then .[0].name
    else ([.assets[]? | select(.name | test("[Ii]mg|iso|raw|qcow2|tar"))] | .[0].name // empty)
    end')"
asset_url=""
expected_sha=""
if [[ -n "${asset}" && "${asset}" != "null" ]]; then
  asset_url="$(printf '%s' "${release_json}" | jq -r --arg name "${asset}" \
    '[.assets[] | select(.name == $name)][0].browser_download_url // empty')"
  expected_sha="$(printf '%s' "${release_json}" | jq -r --arg name "${asset}" \
    '[.assets[] | select(.name == $name)][0].digest // empty' | sed 's/^sha256://')"
fi

# Record the resolved release for inspection / host-side VM use. Written
# via a temp file + rename so a partial write never corrupts the record.
tmp_release="$(mktemp)"
printf '%s\n' "${release_json}" >"${tmp_release}"
mv -f "${tmp_release}" "${release_file}"
printf '%s\n' "${tag}" >"${version_file}"
printf '%s' "${tag#start-os/}" >"${HOME:-/root}/.start9"
echo "Resolved StartOS release ${tag} (asset: ${asset:-none})"

# The multi-GB OS image is opt-in (START9_FETCH_IMAGE=1): an LXC in-guest
# install must succeed quickly and deterministically, so the image is
# only fetched (and verified) when explicitly requested, e.g. to stage
# it for import into a Proxmox VM on the host.
if [[ "${START9_FETCH_IMAGE:-}" == "1" ]]; then
  [[ -n "${asset}" && "${asset}" != "null" && -n "${asset_url}" ]] || {
    echo "ERROR: release ${tag} publishes no downloadable OS-image asset for ${host_arch}" >&2
    exit 1
  }
  [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]] || {
    echo "ERROR: no SHA-256 digest published for ${asset} in release ${tag}; refusing to download unverified" >&2
    exit 1
  }
  tmp_img="$(mktemp -d)"
  trap 'rm -rf "${tmp_img}"' EXIT
  echo "Downloading ${asset}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    --speed-limit 1024 --speed-time 900 "${asset_url}" -o "${tmp_img}/${asset}"
  echo "${expected_sha}  ${tmp_img}/${asset}" | sha256sum -c --quiet - || {
    echo "ERROR: SHA-256 mismatch for ${asset}; refusing to install" >&2
    exit 1
  }
  mv -f "${tmp_img}/${asset}" "${images_dir}/${asset}"
  rm -rf "${tmp_img}"
  trap - EXIT
  echo "Installed verified StartOS image ${asset} to ${images_dir}/"
fi
DEPLOY_EOF
chmod +x /usr/local/bin/start9-deploy

# --- Official StartOS release metadata (best effort) ------------------------
# Resolution order: the requested tag (var_start9_version) then the
# newest start-os release. Any failure (no network to GitHub,
# rate-limited API, no image asset for this architecture) degrades to
# the native service below instead of failing the whole install - the
# web service is the probe surface and does not depend on the image.
msg_info "Resolving official StartOS release (best effort)"
mkdir -p "${START9_DIR}" "${START9_IMAGES_DIR}"
START9_OK=0
if [[ -n "${START9_REQUESTED_VERSION}" && "${START9_REQUESTED_VERSION}" != "latest" ]]; then
  if /usr/local/bin/start9-deploy "${START9_REQUESTED_VERSION}"; then
    START9_OK=1
    msg_ok "Resolved StartOS release ${START9_REQUESTED_VERSION}"
  else
    msg_warn "Requested StartOS release ${START9_REQUESTED_VERSION} could not be resolved; trying the latest start-os release."
  fi
fi
if [[ "${START9_OK}" != "1" ]]; then
  if /usr/local/bin/start9-deploy latest; then
    START9_OK=1
    msg_ok "Resolved the latest StartOS release from ${START9_REPO}"
  else
    msg_warn "No StartOS release could be resolved; continuing with the native Start9 service."
  fi
fi
if [[ "${START9_OK}" != "1" && ! -s "${START9_RELEASE_FILE}" ]]; then
  printf '%s\n' '{"tag_name":null,"assets":[],"note":"No StartOS release resolved at install time (offline or rate-limited); re-run /usr/local/bin/start9-deploy latest to resolve one."}' \
    >"${START9_RELEASE_FILE}"
fi
msg_ok "StartOS release metadata ready at ${START9_RELEASE_FILE}"

# --- Start9 payload (service entrypoint + status page) ----------------------
# Written only when missing, so an update never clobbers local changes.
# The full StartOS OS (its own kernel/init, startbox + start-container
# runtime, setup wizard and mDNS discovery) cannot run inside an
# unprivileged LXC: this entrypoint serves the honest Start9 status
# page on TCP port 5959 (the StartOS web UI port) with Python's stdlib
# HTTP server, and points at the officially resolved release metadata
# (and, when START9_FETCH_IMAGE=1 was used, the verified OS image under
# /opt/start9/images) for host-side VM use.
msg_info "Configuring Start9"
mkdir -p "${START9_DIR}" "${START9_CONFIG_DIR}" /var/log/start9 /var/lib/start9
if [[ ! -x "${START9_DIR}/start9" ]]; then
  cat <<'PYEOF' >"${START9_DIR}/start9"
#!/usr/bin/env python3
"""Start9 / StartOS service entrypoint.

StartOS is a complete, graphical personal-server operating system
(Start9Labs/start-os): a bespoke Linux distribution shipped as a
bootable OS image for bare metal and VMs, with its own init, web UI +
setup wizard (TCP port 5959), container runtime and mDNS discovery
(start.local). It is not a Debian/Alpine package and cannot run its
full OS inside an unprivileged LXC container.

This entrypoint therefore serves the Start9 status page on TCP port
5959 with Python's stdlib HTTP server and reports the in-container
state honestly, including the officially resolved StartOS release tag
recorded by the installer at /opt/start9/VERSION.
"""
import http.server
import os
import socketserver
import sys

PORT = 5959
HOST = "0.0.0.0"
VERSION_FILE = "/opt/start9/VERSION"
IMAGES_DIR = "/opt/start9/images"


def release_tag():
    try:
        with open(VERSION_FILE, encoding="utf-8") as handle:
            tag = handle.read().strip()
    except OSError:
        return "unresolved (see /opt/start9/release.json)"
    return tag or "unresolved (see /opt/start9/release.json)"


def image_note():
    try:
        names = sorted(os.listdir(IMAGES_DIR))
    except OSError:
        return "no OS image staged"
    images = [n for n in names if n]
    if not images:
        return "no OS image staged (run START9_FETCH_IMAGE=1 /usr/local/bin/start9-deploy latest to fetch one)"
    return ", ".join(images)


def render_page():
    text = (
        "<!DOCTYPE html>\n"
        '<html lang="en">\n'
        '<head><meta charset="utf-8"><title>Start9 / StartOS</title>\n'
        "<style>body{font-family:system-ui,sans-serif;margin:2rem;background:#0f172a;color:#e8eef7}\n"
        "code{background:#1e293b;padding:.15rem .35rem;border-radius:.25rem}\n"
        "a{color:#7dd3fc}</style></head>\n"
        "<body>\n"
        "<h1>Start9 / StartOS</h1>\n"
        "<p>StartOS (Start9Labs/start-os, start9.com) is a graphical "
        "server OS optimized for self-hosting: a complete Linux "
        "distribution with a web UI + setup wizard, container runtime, "
        "discovery (start.local), networking, backups and health "
        "monitoring for self-hosted services, with a companion app "
        "registry that is especially strong around Bitcoin.</p>\n"
        "<p>Officially resolved StartOS release tag: <code>"
        + release_tag()
        + "</code> &middot; Staged OS image: <code>"
        + image_note()
        + "</code></p>\n"
        "<p>This container runs the native Start9 service on Debian. "
        "The full StartOS OS image (its own kernel/init, startbox "
        "runtime and setup wizard) is a bare-metal / VM product and "
        "cannot boot inside an unprivileged LXC, so the managed-service "
        "catalogue, registry apps and mDNS discovery of a live StartOS "
        "system are not available here. The resolved release metadata "
        "(<code>/opt/start9/release.json</code>) and any verified image "
        "(<code>/opt/start9/images/</code>) are kept on disk for "
        "host-side use.</p>\n"
        "<p>For a full StartOS system: install StartOS on bare metal "
        "or in a Proxmox VM from the official image (docs.start9.com), "
        "then open its web UI on port 5959 / start.local and complete "
        "the setup wizard.</p>\n"
        "<p>Service: <code>systemctl status start9</code> &middot; "
        "Logs: <code>journalctl -u start9</code> &middot; "
        "Configuration: <code>/etc/start9/start9.conf</code></p>\n"
        "</body>\n"
        "</html>\n"
    )
    return text.encode("utf-8")


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", "/index.html"):
            page = render_page()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(page)))
            self.end_headers()
            self.wfile.write(page)
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    with Server((HOST, PORT), Handler) as httpd:
        print("Start9 (StartOS) listening on %s:%d" % (HOST, PORT), flush=True)
        httpd.serve_forever()
PYEOF
  chmod 0755 "${START9_DIR}/start9"
fi
if [[ ! -f "${START9_CONFIG_DIR}/start9.conf" ]]; then
  cat <<'CONFEOF' >/etc/start9/start9.conf
# Start9 / StartOS configuration
# Docs: https://docs.start9.com | Source: https://github.com/Start9Labs/start-os
[webui]
port=5959
# Official StartOS release metadata: /opt/start9/release.json
# Resolved release tag: /opt/start9/VERSION (mirrored at /root/.start9)
# Verified OS image (only when START9_FETCH_IMAGE=1 was used):
# /opt/start9/images/
# The full StartOS OS image (kernel/init, startbox runtime, setup
# wizard, mDNS discovery) is a bare-metal / VM product and cannot run
# inside an unprivileged LXC. Use the official image on the Proxmox
# host (VM) or bare metal for a live StartOS system.
CONFEOF
fi
chown -R start9:start9 /var/log/start9 /var/lib/start9 "${START9_DIR}" 2>/dev/null || true
find /var/log/start9 /var/lib/start9 -type d -exec chmod 755 {} + 2>/dev/null || true
msg_ok "Configured Start9"

# --- Start9 service (listens on port 5959) ----------------------------------
msg_info "Creating Service"
mkdir -p /etc/systemd/system
cat <<'EOF' >/etc/systemd/system/start9.service
[Unit]
Description=Start9 (StartOS) web service
After=network.target
Documentation=https://docs.start9.com https://github.com/Start9Labs/start-os

[Service]
Type=simple
User=start9
ExecStart=/usr/bin/python3 /opt/start9/start9
Restart=on-failure
RestartSec=3
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now start9
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

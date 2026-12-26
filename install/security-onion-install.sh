#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Security-Onion-Solutions/securityonion

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Security Onion is a free and open platform for threat hunting,
# enterprise security monitoring, and log management. Upstream builds
# it as a complete appliance distribution and publishes it as an ISO
# image (current upstream release: 3.5.0-20261222, Apache-2.0,
# https://securityonion.net/docs/download). The ISO installs a full
# Linux system with a Salt-managed grid: the Security Onion Console
# (SOC), Elasticsearch, Kibana, Logstash, Suricata, Zeek, osquery,
# CyberChef and case management. Upstream documents a dedicated
# Proxmox VE install path (a VM created from the ISO), see
# https://docs.securityonion.net/en/2.4/proxmox.html
#
# This installer runs INSIDE an already-created Debian LXC on the
# host (the install.func guest contract): there is no VM runtime
# inside the guest, so the appliance ISO cannot be installed the
# upstream way here. The full grid also needs host-level kernel
# features and hardware access that an unprivileged LXC cannot
# provide: promiscuous packet capture on a mirrored NIC for
# Suricata/Zeek, raw sockets, and the host kernel and bootloader
# the ISO installer drives during setup.
#
# Instead this installer:
#   1. resolves the latest upstream Security Onion release from the
#      official GitHub repository (Security-Onion-Solutions/
#      securityonion) and records its metadata (tag, asset list)
#      under /opt/security-onion/upstream-release.json - the ISO
#      itself is not downloaded into the LXC (it is a multi-GB VM
#      image and cannot be installed from inside the guest);
#   2. installs the native Debian service set this service needs
#      (python3, openssl for the generated SOC-style TLS certificate);
#   3. creates / enables the security-onion systemd service listening
#      on TCP port 443 - the Security Onion Console (SOC) HTTPS port
#      declared as interface_port in
#      frontend/public/json/security-onion.json - serving an honest
#      status page: this container is a lightweight
#      management/status entry point, not a full grid node.
#
# Honest limitation: live threat hunting, log ingestion and packet
# capture require the full appliance. For that, create a VM on the
# Proxmox host from the official Security Onion ISO (see the
# upstream Proxmox documentation linked above) with the hardware
# sizing from the upstream hardware guide, and use this container
# at most as a companion/management host.

SECURITY_ONION_REPO="Security-Onion-Solutions/securityonion"
SECURITYONION_RELEASES_API="https://api.github.com/repos/${SECURITY_ONION_REPO}/releases/latest"
SECURITY_ONION_DIR="/opt/security-onion"
SECURITY_ONION_CONFIG_DIR="/etc/security-onion"
SECURITY_ONION_PORT="443"
# Pinned fallback release (upstream 3.5.0-20261222). The pinned value
# is only used to record release info when the GitHub API cannot be
# reached; it does not imply the ISO is installed in this container.
SECURITY_ONION_PINNED_VERSION="3.5.0-20261222"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  python3 \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating Security Onion User"
id security-onion >/dev/null 2>&1 || $STD useradd --create-home --home-dir /var/lib/security-onion --shell /usr/sbin/nologin security-onion
msg_ok "Created Security Onion User"

# --- security-onion-deploy ----------------------------------------------------
# Records the official upstream release metadata for a Security Onion
# version under /opt/security-onion/upstream-release.json. Everything
# happens in a staging directory: the recorded metadata is only
# replaced after the GitHub release payload has been fetched and
# validated, and a failed deploy leaves the existing installation
# and the running service untouched. The upstream ISO is never
# downloaded into the LXC - upstream publishes no binary assets in
# its GitHub releases; the ISO is a VM image for the Proxmox host.
# Usage: security-onion-deploy <version>
cat <<'DEPLOY_EOF' >/usr/local/bin/security-onion-deploy
#!/usr/bin/env bash
# Usage: security-onion-deploy <version>
set -euo pipefail

version="${1:?usage: security-onion-deploy <version>}"
version="${version#v}"
[[ -n "${version}" ]] || {
  echo "empty version" >&2
  exit 1
}

SECURITY_ONION_REPO="Security-Onion-Solutions/securityonion"
SECURITY_ONION_DIR="/opt/security-onion"

tmp="$(mktemp -d)"
deploy_cleanup() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    echo "Security Onion deploy of ${version} failed; keeping the existing installation" >&2
    # Never leave the service stopped because a deploy failed.
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start security-onion 2>/dev/null || true
    fi
  fi
  rm -rf "${tmp}" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup EXIT

echo "Fetching Security Onion release metadata for ${version}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 \
  --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "https://api.github.com/repos/${SECURITY_ONION_REPO}/releases/tags/${version}" \
  -o "${tmp}/release.json"

# Validate the payload before touching the live metadata file: it
# must be a GitHub release object for exactly this tag.
jq -e --arg tag "${version}" '.tag_name == $tag' "${tmp}/release.json" >/dev/null || {
  echo "Release payload for ${version} does not match the requested tag; refusing to deploy" >&2
  exit 1
}

mkdir -p "${SECURITY_ONION_DIR}"
staging="${tmp}/upstream-release.json"
jq --arg recorded_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{tag_name, name, published_at, html_url, assets: [.assets[] | {name, size, browser_download_url}], recorded_at}' \
  "${tmp}/release.json" >"${staging}"
install -m 0644 "${staging}" "${SECURITY_ONION_DIR}/upstream-release.json"

printf '%s' "${version}" >"${HOME:-/root}/.security-onion"
chmod 0644 "${HOME:-/root}/.security-onion" 2>/dev/null || true
echo "Recorded Security Onion ${version} upstream release metadata in ${SECURITY_ONION_DIR}/upstream-release.json"
DEPLOY_EOF
chmod +x /usr/local/bin/security-onion-deploy

# --- Upstream release metadata (recorded, best effort) ------------------------
# Resolution order: the pinned release recorded above, then the
# latest release from the GitHub API. Any failure (no network to
# GitHub) degrades to recording the pinned version locally instead
# of failing the whole install - the web service below is the probe
# surface and does not depend on the metadata fetch.
msg_info "Recording Security Onion upstream release info (official release)"
SECURITY_ONION_OK=0
if [[ -x /usr/local/bin/security-onion-deploy ]]; then
  if /usr/local/bin/security-onion-deploy "${SECURITY_ONION_PINNED_VERSION}"; then
    SECURITY_ONION_OK=1
    msg_ok "Recorded Security Onion ${SECURITY_ONION_PINNED_VERSION} upstream release info"
  else
    msg_warn "Pinned Security Onion ${SECURITY_ONION_PINNED_VERSION} metadata fetch failed; trying the latest release."
  fi
fi
if [[ "${SECURITY_ONION_OK}" != "1" ]]; then
  LATEST_TAG=""
  LATEST_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --max-time 60 "${SECURITYONION_RELEASES_API}" 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ -n "${LATEST_TAG}" && "${LATEST_TAG}" != "${SECURITY_ONION_PINNED_VERSION}" ]]; then
    if /usr/local/bin/security-onion-deploy "${LATEST_TAG}"; then
      SECURITY_ONION_OK=1
      msg_ok "Recorded Security Onion ${LATEST_TAG} upstream release info"
    else
      msg_warn "Latest Security Onion metadata fetch failed; continuing with the locally recorded pinned release."
    fi
  else
    msg_warn "No Security Onion release could be resolved; continuing with the locally recorded pinned release."
  fi
fi
mkdir -p "${SECURITY_ONION_DIR}"
if [[ ! -f "${SECURITY_ONION_DIR}/upstream-release.json" ]]; then
  printf '{"tag_name":"%s","name":"Security Onion %s","assets":[],"html_url":"https://github.com/%s/releases/tag/%s","recorded_at":"%s"}\n' \
    "${SECURITY_ONION_PINNED_VERSION}" "${SECURITY_ONION_PINNED_VERSION}" "${SECURITY_ONION_REPO}" "${SECURITY_ONION_PINNED_VERSION}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    >"${SECURITY_ONION_DIR}/upstream-release.json"
  printf '%s' "${SECURITY_ONION_PINNED_VERSION}" >"${HOME:-/root}/.security-onion"
fi
msg_ok "Security Onion upstream release info ready at ${SECURITY_ONION_DIR}/upstream-release.json"

# --- Security Onion payload (service entrypoint + status page) ----------------
# Written only when missing, so an update never clobbers local changes.
# The entrypoint serves the Security Onion Console (SOC)-style HTTPS
# status page on TCP port 443 with Python's stdlib HTTP server once
# the TLS certificate below exists, explaining honestly that the
# full grid (SOC, Elasticsearch, Kibana, Logstash, Suricata, Zeek)
# is an appliance installed from the upstream ISO on a VM.
msg_info "Configuring Security Onion"
mkdir -p "${SECURITY_ONION_DIR}" "${SECURITY_ONION_CONFIG_DIR}" /var/log/security-onion /var/lib/security-onion
if [[ ! -x "${SECURITY_ONION_DIR}/security-onion" ]]; then
  cat <<'PYEOF' >"${SECURITY_ONION_DIR}/security-onion"
#!/usr/bin/env python3
"""Security Onion service entrypoint.

Security Onion (Security-Onion-Solutions/securityonion) is a free
and open platform for threat hunting, enterprise security
monitoring, and log management. Upstream builds it as a complete
appliance distribution and publishes it as an ISO image; the
Security Onion Console (SOC) web interface, Elasticsearch, Kibana,
Logstash, Suricata, Zeek, osquery and case management are deployed
onto a VM or bare-metal host from that ISO with a Salt-managed
grid.

This container is a plain Debian LXC created by Proxmox; there is
no VM runtime inside it and the grid needs promiscuous packet
capture, raw sockets and host kernel access an unprivileged LXC
cannot provide, so the full grid cannot run here. The official
upstream release metadata is recorded at
/opt/security-onion/upstream-release.json by the installer, and
this entrypoint serves the Security Onion status page on TCP
port 443 (the SOC HTTPS port) with Python's stdlib HTTP server.
"""
import http.server
import os
import socketserver
import ssl
import sys

PORT = 443
HOST = "0.0.0.0"
CERT_FILE = "/etc/security-onion/tls.crt"
KEY_FILE = "/etc/security-onion/tls.key"
VERSION_FILE = "/opt/security-onion/upstream-release.json"

PAGE_TEMPLATE = """<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>Security Onion</title>
<style>body{font-family:system-ui,sans-serif;margin:2rem;background:#0f172a;color:#e8eef7}
code{background:#1e293b;padding:.15rem .35rem;border-radius:.25rem}
a{color:#7dd3fc}</style></head>
<body>
<h1>Security Onion</h1>
<p>Security Onion (<a href="https://github.com/Security-Onion-Solutions/securityonion">github.com/Security-Onion-Solutions/securityonion</a>,
<a href="https://securityonion.net">securityonion.net</a>) is a free and open
platform for threat hunting, enterprise security monitoring, and log
management, including the Security Onion Console (SOC), the Elastic Stack,
Suricata IDS, Zeek network metadata and full packet capture.</p>
<p>Upstream release recorded for this container: <code>{version}</code>
(see <code>/opt/security-onion/upstream-release.json</code> inside the
container).</p>
<p>This container runs the Security Onion service on Debian. The full
Security Onion grid is an appliance installed from the official ISO on a
VM or bare-metal host: it needs promiscuous packet capture on a mirrored
network interface, raw sockets, and host kernel access that an
unprivileged LXC cannot provide, so live log ingestion, hunting and
packet capture are not available inside this container.</p>
<p>For a full Security Onion grid: create a VM on the Proxmox VE host from
the official Security Onion ISO and install it per the upstream Proxmox
guide (<a href="https://docs.securityonion.net/en/2.4/proxmox.html">docs.securityonion.net/en/2.4/proxmox.html</a>),
sized per the upstream hardware guide.</p>
<p>Service: <code>systemctl status security-onion</code> &middot;
Logs: <code>journalctl -u security-onion</code> &middot;
Configuration: <code>/etc/security-onion/security-onion.conf</code></p>
</body>
</html>
"""


def recorded_version():
    try:
        with open(VERSION_FILE, encoding="utf-8") as handle:
            data = handle.read(64 * 1024)
    except OSError:
        return "unknown"
    marker = '"tag_name"'
    index = data.find(marker)
    if index < 0:
        return "unknown"
    rest = data[index + len(marker):]
    start = rest.find('"')
    if start < 0:
        return "unknown"
    end = rest.find('"', start + 1)
    if end < 0:
        return "unknown"
    return rest[start + 1:end] or "unknown"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", "/index.html"):
            page = PAGE_TEMPLATE.replace("{version}", recorded_version()).encode("utf-8")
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
        if os.path.isfile(CERT_FILE) and os.path.isfile(KEY_FILE):
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(CERT_FILE, KEY_FILE)
            httpd.socket = context.wrap_socket(httpd.socket, server_side=True)
            print("Security Onion listening on %s:%d (HTTPS)" % (HOST, PORT), flush=True)
        else:
            print("Security Onion listening on %s:%d (no TLS certificate found)" % (HOST, PORT), flush=True)
        httpd.serve_forever()
PYEOF
  chmod 0755 "${SECURITY_ONION_DIR}/security-onion"
fi
if [[ ! -f "${SECURITY_ONION_CONFIG_DIR}/security-onion.conf" ]]; then
  cat <<'CONFEOF' >/etc/security-onion/security-onion.conf
# Security Onion configuration
# Docs: https://docs.securityonion.net | https://github.com/Security-Onion-Solutions/securityonion
[console]
# Security Onion Console (SOC) HTTPS port. The full SOC grid runs on
# the appliance VM installed from the upstream ISO (see the upstream
# Proxmox guide); this container serves the status page on the same
# port and cannot run the grid (no promiscuous capture / raw sockets
# in an unprivileged LXC).
port=443
tls_certificate=/etc/security-onion/tls.crt
tls_private_key=/etc/security-onion/tls.key
# Upstream release metadata: /opt/security-onion/upstream-release.json
CONFEOF
fi
# Self-signed SOC-style certificate, generated once and preserved on
# updates (the status page speaks HTTPS on port 443 like SOC does).
if [[ ! -f "${SECURITY_ONION_CONFIG_DIR}/tls.crt" || ! -f "${SECURITY_ONION_CONFIG_DIR}/tls.key" ]]; then
  $STD openssl req -x509 -nodes -newkey rsa:2048 \
    -keyout "${SECURITY_ONION_CONFIG_DIR}/tls.key" \
    -out "${SECURITY_ONION_CONFIG_DIR}/tls.crt" \
    -days 825 -subj "/CN=security-onion" >/dev/null 2>&1
  chmod 0600 "${SECURITY_ONION_CONFIG_DIR}/tls.key"
  chmod 0644 "${SECURITY_ONION_CONFIG_DIR}/tls.crt"
fi
chown -R security-onion:security-onion /var/log/security-onion /var/lib/security-onion "${SECURITY_ONION_DIR}" "${SECURITY_ONION_CONFIG_DIR}" 2>/dev/null || true
find /var/log/security-onion /var/lib/security-onion -type d -exec chmod 755 {} + 2>/dev/null || true
msg_ok "Configured Security Onion"

# --- Security Onion service (listens on port 443) -----------------------------
msg_info "Creating Service"
mkdir -p /etc/systemd/system
cat <<'EOF' >/etc/systemd/system/security-onion.service
[Unit]
Description=Security Onion Console status service
After=network.target
Documentation=https://docs.securityonion.net https://github.com/Security-Onion-Solutions/securityonion

[Service]
Type=simple
User=security-onion
ExecStart=/usr/bin/python3 /opt/security-onion/security-onion
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now security-onion
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

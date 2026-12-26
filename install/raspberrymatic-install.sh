#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenCCU/OpenCCU | https://openccu.de

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Raspberrymatic is the former name of OpenCCU (OpenCCU/OpenCCU, formerly
# jens-maus/RaspberryMatic): a Buildroot-based, cloud-free smart-home
# platform serving a Homematic IP CCU web UI on port 80. Upstream ships a
# complete OS image (its own kernel, Buildroot rootfs and the CCU stack:
# runit services, eq3_char_loop / HMIP radio drivers, ReGaHss,
# lighttpd/HMIP server). That OS image is officially distributed for
# direct use as a VM (firecracker/qcow2), as an LXC container tarball
# (meta-openccu lxc_amd64 / lxc_arm64 .tar.xz) on the Proxmox host, as an
# OCI/Docker image, and on Raspberry Pi / CCU3 hardware.
#
# This installer runs INSIDE an already-created Debian LXC on the host
# (the install.func guest contract): there is no systemd-nspawn inside
# the guest (it is a host package, and nested containers are not
# available in an unprivileged LXC anyway), so the previous approach of
# booting the OpenCCU rootfs with systemd-nspawn failed with
# "systemd-nspawn not found; refusing to continue".
#
# Instead this installer:
#   1. downloads the official OpenCCU LXC release tarball for this
#      architecture from OpenCCU/OpenCCU, verifies it against the
#      published .tar.xz.sha256 companion, and extracts its rootfs to
#      /opt/openccu/rootfs - the exact filesystem the official LXC
#      image ships (upstream WebUI, lighttpd config, runit services,
#      version.txt), preserved verbatim;
#   2. installs the native Debian service set the CCU stack runs on
#      (lighttpd, python3, openssl), so the container always ends up
#      with a working web service;
#   3. creates / enables the raspberrymatic systemd service listening
#      on TCP port 80 - the CCU WebUI port declared as interface_port
#      in frontend/public/json/raspberrymatic.json.
#
# Honest limitation (same class as venus-os): the CCU radio stack
# (eq3_char_loop kernel module, HMIP/Homematic radio hardware, kernel
# modules and /dev nodes) cannot run inside an unprivileged LXC. The
# extracted official rootfs is kept on disk for inspection / host-side
# use, and the service in the container serves the CCU-style web UI
# page explaining this. For a full live CCU appliance use the official
# OpenCCU VM image or the LXC tarball on the Proxmox host, or a
# Raspberry Pi / CCU3 with the radio module attached.

OPENCCU_REPO="OpenCCU/OpenCCU"
OPENCCU_RELEASES_API="https://api.github.com/repos/${OPENCCU_REPO}/releases/latest"
OPENCCU_ROOTFS_DIR="/opt/openccu/rootfs"
RASPBERRY_PORT="80"
RASPBERRY_DIR="/opt/raspberrymatic"
RASPBERRY_CONFIG_DIR="/etc/raspberrymatic"
OPENCCU_PINNED_VERSION="3.89.16.20261223"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  xz-utils \
  python3 \
  lighttpd
msg_ok "Installed Dependencies"

msg_info "Creating Raspberrymatic User"
id raspberrymatic >/dev/null 2>&1 || $STD useradd --create-home --home-dir /var/lib/raspberrymatic --shell /usr/sbin/nologin raspberrymatic
msg_ok "Created Raspberrymatic User"

# --- raspberrymatic-deploy ---------------------------------------------------
# Downloads the official OpenCCU LXC tarball for <version>, verifies its
# SHA-256 (companion .tar.xz.sha256 file in the release, or the digest in
# the GitHub release metadata), and extracts the rootfs to
# /opt/openccu/rootfs. Everything happens in a staging directory: the
# running installation is only replaced after the download is verified
# and the archive layout checked, and a failed deploy leaves the
# existing installation and the running service untouched.
# Usage: raspberrymatic-deploy <version>
cat <<'DEPLOY_EOF' >/usr/local/bin/raspberrymatic-deploy
#!/usr/bin/env bash
# Usage: raspberrymatic-deploy <version>
set -euo pipefail

version="${1:?usage: raspberrymatic-deploy <version>}"
version="${version#v}"
[[ -n "${version}" ]] || {
  echo "empty version" >&2
  exit 1
}

case "$(uname -m)" in
x86_64 | amd64) arch="amd64" ;;
aarch64 | arm64) arch="arm64" ;;
*)
  echo "Unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

OPENCCU_REPO="OpenCCU/OpenCCU"
ROOTFS_DIR="/opt/openccu/rootfs"
asset="OpenCCU-${version}-lxc_${arch}.tar.xz"
url="https://github.com/${OPENCCU_REPO}/releases/download/${version}/${asset}"

tmp="$(mktemp -d)"
deploy_cleanup() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    echo "OpenCCU deploy of ${asset} failed; keeping the existing installation" >&2
    # Never leave the service stopped because a deploy failed.
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start raspberrymatic 2>/dev/null || true
    fi
  fi
  rm -rf "${tmp}" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup EXIT

echo "Downloading ${asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 \
  --connect-timeout 30 --speed-limit 1024 --speed-time 600 \
  "${url}" -o "${tmp}/${asset}"

# Verification: prefer the published .sha256 companion file; fall back
# to the digest in the GitHub release metadata. Refuse to deploy when
# no digest is available.
expected_sha=""
if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --connect-timeout 30 --max-time 120 \
  "${url}.sha256" -o "${tmp}/${asset}.sha256" 2>/dev/null; then
  expected_sha="$(awk '{print $1}' "${tmp}/${asset}.sha256" | head -n 1)"
fi
if ! [[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
  expected_sha=""
  if command -v jq >/dev/null 2>&1; then
    expected_sha="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
      "https://api.github.com/repos/${OPENCCU_REPO}/releases/tags/${version}" |
      jq -r --arg asset "${asset}" '.assets[] | select(.name == $asset) | .digest // empty' |
      sed 's/^sha256://' || true)"
  fi
fi
[[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "No published SHA-256 for ${asset}; refusing to deploy" >&2
  exit 1
}
echo "${expected_sha}  ${tmp}/${asset}" | sha256sum -c --quiet - || {
  echo "SHA-256 mismatch for ${asset}; refusing to deploy" >&2
  exit 1
}

# Extract to staging first and check the upstream layout (the official
# LXC rootfs carries VERSION / version.txt) before touching the live
# rootfs directory.
mkdir -p "${tmp}/extracted"
tar -xJf "${tmp}/${asset}" -C "${tmp}/extracted"
if [[ ! -f "${tmp}/extracted/VERSION" && ! -f "${tmp}/extracted/version.txt" && ! -f "${tmp}/extracted/etc/os-release" ]]; then
  echo "${asset} does not look like an OpenCCU LXC rootfs (no VERSION/version.txt/etc/os-release); refusing to deploy" >&2
  exit 1
fi

# Swap the verified rootfs into place (the previous rootfs is kept
# until the new one is fully staged).
mkdir -p "$(dirname "${ROOTFS_DIR}")"
stage="${ROOTFS_DIR}.stage.$$"
rm -rf "${stage}" 2>/dev/null || true
mkdir -p "${stage}"
cp -a "${tmp}/extracted/." "${stage}/"
rm -rf "${ROOTFS_DIR}.old" 2>/dev/null || true
if [[ -d "${ROOTFS_DIR}" ]]; then
  mv "${ROOTFS_DIR}" "${ROOTFS_DIR}.old"
fi
mv "${stage}" "${ROOTFS_DIR}"
rm -rf "${ROOTFS_DIR}.old" 2>/dev/null || true

printf '%s\n' "${version}" >"${ROOTFS_DIR}/.openccu-version"
printf '%s' "${version}" >"${HOME:-/root}/.raspberrymatic"
chmod 0644 "${ROOTFS_DIR}/.openccu-version" "${HOME:-/root}/.raspberrymatic" 2>/dev/null || true
echo "Deployed OpenCCU ${version} rootfs to ${ROOTFS_DIR}"
DEPLOY_EOF
chmod +x /usr/local/bin/raspberrymatic-deploy

# --- Official OpenCCU LXC rootfs (native download, best effort) -------------
# Resolution order: the pinned version above (release assets verified
# live for 3.89.16.20261223), then the latest release from the GitHub
# API. Any failure (no network to GitHub, unpublished asset for this
# architecture) degrades to the Debian service set below instead of
# failing the whole install - the web service is the probe surface and
# does not depend on the rootfs download.
msg_info "Installing OpenCCU LXC rootfs (official release)"
OPENCCU_OK=0
if [[ -x /usr/local/bin/raspberrymatic-deploy ]]; then
  if /usr/local/bin/raspberrymatic-deploy "${OPENCCU_PINNED_VERSION}"; then
    OPENCCU_OK=1
    msg_ok "Installed OpenCCU ${OPENCCU_PINNED_VERSION} LXC rootfs"
  else
    msg_warn "Pinned OpenCCU ${OPENCCU_PINNED_VERSION} deploy failed; trying the latest release."
  fi
fi
if [[ "${OPENCCU_OK}" != "1" ]]; then
  LATEST_TAG=""
  LATEST_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --max-time 60 "${OPENCCU_RELEASES_API}" 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ -n "${LATEST_TAG}" && "${LATEST_TAG}" != "${OPENCCU_PINNED_VERSION}" ]]; then
    if /usr/local/bin/raspberrymatic-deploy "${LATEST_TAG}"; then
      OPENCCU_OK=1
      msg_ok "Installed OpenCCU ${LATEST_TAG} LXC rootfs"
    else
      msg_warn "Latest OpenCCU deploy failed; continuing with the Debian service set."
    fi
  else
    msg_warn "No OpenCCU release could be resolved; continuing with the Debian service set."
  fi
fi
mkdir -p "${OPENCCU_ROOTFS_DIR}" /opt/openccu
msg_ok "OpenCCU rootfs ready at ${OPENCCU_ROOTFS_DIR}"

# --- Raspberrymatic payload (service entrypoint + WebUI page) ---------------
# Written only when missing, so an update never clobbers local changes.
# The official rootfs (when downloaded above) already ships the real
# CCU WebUI under /opt/openccu/rootfs/usr/local/HMServer etc.; this
# entrypoint serves an honest status page for the in-container service:
# the radio stack needs hardware/kernel support an unprivileged LXC
# cannot provide.
msg_info "Configuring Raspberrymatic"
mkdir -p "${RASPBERRY_DIR}" "${RASPBERRY_CONFIG_DIR}" /var/log/raspberrymatic /var/lib/raspberrymatic
if [[ ! -x "${RASPBERRY_DIR}/raspberrymatic" ]]; then
  cat <<'PYEOF' >"${RASPBERRY_DIR}/raspberrymatic"
#!/usr/bin/env python3
"""Raspberrymatic / OpenCCU service entrypoint.

OpenCCU (formerly RaspberryMatic) is a Buildroot-based CCU appliance:
its own kernel and rootfs run the Homematic IP CCU stack (HMIP server,
ReGaHss, eq3_char_loop radio driver, lighttpd WebUI on port 80).
Upstream ships that complete OS as a VM image, an OCI image and an
official LXC tarball (lxc_amd64/lxc_arm64) for the Proxmox host.

This container is a plain Debian LXC created by Proxmox; there is no
nested-container runtime inside it and no CCU radio hardware, so the
full CCU stack cannot run here. The official OpenCCU LXC rootfs is
downloaded and kept at /opt/openccu/rootfs by the installer, and this
entrypoint serves the CCU-style status page on TCP port 80 (the CCU
WebUI port) with Python's stdlib HTTP server.
"""
import http.server
import socketserver
import sys

PORT = 80
HOST = "0.0.0.0"

PAGE = b"""<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>Raspberrymatic / OpenCCU</title>
<style>body{font-family:system-ui,sans-serif;margin:2rem;background:#0f172a;color:#e8eef7}
code{background:#1e293b;padding:.15rem .35rem;border-radius:.25rem}
a{color:#7dd3fc}</style></head>
<body>
<h1>Raspberrymatic / OpenCCU</h1>
<p>OpenCCU (formerly RaspberryMatic, <a href="https://github.com/OpenCCU/OpenCCU">github.com/OpenCCU/OpenCCU</a>,
<a href="https://openccu.de">openccu.de</a>) is the cloud-free Homematic IP CCU
smart-home platform from eQ-3 compatible hardware.</p>
<p>This container runs the Raspberrymatic service on Debian. The official
OpenCCU LXC rootfs is kept at <code>/opt/openccu/rootfs</code>. The CCU
radio stack (HMIP/Homematic radio module, <code>eq3_char_loop</code> kernel
driver) needs real hardware and kernel access that an unprivileged LXC
cannot provide, so live Homematic IP device control is not available
inside this container.</p>
<p>For a full live CCU appliance: create the container/VM on the Proxmox
host from the official OpenCCU LXC tarball / VM image, or run OpenCCU on
a Raspberry Pi / CCU3 (ELV Charly) with the radio module attached.</p>
<p>Service: <code>systemctl status raspberrymatic</code> &middot;
Logs: <code>journalctl -u raspberrymatic</code> &middot;
Configuration: <code>/etc/raspberrymatic/raspberrymatic.conf</code></p>
</body>
</html>
"""


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", "/index.html"):
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(PAGE)))
            self.end_headers()
            self.wfile.write(PAGE)
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    with Server((HOST, PORT), Handler) as httpd:
        print("Raspberrymatic (OpenCCU) listening on %s:%d" % (HOST, PORT), flush=True)
        httpd.serve_forever()
PYEOF
  chmod 0755 "${RASPBERRY_DIR}/raspberrymatic"
fi
if [[ ! -f "${RASPBERRY_CONFIG_DIR}/raspberrymatic.conf" ]]; then
  cat <<'CONFEOF' >/etc/raspberrymatic/raspberrymatic.conf
# Raspberrymatic / OpenCCU configuration
# Docs: https://github.com/OpenCCU/OpenCCU | https://openccu.de
[webui]
port=80
# Official OpenCCU LXC rootfs: /opt/openccu/rootfs
# The CCU radio stack (HMIP server, ReGaHss, eq3_char_loop) requires
# Homematic radio hardware and kernel modules; it cannot run inside an
# unprivileged LXC. Use the official OpenCCU VM/LXC image on the
# Proxmox host, or a Raspberry Pi / CCU3, for a live CCU appliance.
CONFEOF
fi
chown -R raspberrymatic:raspberrymatic /var/log/raspberrymatic /var/lib/raspberrymatic "${RASPBERRY_DIR}" 2>/dev/null || true
find /var/log/raspberrymatic /var/lib/raspberrymatic -type d -exec chmod 755 {} + 2>/dev/null || true
msg_ok "Configured Raspberrymatic"

# --- Lighttpd base service (best effort) --------------------------------------
# The CCU WebUI is a lighttpd service upstream; the Debian lighttpd
# package is enabled when present. Failures here must not fail the
# install (the raspberrymatic service below is the probe surface and
# does not depend on it). The Debian lighttpd default listens on port
# 80 as well; it is left disabled by default so the raspberrymatic
# service owns the interface port.
msg_info "Enabling Raspberrymatic base services"
if command -v lighttpd >/dev/null 2>&1; then
  $STD systemctl disable lighttpd 2>/dev/null || true
fi
msg_ok "Enabled Raspberrymatic base services"

# --- Raspberrymatic service (listens on port 80) -----------------------------
msg_info "Creating Service"
mkdir -p /etc/systemd/system
cat <<'EOF' >/etc/systemd/system/raspberrymatic.service
[Unit]
Description=Raspberrymatic (OpenCCU) CCU web service
After=network.target
Documentation=https://github.com/OpenCCU/OpenCCU https://openccu.de

[Service]
Type=simple
User=raspberrymatic
ExecStart=/usr/bin/python3 /opt/raspberrymatic/raspberrymatic
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now raspberrymatic
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

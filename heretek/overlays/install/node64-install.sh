#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ipv64net/node64

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  dpkg \
  gawk
msg_ok "Installed Dependencies"

REPO="ipv64net/node64"
# Test-only override: NODE64_SRC_DIR points at a directory holding a
# locally built .deb plus node64-deb.sha256 (same layout as the upstream
# release). Unset in normal use, where the newest upstream release is
# fetched from GitHub.
DEB_TMP=$(mktemp -d)
trap 'rm -rf "$DEB_TMP"' EXIT

if [[ -n "${NODE64_SRC_DIR:-}" ]]; then
  [[ -d "$NODE64_SRC_DIR" ]] || {
    msg_error "NODE64_SRC_DIR is not a directory!"
    exit 1
  }
  DEB_FILE=$(find "$NODE64_SRC_DIR" -maxdepth 1 \( -name 'node64_*_amd64.deb' -o -name 'node64_amd64.deb' \) | head -n 1)
  [[ -n "$DEB_FILE" ]] || {
    msg_error "No amd64 .deb found in NODE64_SRC_DIR!"
    exit 1
  }
  SUMS_FILE="$NODE64_SRC_DIR/node64-deb.sha256"
  NODE64_VERSION=$(dpkg-deb -f "$DEB_FILE" Version)
  msg_info "Installing Node64 ${NODE64_VERSION}"
else
  msg_info "Installing ${APP:-Node64}"
  NODE64_VERSION=$(curl -fsSL --proto '=https' --tlsv1.2 https://api.github.com/repos/${REPO}/releases/latest |
    grep -o '"tag_name": *"v[^"]*"' | head -n 1 | sed 's/.*"v\([^"]*\)"/\1/')
  [[ -n "$NODE64_VERSION" ]] || {
    msg_error "Could not determine the latest Node64 release!"
    exit 1
  }
  DEB_FILE="$DEB_TMP/node64_${NODE64_VERSION}_amd64.deb"
  SUMS_FILE="$DEB_TMP/node64-deb.sha256"
  msg_info "Downloading Node64 ${NODE64_VERSION}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$DEB_FILE" \
    "https://github.com/${REPO}/releases/download/v${NODE64_VERSION}/node64_${NODE64_VERSION}_amd64.deb" || {
      msg_error "Download of Node64 ${NODE64_VERSION} failed!"
      exit 1
    }
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$SUMS_FILE" \
    "https://github.com/${REPO}/releases/download/v${NODE64_VERSION}/node64-deb.sha256" || {
      msg_error "Download of the checksum file failed!"
      exit 1
    }
fi

msg_info "Verifying Checksum"
[[ -f "$SUMS_FILE" ]] || {
  msg_error "Checksum file missing!"
  exit 1
}
EXPECTED=$(awk -v f="$(basename "$DEB_FILE")" '$2 == f || $2 == "*" f { print $1; exit }' "$SUMS_FILE")
[[ "$EXPECTED" =~ ^[0-9a-f]{64}$ ]] || {
  msg_error "No checksum for $(basename "$DEB_FILE") in the checksum file!"
  exit 1
}
ACTUAL=$(sha256sum "$DEB_FILE" | awk '{ print $1 }')
[[ "$ACTUAL" == "$EXPECTED" ]] || {
  msg_error "Checksum mismatch!"
  exit 1
}
msg_ok "Checksum Verified"

msg_info "Installing Node64 ${NODE64_VERSION}"
# The package creates the node64 system user, data directory
# (/var/lib/node64), settings (/etc/default/node64) and the node64
# systemd service, and enables + starts it on first install. force-confold
# keeps an existing /etc/default/node64 on upgrades and never prompts.
$STD env DEBIAN_FRONTEND=noninteractive apt-get install -y \
  -o Dpkg::Options::="--force-confold" "$DEB_FILE"
msg_ok "Installed Node64 ${NODE64_VERSION}"

# Unprivileged LXC: the container's capability bounding set (CapBnd in
# /proc/self/status) may not include every capability the package unit
# requests via AmbientCapabilities, which would make systemd refuse to
# start the service ("Failed to change ambient capabilities"). Keep only
# the capabilities the bounding set actually grants (bits: 10 = CAP_NET_
# BIND_SERVICE, 12 = CAP_NET_ADMIN, 13 = CAP_NET_RAW), so features that
# need ports <1024 or raw sockets stay available whenever the container
# permits them. An unprivileged container created with the core defaults
# (nesting enabled) normally retains all three.
CAPBND=$(awk '/^CapBnd:/ { print $2 }' /proc/self/status)
APS=()
[[ $((0x${CAPBND:-0} & (1 << 10))) -ne 0 ]] && APS+=(CAP_NET_BIND_SERVICE)
[[ $((0x${CAPBND:-0} & (1 << 12))) -ne 0 ]] && APS+=(CAP_NET_ADMIN)
[[ $((0x${CAPBND:-0} & (1 << 13))) -ne 0 ]] && APS+=(CAP_NET_RAW)
TARGET_CAPS=$(printf '%s ' "${APS[@]}" | sed 's/ $//')
SUPPLIED_CAPS="CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_NET_ADMIN"
if [[ "$TARGET_CAPS" != "$SUPPLIED_CAPS" ]]; then
  msg_info "Adjusting service capabilities for this container (${TARGET_CAPS:-none})"
  mkdir -p /etc/systemd/system/node64.service.d
  cat <<EOF >/etc/systemd/system/node64.service.d/10-container-caps.conf
# Written by the Node64 installer: this container's bounding set does
# not grant every capability the package unit requests. Only what
# CapBnd allows is kept.
[Service]
AmbientCapabilities=
AmbientCapabilities=${TARGET_CAPS}
CapabilityBoundingSet=${TARGET_CAPS}
EOF
  systemctl daemon-reload
  systemctl restart node64
  msg_ok "Adjusted Service Capabilities"
fi

msg_info "Enabling Node64 Service"
$STD systemctl enable node64
msg_ok "Enabled Node64 Service"

motd_ssh
customize
cleanup_lxc

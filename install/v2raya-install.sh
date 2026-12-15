#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/v2rayA/v2rayA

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
  jq \
  iproute2 \
  iptables \
  nftables
msg_ok "Installed Dependencies"

msg_info "Installing v2rayA"
ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
amd64 | arm64 | armhf) ;;
*)
  msg_error "Unsupported architecture: ${ARCH} (supported: amd64, arm64, armhf)"
  exit 1
  ;;
esac
case "$ARCH" in
amd64) ASSET_ARCH="x64" ;;
arm64) ASSET_ARCH="arm64" ;;
armhf) ASSET_ARCH="armv7" ;;
esac
RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/v2rayA/v2rayA/releases/latest | jq -r .tag_name)"
if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
  msg_error "Could not determine the latest v2rayA release"
  exit 1
fi
DEB="/tmp/installer_debian_${ASSET_ARCH}_${RELEASE#v}.deb"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$DEB" "https://github.com/v2rayA/v2rayA/releases/download/${RELEASE}/installer_debian_${ASSET_ARCH}_${RELEASE#v}.deb"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${DEB}.sha256.txt" "https://github.com/v2rayA/v2rayA/releases/download/${RELEASE}/installer_debian_${ASSET_ARCH}_${RELEASE#v}.deb.sha256.txt"
EXPECTED_SHA="$(awk '{print $1}' "${DEB}.sha256.txt")"
ACTUAL_SHA="$(sha256sum "$DEB" | awk '{print $1}')"
if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
  msg_error "Checksum mismatch for v2rayA package; aborting install"
  rm -f "$DEB" "${DEB}.sha256.txt"
  exit 1
fi
rm -f "${DEB}.sha256.txt"
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "$DEB"
rm -f "$DEB"
msg_ok "Installed v2rayA"

msg_info "Enabling v2rayA Service"
$STD systemctl enable --now v2raya
if ! systemctl is-active --quiet v2raya; then
  msg_error "v2rayA failed to start; check: journalctl -u v2raya"
  exit 1
fi
msg_ok "Started v2rayA"

motd_ssh
customize
cleanup_lxc

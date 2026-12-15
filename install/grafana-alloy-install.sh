#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/grafana/alloy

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
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Grafana Alloy"
ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
amd64 | arm64) ;;
*)
  msg_error "Unsupported architecture: ${ARCH} (supported: amd64, arm64)"
  exit 1
  ;;
esac
RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/grafana/alloy/releases/latest | jq -r .tag_name)"
if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
  msg_error "Could not determine the latest Grafana Alloy release"
  exit 1
fi
DEB_NAME="alloy-${RELEASE#v}-1.${ARCH}.deb"
DEB="/tmp/${DEB_NAME}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$DEB" "https://github.com/grafana/alloy/releases/download/${RELEASE}/${DEB_NAME}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /tmp/alloy-SHA256SUMS "https://github.com/grafana/alloy/releases/download/${RELEASE}/SHA256SUMS"
EXPECTED_SHA="$(grep " ${DEB_NAME}\$" /tmp/alloy-SHA256SUMS | awk '{print $1}')"
ACTUAL_SHA="$(sha256sum "$DEB" | awk '{print $1}')"
if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
  msg_error "Checksum mismatch for Grafana Alloy package; aborting install"
  rm -f "$DEB" /tmp/alloy-SHA256SUMS
  exit 1
fi
rm -f /tmp/alloy-SHA256SUMS
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "$DEB"
rm -f "$DEB"
msg_ok "Installed Grafana Alloy"

msg_info "Enabling Grafana Alloy Service"
# Upstream defaults listen on 127.0.0.1:12345 (loopback only). Bind all
# interfaces so the UI is reachable at http://<IP>:12345; the UI/debug
# server has no authentication, so keep it on a trusted LAN/VPN.
sed -i 's|^CUSTOM_ARGS=.*|CUSTOM_ARGS="--server.http.listen-addr=0.0.0.0:12345"|' /etc/default/alloy
$STD systemctl enable --now alloy
if ! systemctl is-active --quiet alloy; then
  msg_error "Grafana Alloy failed to start; check: journalctl -u alloy"
  exit 1
fi
msg_ok "Started Grafana Alloy"

motd_ssh
customize
cleanup_lxc

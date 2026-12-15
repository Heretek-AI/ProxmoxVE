#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mysterium.network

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
  debconf \
  jq
msg_ok "Installed Dependencies"

msg_info "Accepting Mysterium Network Terms"
echo "myst mysterium/accept_terms boolean true" | debconf-set-selections
msg_ok "Accepted Mysterium Network Terms"

msg_info "Installing Mysterium Network Node"
ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
amd64 | arm64) ;;
*)
  msg_error "Unsupported architecture: ${ARCH} (supported: amd64, arm64)"
  exit 1
  ;;
esac
RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/mysteriumnetwork/node/releases/latest | jq -r .tag_name)"
if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
  msg_error "Could not determine the latest Mysterium Network release"
  exit 1
fi
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "/tmp/myst_linux_${ARCH}.deb" "https://github.com/mysteriumnetwork/node/releases/download/${RELEASE}/myst_linux_${ARCH}.deb"
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "/tmp/myst_linux_${ARCH}.deb"
rm -f "/tmp/myst_linux_${ARCH}.deb"
msg_ok "Installed Mysterium Network Node"

msg_info "Enabling Mysterium Network Node Service"
$STD systemctl enable --now mysterium-node
msg_ok "Started Mysterium Network Node"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://orbitpage.com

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
  curl
msg_ok "Installed Dependencies"

# OrbitPage ships an official Linux installer (github.com/paoloronco/OrbitPage,
# install.sh) that sets up Docker Engine + Compose inside the guest, generates
# the JWT secret, and runs the ghcr.io/paoloronco/orbitpage image on port 8080
# with data in /var/lib/orbitpage. It refuses to run unless invoked from a
# local file next to scripts/orbitpage-update.py, so both files are fetched
# at the pinned upstream version and SHA-256 verified before execution.
ORBITPAGE_VERSION="4.21.74"
ORBITPAGE_INSTALL_SHA256="8df069713e0f8f3152b2a33642db929af152f829c12ba06eeb2a063cf99d3eed"
ORBITPAGE_UPDATE_SHA256="b45425799c45d97cde28cd40540e23e92f93fecc7af2d7cbb07abf4ccf230a9a"
UPSTREAM_DIR="$(mktemp -d)"
trap 'rm -rf "$UPSTREAM_DIR"' EXIT
mkdir -p "$UPSTREAM_DIR/scripts"

msg_info "Downloading OrbitPage ${ORBITPAGE_VERSION} Installer"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 \
  "https://raw.githubusercontent.com/paoloronco/OrbitPage/v${ORBITPAGE_VERSION}/install.sh" \
  -o "$UPSTREAM_DIR/install.sh" || {
    msg_error "Download of the OrbitPage installer failed!"
    exit 1
  }
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 \
  "https://raw.githubusercontent.com/paoloronco/OrbitPage/v${ORBITPAGE_VERSION}/scripts/orbitpage-update.py" \
  -o "$UPSTREAM_DIR/scripts/orbitpage-update.py" || {
    msg_error "Download of the OrbitPage update helper failed!"
    exit 1
  }
msg_ok "Downloaded OrbitPage Installer"

msg_info "Verifying OrbitPage Installer"
[[ "$(sha256sum "$UPSTREAM_DIR/install.sh" | awk '{ print $1 }')" == "$ORBITPAGE_INSTALL_SHA256" ]] || {
  msg_error "Checksum mismatch for install.sh!"
  exit 1
}
[[ "$(sha256sum "$UPSTREAM_DIR/scripts/orbitpage-update.py" | awk '{ print $1 }')" == "$ORBITPAGE_UPDATE_SHA256" ]] || {
  msg_error "Checksum mismatch for orbitpage-update.py!"
  exit 1
}
bash -n "$UPSTREAM_DIR/install.sh" || {
  msg_error "OrbitPage installer failed its syntax check!"
  exit 1
}
msg_ok "Verified OrbitPage Installer"

msg_info "Installing OrbitPage"
$STD bash "$UPSTREAM_DIR/install.sh" || {
  msg_error "OrbitPage installer failed!"
  exit 1
}
msg_ok "Installed OrbitPage"

motd_ssh
customize
cleanup_lxc

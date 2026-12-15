#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/v2rayA/v2rayA

APP="v2rayA"
var_tags="${var_tags:-network;proxy;vpn}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_tun="${var_tun:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! dpkg-query -W -f='${Status}' v2raya 2>/dev/null | grep -q "install ok installed"; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  RELEASE="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/v2rayA/v2rayA/releases/latest | jq -r .tag_name)"
  CURRENT="$(dpkg-query -W -f='${Version}' v2raya 2>/dev/null || echo '')"
  if [[ -z "${RELEASE}" || "${RELEASE}" == "null" ]]; then
    msg_error "Could not determine the latest ${APP} release"
    exit 1
  fi
  if [[ "${RELEASE#v}" == "${CURRENT}" ]]; then
    msg_ok "No update required. ${APP} is already at ${CURRENT}"
    exit
  fi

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

  msg_info "Updating ${APP} to ${RELEASE}"
  DEB="/tmp/installer_debian_${ASSET_ARCH}_${RELEASE#v}.deb"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$DEB" "https://github.com/v2rayA/v2rayA/releases/download/${RELEASE}/installer_debian_${ASSET_ARCH}_${RELEASE#v}.deb"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${DEB}.sha256.txt" "https://github.com/v2rayA/v2rayA/releases/download/${RELEASE}/installer_debian_${ASSET_ARCH}_${RELEASE#v}.deb.sha256.txt"
  EXPECTED_SHA="$(awk '{print $1}' "${DEB}.sha256.txt")"
  ACTUAL_SHA="$(sha256sum "$DEB" | awk '{print $1}')"
  if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
    msg_error "Checksum mismatch for ${APP} package; aborting update"
    rm -f "$DEB" "${DEB}.sha256.txt"
    exit 1
  fi
  rm -f "${DEB}.sha256.txt"
  DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "$DEB"
  rm -f "$DEB"
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:2017${CL}"
echo -e "${INFO}${YW} Register the first administrator account:${CL}"
echo -e "${INFO}${YW} The first registered account becomes administrator with no login required — restrict access to this port (LAN/VPN) before registering on a shared network.${CL}"
echo -e "${INFO}${YW} TUN/transparent proxy needs /dev/net/tun (enabled by this script) and, for tproxy/redirect modes, iptables/nftables inside the container; TUN routing in an unprivileged container may still need host-side ip_forward/CAP_NET_ADMIN — prefer SOCKS/HTTP proxy ports for other hosts.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://i2pd.website

APP="i2pd"
var_tags="${var_tags:-network;privacy;i2p}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! command -v i2pd &>/dev/null; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  I2PD_RELEASE_JSON="$(curl_with_retry "https://api.github.com/repos/PurpleI2P/i2pd/releases/latest" "-" | jq -c .)"
  I2PD_RELEASE="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r '.tag_name // empty')"
  if [[ ! "${I2PD_RELEASE}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not determine the latest i2pd release."
    exit 1
  fi
  I2PD_CURRENT="$(dpkg-query -W -f='${Version}' i2pd 2>/dev/null || echo '')"
  if [[ "${I2PD_CURRENT}" == "${I2PD_RELEASE}-"* ]]; then
    msg_ok "i2pd is already at ${I2PD_CURRENT} - no update required."
    exit
  fi

  I2PD_ARCH="$(dpkg --print-architecture)"
  I2PD_CODENAME="$(
    . /etc/os-release
    echo "${VERSION_CODENAME}"
  )"
  case "${I2PD_ARCH}" in
  amd64 | arm64 | armhf) ;;
  *)
    msg_error "Unsupported architecture: ${I2PD_ARCH}"
    exit 1
    ;;
  esac
  case "${I2PD_CODENAME}" in
  trixie | bookworm | forky) ;;
  *)
    msg_error "Unsupported Debian codename: ${I2PD_CODENAME}"
    exit 1
    ;;
  esac

  I2PD_ASSET="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r --arg codename "${I2PD_CODENAME}" --arg arch "${I2PD_ARCH}" '.assets[].browser_download_url | select(test("^https://github\\.com/PurpleI2P/i2pd/releases/download/[^/]+/i2pd_[0-9]+\\.[0-9]+\\.[0-9]+-1" + $codename + "1_" + $arch + "\\.deb$"))' | head -n 1)"
  I2PD_SUMS_URL="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r '.assets[].browser_download_url | select(test("/SHA512SUMS$"))' | head -n 1)"
  if [[ -z "${I2PD_ASSET}" || -z "${I2PD_SUMS_URL}" ]]; then
    msg_error "No suitable i2pd .deb asset for ${I2PD_CODENAME}/${I2PD_ARCH} in release ${I2PD_RELEASE}."
    exit 1
  fi
  I2PD_DEB_NAME="i2pd_${I2PD_RELEASE}-1${I2PD_CODENAME}1_${I2PD_ARCH}.deb"
  I2PD_DEB="/tmp/${I2PD_DEB_NAME}"
  I2PD_SUMS="/tmp/i2pd_SHA512SUMS"

  msg_info "Stopping Service"
  systemctl stop i2pd
  msg_ok "Stopped Service"

  msg_info "Backing up Configuration"
  cp /etc/i2pd/i2pd.conf /etc/i2pd/i2pd.conf.bak 2>/dev/null || true
  cp /etc/i2pd/tunnels.conf /etc/i2pd/tunnels.conf.bak 2>/dev/null || true
  msg_ok "Backed up Configuration"

  msg_info "Updating i2pd"
  curl_download "${I2PD_DEB}" "${I2PD_ASSET}"
  curl_download "${I2PD_SUMS}" "${I2PD_SUMS_URL}"
  if ! grep -E "[[:space:]]\*?${I2PD_DEB_NAME}$" "${I2PD_SUMS}" | (cd /tmp && sha512sum -c -); then
    msg_error "Checksum verification failed for ${I2PD_DEB_NAME}."
    rm -f "${I2PD_DEB}" "${I2PD_SUMS}"
    exit 1
  fi
  DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "${I2PD_DEB}"
  rm -f "${I2PD_DEB}" "${I2PD_SUMS}"
  msg_ok "Updated i2pd"

  msg_info "Restoring Configuration"
  if [[ -f /etc/i2pd/i2pd.conf.bak ]]; then
    cp /etc/i2pd/i2pd.conf.bak /etc/i2pd/i2pd.conf
    rm -f /etc/i2pd/i2pd.conf.bak
  fi
  if [[ -f /etc/i2pd/tunnels.conf.bak ]]; then
    cp /etc/i2pd/tunnels.conf.bak /etc/i2pd/tunnels.conf
    rm -f /etc/i2pd/tunnels.conf.bak
  fi
  msg_ok "Restored Configuration"

  msg_info "Starting Service"
  systemctl start i2pd
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web Console is available at:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:7070${CL}"
echo -e "${INFO}${YW} HTTP proxy: http://${IP}:4444  SOCKS proxy: ${IP}:4447 (loopback by default; see /etc/i2pd/i2pd.conf).${CL}"

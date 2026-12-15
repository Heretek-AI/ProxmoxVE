#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/badaix/snapcast

APP="Snapcast"
var_tags="${var_tags:-media;audio;multiroom}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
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

  if ! command -v snapserver &>/dev/null; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating Snapcast Server"
  SNAPCAST_ARCH="$(dpkg --print-architecture)"
  SNAPCAST_CODENAME="$(
    . /etc/os-release
    echo "${VERSION_CODENAME}"
  )"
  case "${SNAPCAST_ARCH}" in
  amd64 | arm64 | armhf) ;;
  *)
    msg_error "Unsupported architecture: ${SNAPCAST_ARCH}"
    exit 1
    ;;
  esac
  case "${SNAPCAST_CODENAME}" in
  trixie | bookworm | bullseye) ;;
  *)
    msg_error "Unsupported Debian codename: ${SNAPCAST_CODENAME}"
    exit 1
    ;;
  esac
  SNAPCAST_RELEASE="$(curl_with_retry "https://api.github.com/repos/snapcast/snapcast/releases/latest" "-" | jq -r '.tag_name')"
  if [[ ! "${SNAPCAST_RELEASE}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not determine the latest Snapcast release."
    exit 1
  fi
  SNAPCAST_VERSION="${SNAPCAST_RELEASE#v}"
  SNAPCAST_DEB="/tmp/snapserver_${SNAPCAST_VERSION}-1_${SNAPCAST_ARCH}_${SNAPCAST_CODENAME}.deb"
  curl_download "${SNAPCAST_DEB}" "https://github.com/snapcast/snapcast/releases/download/${SNAPCAST_RELEASE}/snapserver_${SNAPCAST_VERSION}-1_${SNAPCAST_ARCH}_${SNAPCAST_CODENAME}.deb" || {
    msg_error "Failed to download the Snapcast package."
    exit 1
  }

  msg_info "Backing up Configuration"
  rm -f /etc/snapserver.conf.bak
  if ! cp /etc/snapserver.conf /etc/snapserver.conf.bak; then
    msg_error "Failed to back up /etc/snapserver.conf; aborting update."
    rm -f "${SNAPCAST_DEB}"
    exit 1
  fi
  msg_ok "Backed up Configuration"

  msg_info "Stopping Service"
  systemctl stop snapserver
  msg_ok "Stopped Service"

  if ! $STD apt-get install -y "${SNAPCAST_DEB}"; then
    msg_error "Failed to install Snapcast package; restarting service with the previous version."
    rm -f "${SNAPCAST_DEB}"
    systemctl start snapserver
    exit 1
  fi
  rm -f "${SNAPCAST_DEB}"
  msg_ok "Updated Snapcast Server"

  msg_info "Restoring Configuration"
  if ! cp /etc/snapserver.conf.bak /etc/snapserver.conf; then
    msg_error "Failed to restore /etc/snapserver.conf from backup."
    systemctl start snapserver
    exit 1
  fi
  rm -f /etc/snapserver.conf.bak
  msg_ok "Restored Configuration"

  msg_info "Starting Service"
  systemctl start snapserver
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Snapweb is available at:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:1780${CL}"
echo -e "${INFO}${YW} Point snapclients at tcp://${IP}:1704 (streaming) / tcp://${IP}:1705 (control).${CL}"

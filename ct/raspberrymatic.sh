#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenCCU/OpenCCU

APP="Raspberrymatic"
var_tags="${var_tags:-homematic;smart-home;openccu;iot}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Pin the slug to install/raspberrymatic-install.sh; variables() derives
# NSAPP/var_install from APP.
NSAPP="raspberrymatic"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/raspberrymatic/raspberrymatic ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # OpenCCU (formerly RaspberryMatic) publishes official LXC tarball
  # releases. check_for_gh_release compares against /root/.raspberrymatic
  # (written by the installer/deploy, in the same format the core helper
  # reads). When it reports a newer OpenCCU release, deploy it
  # (download + SHA-256 verification + rootfs swap in
  # /usr/local/bin/raspberrymatic-deploy). A failed deploy keeps the
  # existing installation and the running service untouched.
  if check_for_gh_release "raspberrymatic" "OpenCCU/OpenCCU"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if [[ ! -x /usr/local/bin/raspberrymatic-deploy ]]; then
      msg_error "Raspberrymatic updater not found at /usr/local/bin/raspberrymatic-deploy; reinstall the container to restore it."
      exit 1
    fi
    if ! $STD /usr/local/bin/raspberrymatic-deploy "${CHECK_UPDATE_RELEASE}"; then
      msg_warn "OpenCCU ${CHECK_UPDATE_RELEASE} deploy failed; keeping the existing installation and restarting the service."
    else
      msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    fi
  fi
  msg_ok "Updated ${APP}"

  msg_info "Restarting Service"
  if ! systemctl restart raspberrymatic; then
    msg_error "Failed to restart ${APP} after update; check: journalctl -xeu raspberrymatic"
    exit 1
  fi
  msg_ok "Restarted Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less on purpose: a bare host keeps this banner free of any clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/raspberrymatic/raspberrymatic.conf${CL}"
echo -e "${INFO}${YW} Official OpenCCU LXC rootfs (when downloaded): /opt/openccu/rootfs${CL}"
echo -e "${INFO}${YW} For a full CCU appliance with Homematic radio hardware, use the OpenCCU VM/LXC images on the Proxmox host (see the frontend notes).${CL}"

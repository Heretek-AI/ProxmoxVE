#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/victronenergy/venus

APP="Venus OS"
var_tags="${var_tags:-victron;energy;monitoring;iot}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Pin the slug to install/venus-os-install.sh; variables() derives
# NSAPP/var_install from APP ("Venus OS" -> venusos).
NSAPP="venus-os"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/venus/venus-os ]] && ! command -v venus >/dev/null 2>&1; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # Venus OS on Debian is maintained as distro packages, so an update is
  # an APT metadata refresh plus an upgrade of whatever the official
  # Victron repository (or the Debian base) provides. apt_update_safe()
  # is the core helper for this; fall back to a plain apt-get update on
  # core copies that do not ship it.
  if ! apt_update_safe; then
    $STD apt-get update || exit 1
  fi
  # Best-effort upgrade of the Venus packages when the official repository
  # supplied them; a missing package must not fail the update when the
  # Debian base set is what is installed.
  $STD apt-get install -y --only-upgrade \
    venus-os venus-dashboard venus-dbus-interface venus-mqtt-broker 2>/dev/null || true
  msg_ok "Updated ${APP}"

  msg_info "Restarting Service"
  if ! systemctl restart venus; then
    msg_error "Failed to restart ${APP} after update; check: journalctl -xeu venus"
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
echo -e "${INFO}${YW} Web GUI (inside the container): http://${IP}/ ${CL}"
echo -e "${INFO}${YW} This container runs the Venus OS services on Debian per the official Venus packages guide. Connect real Victron GX hardware (Cerbo/Cerbo-S/Ekrano) for live VE.Bus/CAN data.${CL}"
echo -e "${INFO}${YW} Configuration: /etc/venus/ (see frontend notes)${CL}"

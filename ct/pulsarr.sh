#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jamcalli/Pulsarr

APP="Pulsarr"
var_tags="${var_tags:-media;plex;arr}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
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

  if [[ ! -d /opt/pulsarr ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "pulsarr" "jamcalli/Pulsarr"; then
    msg_info "Stopping Service"
    systemctl stop pulsarr
    msg_ok "Stopped Service"

    create_backup /opt/pulsarr/data /opt/pulsarr/.env

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "pulsarr" "jamcalli/Pulsarr" "prebuild" "latest" "/opt/pulsarr" "pulsarr-*-linux-$(arch_resolve x64 arm64).zip"

    restore_backup

    msg_info "Configuring Pulsarr"
    mkdir -p /opt/pulsarr/data/db /opt/pulsarr/data/logs
    if [[ ! -f /opt/pulsarr/.env ]]; then
      cp /opt/pulsarr/.env.example /opt/pulsarr/.env
    fi
    chown -R pulsarr:pulsarr /opt/pulsarr/data
    chown root:pulsarr /opt/pulsarr/.env
    chmod 640 /opt/pulsarr/.env
    chmod +x /opt/pulsarr/start.sh
    if [[ -f /opt/pulsarr/bun ]]; then
      chmod +x /opt/pulsarr/bun
    fi
    msg_ok "Configured Pulsarr"

    msg_info "Starting Service"
    systemctl start pulsarr
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3003${CL}"

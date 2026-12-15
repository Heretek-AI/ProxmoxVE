#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://freenet.org

APP="Freenet"
var_tags="${var_tags:-network;p2p;decentralized}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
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

  if [[ ! -x /usr/local/bin/freenet ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "freenet" "freenet/freenet-core"; then
    # If the deploy fails (download or checksum error, corrupt archive,
    # partial install), the service must be left running on the existing
    # installation instead of staying stopped. freenet-deploy itself
    # verifies everything before touching /usr/local/bin and restores the
    # old binary on failure; this trap is the caller-side guarantee.
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start freenet 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop freenet || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/freenet-deploy "$CHECK_UPDATE_RELEASE" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Starting Service"
    systemctl start freenet || exit 1
    service_stopped=0
    trap - EXIT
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
echo -e "${INFO}${YW} Open the Freenet dashboard using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}:7509${CL}"
echo -e "${INFO}${YW} Node data and configuration (inside the container): /var/lib/freenet${CL}"

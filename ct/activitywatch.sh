#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ActivityWatch/activitywatch

APP="ActivityWatch"
var_tags="${var_tags:-monitoring;productivity;time-tracking}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_activitywatch_version="${var_activitywatch_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/activitywatch/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_activitywatch_version:-}" && "${var_activitywatch_version}" != "latest" ]]; then
    pinned="v${var_activitywatch_version#v}"
  fi

  if check_for_gh_release "activitywatch" "ActivityWatch/activitywatch" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # activitywatch-update downloads and verifies the release before stopping
    # the service for the app swap, and restarts it on failure.
    $STD /usr/local/bin/activitywatch-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start activitywatch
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:5600${CL}"
echo -e "${INFO}${YW} Point watchers on your devices at this server (ActivityWatch sync settings).${CL}"

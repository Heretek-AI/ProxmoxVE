#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/esnet/iperf

APP="iperf3"
var_tags="${var_tags:-network;bandwidth;performance}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_iperf3_version="${var_iperf3_version:-3.22.1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/iperf3 || ! -x /usr/local/bin/iperf3-build-install ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "iperf3" "esnet/iperf"; then
    msg_info "Stopping ${APP} Service"
    systemctl stop iperf3
    msg_ok "Stopped ${APP} Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # The build helper downloads the release tarball, verifies its SHA-256
    # and only then builds/installs it; on failure the previous binary is
    # left in place and the service is restarted below via the error path.
    if ! $STD /usr/local/bin/iperf3-build-install "${CHECK_UPDATE_RELEASE}"; then
      msg_error "Failed to update ${APP}; restarting service."
      systemctl start iperf3
      exit 1
    fi
    msg_ok "Updated ${APP}"

    msg_info "Starting ${APP} Service"
    systemctl start iperf3
    msg_ok "Started ${APP} Service"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} server setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} This container runs iperf3 in server mode on port 5201 (no web interface).${CL}"
echo -e "${INFO}${YW} From another host, run:${CL}"
echo -e "${TAB}iperf3 -c ${IP} -p 5201${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u iperf3 -f${CL}"

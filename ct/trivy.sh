#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/aquasecurity/trivy

APP="Trivy"
var_tags="${var_tags:-security;scanner;vulnerability}"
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

  if [[ ! -x /usr/local/bin/trivy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "trivy" "aquasecurity/trivy"; then
    msg_info "Stopping Trivy Server"
    systemctl stop trivy-server 2>/dev/null || true
    msg_ok "Stopped Trivy Server"

    msg_info "Updating ${APP} ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/trivy-update "$CHECK_UPDATE_RELEASE"
    msg_ok "Updated ${APP} ${CHECK_UPDATE_RELEASE}"

    if systemctl is-enabled trivy-server >/dev/null 2>&1; then
      msg_info "Starting Service"
      systemctl start trivy-server
      msg_ok "Started Service"
    fi
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Run 'trivy --help' inside the container to start scanning${CL}"
echo -e "${INFO}${YW} Vulnerability database cache: /var/cache/trivy${CL}"
echo -e "${INFO}${YW} Optional client/server mode: systemctl enable --now trivy-server${CL}"

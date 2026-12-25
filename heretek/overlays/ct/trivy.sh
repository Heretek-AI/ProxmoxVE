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

  # The "trivy-version" slug makes check_for_gh_release read
  # $HOME/.trivy-version. It must not read $HOME/.trivy: Trivy itself
  # owns that path as a directory ($HOME/.trivy/modules) and a regular
  # file there breaks every scan.
  if check_for_gh_release "trivy-version" "aquasecurity/trivy"; then
    # Restore the prior active state, not the enablement state: a unit
    # the operator started manually (but left disabled) must come back,
    # and an enabled-but-stopped unit must stay stopped.
    local was_active=0
    if systemctl is-active --quiet trivy-server 2>/dev/null; then
      was_active=1
    fi

    msg_info "Stopping Trivy Server"
    systemctl stop trivy-server 2>/dev/null || true
    msg_ok "Stopped Trivy Server"

    msg_info "Updating ${APP} ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/trivy-update "$CHECK_UPDATE_RELEASE"; then
      msg_error "Trivy update failed. Restarting the server with the previous binary."
      if [[ "$was_active" == "1" ]]; then
        systemctl start trivy-server 2>/dev/null || true
      fi
      exit 1
    fi
    msg_ok "Updated ${APP} ${CHECK_UPDATE_RELEASE}"

    if [[ "$was_active" == "1" ]]; then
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
echo -e "${INFO}${YW} CLI vulnerability database cache: ~/.cache/trivy (per-user); the optional trivy-server unit uses /var/cache/trivy${CL}"
echo -e "${INFO}${YW} Optional client/server mode: systemctl enable --now trivy-server${CL}"

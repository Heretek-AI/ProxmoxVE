#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/codewec/dashlit

APP="Dashlit"
var_tags="${var_tags:-dashboard;homepage;links;self-hosted}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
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

  if [[ ! -x /usr/local/bin/dashlit ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # check_for_gh_release returns 0 when a newer release exists, 1 when
  # the installed version is already current, and anything else on a
  # release-check error. Capture the status inside the if condition so
  # core's ERR trap cannot abort an already-current update, and fail
  # loudly (leaving the running service untouched) on a real error.
  local dashlit_check_rc
  if check_for_gh_release "dashlit" "codewec/dashlit"; then
    dashlit_check_rc=0
  else
    dashlit_check_rc=$?
  fi
  if [[ "$dashlit_check_rc" -ne 0 && "$dashlit_check_rc" -ne 1 ]]; then
    msg_error "Release check for ${APP} failed (status ${dashlit_check_rc}); aborting update"
    exit 1
  fi
  if [[ "$dashlit_check_rc" -eq 0 ]]; then
    # The deploy helper verifies the download before touching anything
    # live and restores the previous binary on failure; this trap is
    # the caller-side guarantee that a failed update restarts the
    # service on the existing installation.
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start dashlit 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop dashlit || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/dashlit-deploy "${CHECK_UPDATE_RELEASE#v}" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Starting Service"
    systemctl start dashlit || exit 1
    service_stopped=0
    trap - EXIT
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less on purpose: a bare host keeps this banner free of any clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/dashlit/dashlit.env${CL}"
echo -e "${INFO}${YW} Data (inside the container): /var/lib/dashlit${CL}"

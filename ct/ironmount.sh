#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zerobyte.app

APP="Ironmount"
var_tags="${var_tags:-backup;restic;zerobyte}"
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

  if [[ ! -f /opt/ironmount/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  if [[ ! -x /usr/local/bin/ironmount-update ]]; then
    msg_error "No ${APP} updater found at /usr/local/bin/ironmount-update; reinstall the container to restore it."
    exit
  fi

  local current_version
  current_version="$(cat /opt/ironmount/VERSION)"
  if [[ ! "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Cannot read the installed ${APP} version from /opt/ironmount/VERSION; refusing to update blind."
    exit
  fi

  local pinned=""
  if [[ -n "${var_ironmount_version:-}" && "${var_ironmount_version}" != "latest" ]]; then
    pinned="v${var_ironmount_version#v}"
  fi

  # Upstream repo was renamed nicotsx/ironmount -> nicotsx/zerobyte; GitHub
  # redirects the old name, so check_for_gh_release against the requested
  # slug keeps working and also follows the rename.
  if check_for_gh_release "ironmount" "nicotsx/ironmount" "${pinned}"; then
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start ironmount 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop ironmount || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/ironmount-update "${CHECK_UPDATE_RELEASE}" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Starting Service"
    systemctl start ironmount || exit 1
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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
_url_scheme="http"
echo -e "${TAB}${GATEWAY}${BGN}${_url_scheme}://${IP}:4096${CL}"
echo -e "${INFO}${YW} Application (inside the container): /opt/ironmount${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /opt/ironmount/.env${CL}"

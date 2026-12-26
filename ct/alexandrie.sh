#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Smaug6739/Alexandrie

APP="Alexandrie"
var_tags="${var_tags:-notes;markdown;wiki}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/alexandrie-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="alexandrie"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/alexandrie/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi
  if [[ ! -x /usr/local/bin/alexandrie-update ]]; then
    msg_error "No ${APP} updater found at /usr/local/bin/alexandrie-update; reinstall the container to restore it."
    exit
  fi

  local current_version
  current_version="$(cat /opt/alexandrie/VERSION)"
  if [[ ! "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Cannot read the installed ${APP} version from /opt/alexandrie/VERSION; refusing to update blind."
    exit
  fi

  if check_for_gh_release "alexandrie" "Smaug6739/Alexandrie"; then
    # If the deploy fails (download, build or probe error), the service
    # must be left running on the existing installation instead of
    # staying stopped. alexandrie-update itself keeps the old build in
    # place until the new one is verified on the interface port and
    # restores it on failure; this trap is the caller-side guarantee.
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start alexandrie 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop alexandrie || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/alexandrie-update "${CHECK_UPDATE_RELEASE}" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Starting Service"
    systemctl start alexandrie || exit 1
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
echo -e "${TAB}${GATEWAY}${BGN}${_url_scheme}://${IP}:8080${CL}"
echo -e "${INFO}${YW} Application (inside the container): /opt/alexandrie${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /opt/alexandrie/.env${CL}"

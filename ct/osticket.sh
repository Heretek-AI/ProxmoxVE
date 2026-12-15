#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/osticket/osticket

APP="osTicket"
var_tags="${var_tags:-helpdesk;ticketing;support}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/osticket-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="osticket"
var_install="${NSAPP}-install"
color
catch_errors

# Apache recovery for the update path: once we stop apache2, any failure
# must put it back. Core's on_exit ends with `exit`, so it must run last;
# prime $? with the captured code before calling it.
_ost_apache_stopped=0
ost_restart_apache_on_exit() {
  if [[ "$_ost_apache_stopped" == "1" ]]; then
    systemctl start apache2 >/dev/null 2>&1 || true
    _ost_apache_stopped=0
  fi
}
ost_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first, as
  # install/convex-install.sh's chained trap does.
  set +e
  ost_restart_apache_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/osticket ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "osticket" "osticket/osticket"; then
    if [[ ! -x /usr/local/bin/osticket-update ]]; then
      msg_error "Updater not found at /usr/local/bin/osticket-update"
      exit 1
    fi

    # The updater overlays the new release files (preserving
    # include/ost-config.php) and stamps ~/.osticket. It runs with Apache
    # stopped; the exit handler restarts Apache on any failure.
    trap 'ost_exit_handler' EXIT
    msg_info "Stopping Service"
    _ost_apache_stopped=1
    systemctl stop apache2
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/osticket-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start apache2
    _ost_apache_stopped=0
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
    msg_custom "⚠️" "${YW}" "Complete the database upgrade in your browser at http://${LOCAL_IP}/setup/ before using the helpdesk."
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Complete the installation wizard in your browser:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/setup/${CL}"
echo -e "${INFO}${YW} Database credentials are stored in /root/osticket.creds.${CL}"
echo -e "${INFO}${YW} After the wizard finishes, chmod 0644 /opt/osticket/include/ost-config.php and delete /opt/osticket/setup.${CL}"

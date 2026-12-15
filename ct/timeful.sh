#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/schej-it/timeful

APP="Timeful"
var_tags="${var_tags:-calendar;scheduling;polls;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/timeful-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="timeful"
var_install="${NSAPP}-install"
color
catch_errors

# Timeful update recovery for the /usr/bin/update path: once the updater
# stops timeful.service, any failure must put it back. The updater
# (installed by install/timeful-install.sh) downloads and verifies the
# new source BEFORE stopping anything and restarts the service on
# failure via its own EXIT trap; the handler below is the second line
# of defence if this script itself fails after the updater delegated
# the restart. Core's on_exit ends with exit, so it must run last;
# prime $? with the captured code before calling it.
_tm_service_stopped=0
tm_restart_service_on_exit() {
  if [[ "$_tm_service_stopped" == "1" ]]; then
    systemctl start timeful >/dev/null 2>&1 || true
    _tm_service_stopped=0
  fi
}
tm_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  tm_restart_service_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/timeful-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  trap 'tm_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped (cf. ct/humhub.sh).
  local was_active=0
  if systemctl is-active --quiet timeful; then
    was_active=1
  fi

  msg_info "Updating ${APP}"
  # The updater stops timeful.service itself once the replacement
  # source is verified; arm the recovery trap now so a failure after
  # that stop (here or in the updater) brings the service back.
  _tm_service_stopped=1
  $STD /usr/local/bin/timeful-update
  msg_ok "Updated ${APP}"

  if [[ "${was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start timeful
    _tm_service_stopped=0
    msg_ok "Started Service"
  fi
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up the Timeful MongoDB volume and /opt/timeful/server/.env before updating; see the install notes in the Timeful catalogue entry."
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3002${CL}"
echo -e "${INFO}${YW} Google Calendar/OAuth credentials and the generated secrets live in /opt/timeful/server/.env (mode 600).${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/freescout-help-desk/freescout

APP="FreeScout"
var_tags="${var_tags:-helpdesk;ticketing;shared-inbox}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/freescout-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="freescout"
var_install="${NSAPP}-install"
color
catch_errors

# Service recovery for the update path: once we stop nginx/php-fpm, any
# failure must put them back. Core's on_exit ends with `exit`, so it must
# run last; prime $? with the captured code before calling it.
_fs_services_stopped=0
fs_restart_services_on_exit() {
  if [[ "$_fs_services_stopped" == "1" ]]; then
    systemctl start nginx php8.4-fpm >/dev/null 2>&1 || true
    _fs_services_stopped=0
  fi
}
fs_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first, as
  # install/convex-install.sh's chained trap does.
  set +e
  fs_restart_services_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/freescout/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "freescout" "freescout-help-desk/freescout"; then
    if [[ ! -x /usr/local/bin/freescout-update ]]; then
      msg_error "Updater not found at /usr/local/bin/freescout-update"
      exit 1
    fi

    # The updater overlays the new release files (preserving .env) and
    # stamps ~/.freescout. It runs with nginx/php-fpm stopped; the exit
    # handler restarts them on any failure.
    trap 'fs_exit_handler' EXIT
    msg_info "Stopping Service"
    _fs_services_stopped=1
    systemctl stop nginx php8.4-fpm
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/freescout-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Running Migrations"
    (
      cd /opt/freescout
      $STD php artisan migrate --force --no-interaction
      $STD php artisan freescout:clear-cache
    )
    # Artisan ran as root above; hand any files it created back to www-data.
    chown -R www-data:www-data /opt/freescout
    msg_ok "Ran Migrations"

    msg_info "Starting Service"
    systemctl start nginx php8.4-fpm
    _fs_services_stopped=0
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
    msg_custom "⚠️" "${YW}" "Verify PHP extensions with 'php /opt/freescout/artisan freescout:check-requirements' if anything behaves unexpectedly."
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Create the first admin account inside the container, then sign in:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/${CL}"
echo -e "${INFO}${YW} Admin command: cd /opt/freescout && php artisan freescout:create-user${CL}"
echo -e "${INFO}${YW} Database credentials are stored in /root/freescout.creds.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/joinloops/loops-server

APP="Loops"
var_tags="${var_tags:-social-network;video;activitypub}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/loops-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="loops"
var_install="${NSAPP}-install"
color
catch_errors

# Service recovery for the update path: loops-update stops php-fpm,
# nginx and the Horizon supervisor program only after the target tag is
# verified upstream, and restarts them on failure via its own EXIT trap.
# This handler is the second line of defence if this script itself fails
# after the updater delegated the restart. Core's on_exit ends with
# `exit`, so it must run last; prime $? with the captured code before
# calling it (cf. ct/humhub.sh).
_loops_update_attempted=0
loops_restart_services_on_exit() {
  if [[ "$_loops_update_attempted" == "1" ]]; then
    systemctl start nginx supervisor >/dev/null 2>&1 || true
    systemctl start "php$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)-fpm" >/dev/null 2>&1 || true
    supervisorctl restart loops-horizon >/dev/null 2>&1 || true
    _loops_update_attempted=0
  fi
}
loops_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first, as
  # install/osticket-install.sh's chained trap does.
  set +e
  loops_restart_services_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /var/www/loops ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "loops" "joinloops/loops-server"; then
    if [[ ! -x /usr/local/bin/loops-update ]]; then
      msg_error "Updater not found at /usr/local/bin/loops-update"
      exit 1
    fi

    # The updater verifies the release tag upstream before stopping
    # anything, backs up .env outside the tree, reapplies the
    # local-storage patch after checkout, and restarts the services on
    # failure. The exit handler below is the second line of defence.
    trap 'loops_exit_handler' EXIT
    _loops_update_attempted=1
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/loops-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"
    _loops_update_attempted=0
    msg_ok "Updated successfully!"
    msg_custom "⚠️" "${YW}" "Back up /var/www/loops/.env, storage/ and the database before updating across versions; see the upstream updates guide in INSTALLATION.md."
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/${CL}"
echo -e "${INFO}${YW} Create the first administrator inside the container: runuser -u www-data -- php artisan create-admin-account (from /var/www/loops).${CL}"

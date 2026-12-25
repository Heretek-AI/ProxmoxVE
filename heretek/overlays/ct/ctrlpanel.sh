#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Ctrlpanel-gg/panel

APP="CtrlPanel"
var_tags="${var_tags:-billing;pterodactyl;hosting}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/ctrlpanel-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="ctrlpanel"
var_install="${NSAPP}-install"
color
catch_errors

# Service recovery for the update path: ctrlpanel-update stops
# php-fpm, nginx and the queue worker only after the target tag is
# verified upstream, and restarts them on failure via its own EXIT
# trap. This handler is the second line of defence if this script
# itself fails after the updater delegated the restart. Core's
# on_exit ends with `exit`, so it must run last; prime $? with the
# captured code before calling it (cf. ct/cron-job.sh).
_ctrlpanel_update_attempted=0
ctrlpanel_restart_services_on_exit() {
  if [[ "$_ctrlpanel_update_attempted" == "1" ]]; then
    systemctl start nginx ctrlpanel cron >/dev/null 2>&1 || true
    systemctl start "php$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)-fpm" >/dev/null 2>&1 || true
    _ctrlpanel_update_attempted=0
  fi
}
ctrlpanel_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the
  # nonzero subshell below before on_exit runs; disable it first,
  # as install/osticket-install.sh's chained trap does.
  set +e
  ctrlpanel_restart_services_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /var/www/ctrlpanel ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "ctrlpanel" "Ctrlpanel-gg/panel"; then
    if [[ ! -x /usr/local/bin/ctrlpanel-update ]]; then
      msg_error "Updater not found at /usr/local/bin/ctrlpanel-update"
      exit 1
    fi

    # The updater verifies the release tag upstream before stopping
    # anything, backs up .env outside the tree, applies upstream's
    # maintenance-mode update sequence (composer install, migrate
    # --seed --force, cache clears) and restarts the services on
    # failure. The exit handler above is the second line of defence.
    trap 'ctrlpanel_exit_handler' EXIT
    _ctrlpanel_update_attempted=1
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/ctrlpanel-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"
    _ctrlpanel_update_attempted=0
    msg_ok "Updated successfully!"
    msg_custom "⚠️" "${YW}" "Back up /var/www/ctrlpanel/.env, storage/ and the database before updating; see the CtrlPanel catalogue entry."
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
if [[ "${IP}" == "dhcp" ]]; then
  echo -e "${TAB}${GATEWAY}http://${IP}:80/installer/${CL} (replace dhcp with the container IP - run 'ip a' inside the container)"
else
  echo -e "${TAB}${GATEWAY}http://${IP}:80/installer/${CL}"
fi
echo -e "${INFO}${YW} CtrlPanel needs an external Pterodactyl Panel: complete the web installer with your Pterodactyl URL + API keys.${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u ctrlpanel -f${CL}"

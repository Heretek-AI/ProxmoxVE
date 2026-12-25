#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pschlan/cron-job.org

APP="Cron Job"
var_tags="${var_tags:-scheduling;automation;monitoring}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/cron-job-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="cron-job"
var_install="${NSAPP}-install"
color
catch_errors

# Service recovery for the update path: cron-job-update stops chronos,
# php-fpm and nginx only after the new commit is fetched, built and
# verified in staging, and restarts them on failure via its own EXIT
# trap. This handler is the second line of defence if this script
# itself fails after the updater delegated the restart. Core's on_exit
# ends with exit, so it must run last; prime $? with the captured code
# before calling it (cf. ct/humhub.sh).
_cjo_update_attempted=0
cjo_restart_services_on_exit() {
  if [[ "$_cjo_update_attempted" == "1" ]]; then
    systemctl start chronos >/dev/null 2>&1 || true
    systemctl start nginx >/dev/null 2>&1 || true
    systemctl start "php$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)-fpm" >/dev/null 2>&1 || true
    _cjo_update_attempted=0
  fi
}
cjo_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  cjo_restart_services_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/cron-job.org/source ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/cron-job-update ]]; then
    msg_error "Updater not found at /usr/local/bin/cron-job-update"
    exit 1
  fi

  trap 'cjo_exit_handler' EXIT
  _cjo_update_attempted=1
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/cron-job-update; then
    msg_error "Update failed for ${APP}; check journalctl -u chronos -u nginx."
    exit 1
  fi
  _cjo_update_attempted=0
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} Seeded admin login (generated password, mode 600): /root/cron-job-credentials${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u chronos -f${CL}"

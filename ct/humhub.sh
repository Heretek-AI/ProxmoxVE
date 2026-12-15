#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/humhub/humhub

APP="HumHub"
var_tags="${var_tags:-social-network;collaboration;community}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/humhub-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="humhub"
var_install="${NSAPP}-install"
color
catch_errors

# Apache recovery for the update path: once we stop apache2, any failure
# must put it back. Core's on_exit ends with `exit`, so it must run last;
# prime $? with the captured code before calling it.
_hum_apache_stopped=0
hum_restart_apache_on_exit() {
  if [[ "$_hum_apache_stopped" == "1" ]]; then
    systemctl start apache2 >/dev/null 2>&1 || true
    _hum_apache_stopped=0
  fi
}
hum_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first, as
  # install/osticket-install.sh's chained trap does.
  set +e
  hum_restart_apache_on_exit
  (exit "$ec")
  on_exit
}

# Apache recovery for the update path: humhub-update stops apache2 only
# after the download is verified and staged, and restarts it on failure
# via its own EXIT trap. Record the pre-update state so an
# intentionally stopped service stays stopped (cf. ct/albyhub.sh).
function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /var/www/humhub ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "humhub" "humhub/humhub"; then
    if [[ ! -x /usr/local/bin/humhub-update ]]; then
      msg_error "Updater not found at /usr/local/bin/humhub-update"
      exit 1
    fi

    # The updater downloads and verifies the release before stopping
    # Apache for the tree swap, and restarts Apache on failure. The
    # exit handler below is the second line of defence if this script
    # itself fails after the updater delegated the restart.
    trap 'hum_exit_handler' EXIT
    local was_active=0
    if systemctl is-active --quiet apache2; then
      was_active=1
    fi
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/humhub-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    if [[ "${was_active}" -eq 1 ]]; then
      msg_info "Starting Service"
      systemctl start apache2
      _hum_apache_stopped=0
      msg_ok "Started Service"
    fi
    msg_ok "Updated successfully!"
    msg_custom "⚠️" "${YW}" "Back up the database and /var/www/humhub before updating; see the upstream updating guide."
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Finish the installation wizard in your browser:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}/${CL}"
echo -e "${INFO}${YW} Database credentials are stored in /root/humhub-db-credentials.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/tmoroney/auto-subs

APP="AutoSubs"
var_tags="${var_tags:-ai;subtitles;transcription;desktop}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_autosubs_version="${var_autosubs_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/autosubs-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="autosubs"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/autosubs-deploy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Resolve through GitHub releases when no version is pinned. The
  # pinned install version (var_autosubs_version) is passed to
  # check_for_gh_release the same way other scripts pin a release;
  # with no pin the newest upstream release wins.
  local pinned=""
  if [[ -n "${var_autosubs_version:-}" && "${var_autosubs_version}" != "latest" ]]; then
    pinned="v${var_autosubs_version#v}"
  fi

  if check_for_gh_release "autosubs" "tmoroney/auto-subs" "${pinned}"; then
    # autosubs-deploy downloads and verifies the release before
    # touching the running payload, keeps the previous payload and
    # state files, and restores both (restarting the service on the old
    # payload) if anything after the swap fails. Preserve availability
    # here too: if the deploy reports failure, restart the service with
    # the existing installation instead of leaving it stopped.
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start autosubs 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop autosubs || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/autosubs-deploy "$CHECK_UPDATE_RELEASE" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    msg_info "Starting Service"
    systemctl start autosubs || exit 1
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

AUTOSUBS_BANNER_SCHEME="http"
msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${AUTOSUBS_BANNER_SCHEME}://${IP}:18047${CL}"
echo -e "${INFO}${YW} Web service state page: ${AUTOSUBS_BANNER_SCHEME}://${IP}:18047/status.json (health: /healthz)${CL}"
echo -e "${INFO}${YW} Upstream payload (inside the container): /opt/autosubs${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/autosubs/web.json${CL}"

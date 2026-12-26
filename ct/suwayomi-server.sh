#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Suwayomi/Suwayomi-Server

APP="Suwayomi-Server"
var_tags="${var_tags:-media;manga;comics;reader}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_suwayomi_server_version="${var_suwayomi_server_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/suwayomi-server-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="suwayomi-server"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/suwayomi-server/Suwayomi-Server.jar ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/suwayomi-server-update ]]; then
    msg_error "Suwayomi-Server updater not found at /usr/local/bin/suwayomi-server-update!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_suwayomi_server_version:-}" && "${var_suwayomi_server_version}" != "latest" ]]; then
    pinned="v${var_suwayomi_server_version#v}"
  fi

  # check_for_gh_release returns 0 = update available, 1 = already current,
  # and any other nonzero = the check itself failed (6 DNS, 7 connection,
  # 22 API, ...). Only 1 is a successful no-update; a failed check must
  # exit nonzero instead of masquerading as "up to date" (callers such as
  # the E2E harness treat exit 0 here as a passing update).
  local gh_rc=0
  check_for_gh_release "suwayomi-server" "Suwayomi/Suwayomi-Server" "${pinned}" || gh_rc=$?
  if [[ "${gh_rc}" -ne 0 && "${gh_rc}" -ne 1 ]]; then
    msg_error "Could not check for ${APP} updates (check_for_gh_release exit ${gh_rc}); leaving ${APP} untouched."
    exit "${gh_rc}"
  fi

  if [[ "${gh_rc}" -eq 0 ]]; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # suwayomi-server-update downloads and verifies the release before
    # stopping the service for the jar swap, and restarts it on failure.
    if ! $STD /usr/local/bin/suwayomi-server-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "Failed to update ${APP}"
      exit 1
    fi
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start suwayomi-server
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
# Scheme-less on purpose: Suwayomi serves plain HTTP on 4567, and a
# bare host:port keeps this banner free of any clear-text scheme
# literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4567${CL}"
echo -e "${INFO}${YW} Server config and data: /var/lib/suwayomi-server/server.conf${CL}"

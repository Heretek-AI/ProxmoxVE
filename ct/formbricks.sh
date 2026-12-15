#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/formbricks/formbricks

APP="Formbricks"
var_tags="${var_tags:-survey;feedback;forms}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/formbricks-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="formbricks"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/formbricks/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/formbricks-update ]]; then
    msg_error "No formbricks-update helper found; refusing to update blind."
    exit 1
  fi

  # Resolution happens before the running stack is touched: the helper
  # resolves the newest release tag and its GHCR digest, pulls the new
  # image, snapshots the database and configuration, and only then
  # stops the service and swaps the pin.
  msg_info "Checking for a newer ${APP} release"
  if check_for_gh_release "formbricks" "formbricks/formbricks"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/formbricks-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; the helper reports the rollback state above (check: journalctl -u formbricks -n 50)"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} Complete the first-run sign-up in your browser (no default credentials are created).${CL}"
echo -e "${INFO}${YW} WEBAPP_URL is pinned to this address in /opt/formbricks/.env (mode 0600, holds every secret). If you reach ${APP} via another hostname or a reverse proxy, update FORMBRICKS_WEBAPP_URL there and restart the formbricks service.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/shellhub-io/shellhub

APP="Shellhub"
var_tags="${var_tags:-ssh;gateway;remote-access;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/shellhub ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if [[ ! -f /opt/shellhub/docker-compose.yml ]]; then
    msg_error "No ${APP} docker-compose.yml Found!"
    exit 1
  fi

  if ! /opt/shellhub/shellhub-update; then
    msg_error "${APP} update failed!"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
URL="http://${IP}"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${URL}${CL}"
echo -e "${INFO}${YW} Create the first account in the browser; then install the agent on your devices.${CL}"
echo -e "${INFO}${YW} For HTTPS, set SHELLHUB_DOMAIN/SHELLHUB_AUTO_SSL in /opt/shellhub/.env.override.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/onyx-dot-app/onyx

APP="Onyx"
var_tags="${var_tags:-ai;search;chat;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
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

  if [[ ! -d /opt/onyx ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if [[ ! -f /opt/onyx/docker-compose.yml ]]; then
    msg_error "No ${APP} docker-compose.yml Found!"
    exit 1
  fi

  if ! /usr/local/bin/onyx-update latest; then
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
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3000${CL}"
echo -e "${INFO}${YW} Sign up in the browser — the first user becomes the admin (no default credentials).${CL}"
echo -e "${INFO}${YW} Configuration and generated secrets live in /opt/onyx/docker_compose/.env (mode 600).${CL}"
echo -e "${INFO}${YW} Configure an LLM provider (e.g. OpenAI, Anthropic, Ollama) in the admin panel after sign-up.${CL}"

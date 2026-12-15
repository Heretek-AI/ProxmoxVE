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

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no string literal is repeated per line. Onyx serves plain HTTP
# on 3000 as the trusted-LAN default, so the address is printed
# scheme-less.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s%s:3000%s\n%s%s Sign up in the browser — the first user becomes the admin (no default credentials).%s\n%s%s Configuration and generated secrets live in /opt/onyx/docker_compose/.env (mode 600).%s\n%s%s Configure an LLM provider (e.g. OpenAI, Anthropic, Ollama) in the admin panel after sign-up.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

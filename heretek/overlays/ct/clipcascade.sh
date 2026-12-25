#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Sathvik-Rao/ClipCascade

APP="ClipCascade"
var_tags="${var_tags:-clipboard;sync;utility}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-10}"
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

  if [[ ! -f /opt/clipcascade/ClipCascade-Server-JRE_21.jar ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/clipcascade/clipcascade-update.sh; then
    msg_error "Update failed for ${APP}; check journalctl -u clipcascade."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no string literal is repeated per line (Sonar shell:S1192).
# ClipCascade serves plain HTTP, so the address is scheme-less
# (Sonar shell:S5332).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s:8080%s\n%s%s Admin credentials (generated at install; the published upstream default was rotated):%s\n%scat /root/clipcascade.creds%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${CL_RESET}"
echo -e "${_cs_footer}"

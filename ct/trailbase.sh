#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://trailbase.io

APP="TrailBase"
var_tags="${var_tags:-database;backend;trailbase}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_admin_email="${var_admin_email:-}"
export VAR_ADMIN_PASSWORD="${VAR_ADMIN_PASSWORD:-}"
export var_public_url="${var_public_url:-}"
export var_trailbase_version="${var_trailbase_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/trailbase/trail ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=
  if [[ -n "${var_trailbase_version:-}" && "${var_trailbase_version}" != "latest" ]]; then
    pinned="v${var_trailbase_version#v}"
  fi

  msg_info "Updating ${APP}"
  if ! /usr/local/bin/trailbase-update "${pinned:-latest}"; then
    msg_error "Update failed for ${APP}; check journalctl -u trailbase."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

# Footer lines are built with printf -v (colour vars as %s args) and the
# repeated reset hoisted into CL_RESET, so no empty string literal is
# repeated per line. Addresses are printed scheme-less: TrailBase serves
# plain HTTP on 4000 behind whatever TLS proxy the operator chooses.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s:4000%s' "${TAB}" "${GATEWAY}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_admin '%s%s Admin UI:      %s:4000/_/admin/%s' "${INFO}" "${YW}" "${IP}" "${CL_RESET}"
echo -e "${_cs_admin}"
printf -v _cs_data '%s%s Data (depot):  /var/lib/trailbase/traildepot%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_data}"
printf -v _cs_pwfile '%s%s If the admin password was generated at install time, retrieve it with: cat /opt/trailbase/admin-password.txt%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_pwfile}"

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
export var_admin_password="${var_admin_password:-}"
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

  local pinned=""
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

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${IP}:4000${CL}"
echo -e "${INFO}${YW} Admin UI:      ${IP}:4000/_/admin/${CL}"
echo -e "${INFO}${YW} Data (depot):  /var/lib/trailbase/traildepot${CL}"
echo -e "${INFO}${YW} If the admin password was generated at install time, retrieve it with: cat /opt/trailbase/admin-password.txt${CL}"

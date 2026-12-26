#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/matrix-construct/tuwunel

APP="Tuwunel"
var_tags="${var_tags:-matrix;chat;federation}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Public Matrix server_name (e.g. matrix.example.com). Recorded in the
# database on first start and cannot be changed afterwards. Only
# exported variables reach the install script through lxc-attach, so
# empty seeds the placeholder tuwunel.local in the installer; set
# var_server_name before creating the container for real federation.
TUWUNEL_EMPTY=""
export var_server_name="${var_server_name:-$TUWUNEL_EMPTY}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/tuwunel/tuwunel ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Re-downloads the latest release, verifies it against the release
  # SHA256SUMS, and replaces the binary. Config and data are untouched.
  msg_info "Updating ${APP}"
  if [[ -x /usr/local/bin/tuwunel-update ]]; then
    $STD /usr/local/bin/tuwunel-update
  else
    msg_error "Updater not found at /usr/local/bin/tuwunel-update"
    exit 1
  fi
  msg_ok "Updated ${APP} (verify with: /opt/tuwunel/tuwunel --version)"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following address:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8008${CL}"
echo -e "${INFO}${YW} Config: /etc/tuwunel/tuwunel.toml (server_name cannot be changed after first start)${CL}"
echo -e "${INFO}${YW} Federation needs a public hostname on port 8448 or /.well-known/matrix/server delegation - see the Tuwunel docs.${CL}"

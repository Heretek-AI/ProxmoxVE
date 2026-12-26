#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://surrealdb.com

APP="SurrealDB"
var_tags="${var_tags:-database;sql;nosql}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Upstream still carries a disabled native surrealdb record under
# this slug (is_disabled in their script database), and core's
# runtime_script_status_guard keys purely on the slug, so it would
# abort this Heretek installer -- a distinct native binary-service
# implementation -- before anything runs. Bypass that guard by
# default via core's var_ignore_disable override; an operator-passed
# value still wins.
var_ignore_disable="${var_ignore_disable:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/surrealdb/surreal ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Downloads the latest release and verifies it against the SHA-256
  # digest published with the GitHub release BEFORE stopping the
  # service, then swaps the binary and restarts. Config, credentials
  # and data are untouched.
  msg_info "Updating ${APP}"
  if [[ -x /usr/local/bin/surrealdb-update ]]; then
    $STD /usr/local/bin/surrealdb-update
  else
    msg_error "Updater not found at /usr/local/bin/surrealdb-update"
    exit 1
  fi
  msg_ok "Updated ${APP} (verify with: /opt/surrealdb/surreal version)"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} HTTP/SQL/WebSocket API (no local web UI; / redirects to the hosted Surrealist):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8000${CL}"
echo -e "${INFO}${YW} Root credentials (generated at install, mode 600): /etc/surrealdb/surrealdb.env${CL}"
echo -e "${INFO}${YW} Data: /var/lib/surrealdb/data${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lfnovo/open-notebook

APP="Open Notebook"
var_tags="${var_tags:-ai;notes;research}"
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

  if [[ ! -d /opt/open-notebook ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "open-notebook" "lfnovo/open-notebook"; then
    # Updater installed by install/open-notebook-install.sh. It preserves
    # /opt/open-notebook/.env and /opt/open-notebook/data, rebuilds the
    # Python venv + Next.js frontend from the new release, restarts the
    # services and rolls back the code (not SurrealDB data) on failure.
    msg_info "Updating ${APP}"
    if ! /opt/open-notebook/open-notebook-update-src; then
      msg_error "Update failed for ${APP}; check journalctl -u open-notebook -u open-notebook-api -u open-notebook-worker."
      exit 1
    fi
    msg_ok "Updated ${APP} successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}:8502${CL}"
echo -e "${INFO}${YW} REST API: http://${IP}:5055/docs (SurrealDB on 127.0.0.1:8000 only — never published).${CL}"
echo -e "${INFO}${YW} Connect an AI provider under Manage > Models, then set default Language + Embedding models.${CL}"

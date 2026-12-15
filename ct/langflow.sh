#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/langflow-ai/langflow

APP="Langflow"
var_tags="${var_tags:-ai;llm;workflow}"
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

  if [[ ! -x /opt/langflow/.venv/bin/langflow ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/langflow-update ]]; then
    msg_error "Langflow updater not found at /usr/local/bin/langflow-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # langflow-update upgrades the PyPI langflow package inside the existing
  # venv (uv pip install --upgrade), preserving the env file (which holds
  # LANGFLOW_SUPERUSER_PASSWORD and LANGFLOW_SECRET_KEY) and the data under
  # /var/lib/langflow, then restarts the service.
  $STD /usr/local/bin/langflow-update latest
  msg_ok "Updated ${APP}"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:7860${CL}"
echo -e "${INFO}${YW} Sign in as 'langflow' with the superuser password generated at install time (read it from /etc/langflow/langflow.env inside the container).${CL}"
echo -e "${INFO}${YW} Configure model-provider API keys in the Langflow UI (Settings > Variables) or in /etc/langflow/langflow.env, then restart with 'systemctl restart langflow'.${CL}"

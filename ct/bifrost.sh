#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/maximhq/bifrost

APP="Bifrost"
var_tags="${var_tags:-ai;llm;gateway}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/bifrost/bifrost-http ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/bifrost-update ]]; then
    msg_error "Bifrost updater not found at /usr/local/bin/bifrost-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # bifrost-update downloads the official Maxim release binary
  # (bifrost/vX.Y.Z/linux/<arch>/bifrost-http from downloads.getmaxim.ai,
  # the same source the upstream npx/Docker installers use), verifies its
  # SHA-256 against the published .sha256 sidecar, swaps it into
  # /opt/bifrost/bifrost-http and restarts the service. The config and
  # provider keys in /etc/bifrost/bifrost.env plus the SQLite databases
  # (config.db, logs.db) under /var/lib/bifrost are not touched by the swap.
  $STD /usr/local/bin/bifrost-update latest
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} First run: open the dashboard, create the first admin account (you will need the BIFROST_SETUP_TOKEN generated at install time — read it from /etc/bifrost/bifrost.env inside the container), then add your provider API keys in the web UI — there are no default credentials.${CL}"
echo -e "${INFO}${YW} Provider keys are read from environment variables named in /var/lib/bifrost/config.json (env.OPENAI_API_KEY, env.ANTHROPIC_API_KEY and friends); set them in /etc/bifrost/bifrost.env and restart with 'systemctl restart bifrost'.${CL}"

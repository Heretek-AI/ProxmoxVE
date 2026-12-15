#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://woodpecker-ci.org/

APP="Woodpecker CI"
var_tags="${var_tags:-ci;woodpecker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Forge OAuth configuration (Forgejo/Gitea driver is always enabled in the
# installer; the server refuses to start without a forge). Set
# var_woodpecker_host to the public URL for webhooks/OAuth callbacks
# (e.g. https://ci.example.com) and var_woodpecker_forge_* to real values.
export var_woodpecker_host="${var_woodpecker_host:-}"
export var_woodpecker_forge_url="${var_woodpecker_forge_url:-}"
export var_woodpecker_forge_client="${var_woodpecker_forge_client:-}"
export var_woodpecker_forge_secret="${var_woodpecker_forge_secret:-}"
export var_woodpecker_open="${var_woodpecker_open:-false}"
export var_woodpecker_admin="${var_woodpecker_admin:-}"
export var_woodpecker_agent_secret="${var_woodpecker_agent_secret:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/woodpecker-server || ! -x /usr/local/bin/woodpecker-agent ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  if [[ -x /usr/local/bin/woodpecker-update ]]; then
    if ! /usr/local/bin/woodpecker-update; then
      msg_error "Update failed for ${APP}; check journalctl -u woodpecker-server -u woodpecker-agent."
      exit 1
    fi
  else
    msg_error "No ${APP} updater found; reinstall the container to update."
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
echo -e "${TAB}${GATEWAY}http://${IP}:8000${CL}"
echo -e "${INFO}${YW} Registration is closed by default: set WOODPECKER_ADMIN in /etc/woodpecker/woodpecker-server.env to your forge login (or pass var_woodpecker_admin) and restart woodpecker-server so the first login is accepted. Set real forge OAuth values before running pipelines. The local agent uses the Docker backend.${CL}"

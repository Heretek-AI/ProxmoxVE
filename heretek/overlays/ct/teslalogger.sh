#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bassmaster187/TeslaLogger

APP="TeslaLogger"
var_tags="${var_tags:-tesla;vehicle;logging;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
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

  if [[ ! -f /opt/teslalogger/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /opt/teslalogger/teslalogger-update ]]; then
    msg_error "TeslaLogger updater not found at /opt/teslalogger/teslalogger-update!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # Maintained upstream pins (commit-pinned URLs + SHA-256), passed to
  # the helper so EXISTING installations use the current pins from
  # this fetched script instead of only the hashes embedded when
  # they were installed. The helper keeps its own copies as defaults
  # for direct invocation. Commit-pinned (not the moving NET8 branch)
  # so upstream advancing the branch cannot break hash verification.
  local TESLALOGGER_COMPOSE_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/02e20499f2ff245c1d5241b24156ab29001e6259/docker-compose.yml"
  local TESLALOGGER_COMPOSE_SHA256="c9555ba59051ec6a41c6a8adc64a030c1b7e1beb619b352e67224f863504cc26"
  local TESLALOGGER_ENV_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/02e20499f2ff245c1d5241b24156ab29001e6259/.env"
  local TESLALOGGER_ENV_SHA256="cf55258a79a449c86a0f4fd1e958ed609621e83b49e8e133b239537d5802599b"
  # teslalogger-update downloads the pinned docker-compose.yml and
  # .env, verifies them against the pinned SHA-256 hashes, and only then
  # pulls the new images. The live compose file and the operator's .env
  # are replaced only after verification and a successful pull; on any
  # failure after the swap the previously working stack (with its
  # pre-pull images pinned by ID) is restarted (see the updater).
  $STD env \
    TESLALOGGER_COMPOSE_URL="${TESLALOGGER_COMPOSE_URL}" \
    TESLALOGGER_COMPOSE_SHA256="${TESLALOGGER_COMPOSE_SHA256}" \
    TESLALOGGER_ENV_URL="${TESLALOGGER_ENV_URL}" \
    TESLALOGGER_ENV_SHA256="${TESLALOGGER_ENV_SHA256}" \
    /opt/teslalogger/teslalogger-update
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8888/admin/${CL}"
echo -e "${INFO}${YW} Grafana: ${IP}:3000 (admin / teslalogger — change the password after first login)${CL}"
echo -e "${INFO}${YW} First run can take several minutes to initialise the database; enter your Tesla credentials under Settings / MyTesla Credentials.${CL}"

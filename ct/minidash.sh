#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/community-scripts/ProxmoxVE/discussions/13765

APP="MiniDash"
var_tags="${var_tags:-dashboard;unifi;monitoring;network}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/minidash-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="minidash"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/minidash/index.php ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/minidash-update ]]; then
    msg_error "MiniDash updater not found at /usr/local/bin/minidash-update; reinstall the container to restore it."
    exit 1
  fi

  # No upstream release exists to check against (the issue upstream
  # #1370 supplies no source repository), so minidash-update refreshes
  # the installed files in place from their local copies, restarts the
  # service, and gates on a loopback HTTP probe. The live SQLite
  # database and its config are never touched. A failed probe leaves
  # the previously working files in place.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/minidash-update; then
    msg_error "${APP} update failed; check: journalctl -u minidash -n 50"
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Data (SQLite) lives in /var/lib/minidash/minidash.sqlite; connection settings are edited in the web UI."

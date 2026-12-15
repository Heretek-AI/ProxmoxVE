#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://unopim.com

APP="UnoPim"
var_tags="${var_tags:-pim;catalog;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Defaults empty on purpose: the install script falls back to its pinned
# release, and an empty var_unopim_version inside the container means
# "latest" to update_script — a pinned default here would be re-exported
# every time /usr/bin/update re-sources this script and updates would
# never move past the pin.
export var_unopim_version="${var_unopim_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/unopim-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="unopim"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/unopim/docker-compose.yml || ! -x /usr/local/bin/unopim-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # unopim-update resolves the newest UnoPim 3.x release (or the pinned
  # var_unopim_version when the operator sets one), moves only the
  # version/digest pins in /opt/unopim/.env, pulls the new app/queue
  # images, snapshots the database and storage, restarts the stack
  # (the app entrypoint runs migrations on start) and verifies the
  # Laravel health endpoint. The generated secrets in .env, the
  # PostgreSQL/Redis/Elasticsearch data and the storage volume are
  # never rewritten by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/unopim-update "${var_unopim_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u unopim -n 50 and docker compose -f /opt/unopim/docker-compose.yml logs. Back up /opt/unopim/backups before retrying an upgrade that reached the database step."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}/admin${CL}"
echo -e "${INFO}${YW} Log in as admin@example.com; the generated password is in /root/unopim.creds inside the container.${CL}"

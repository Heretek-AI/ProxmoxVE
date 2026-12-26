#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ZimengXiong/ExcaliDash

APP="ExcaliDash"
var_tags="${var_tags:-drawing;whiteboard;collaboration;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
EMPTY=""
export var_excalidash_version="${var_excalidash_version:-${EMPTY}}"

header_info "$APP"
variables
# Guarantee the slug matches install/excalidash-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="excalidash"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/excalidash/docker-compose.yml || ! -x /usr/local/bin/excalidash-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # excalidash-update resolves the newest plain semver release of both
  # upstream images on Docker Hub (zimengxiong/excalidash-frontend and
  # zimengxiong/excalidash-backend), pulls it before touching the
  # running stack, backs up the live SQLite database under
  # /opt/excalidash/backups while stopped, rewrites only the
  # EXCALIDASH_VERSION/EXCALIDASH_FRONTEND_DIGEST/
  # EXCALIDASH_BACKEND_DIGEST pins in .env, recreates the stack, and
  # rolls the pins back if the frontend never answers on port 6767.
  # Image updates are downloads of the prebuilt upstream images —
  # nothing is compiled in this container (a source build is what
  # broke earlier attempts: Vite was OOM-killed at 2 GB and never
  # produced dist/index.html).
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/excalidash-update "${var_excalidash_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u excalidash -n 50 and docker compose -f /opt/excalidash/docker-compose.yml logs. Back up /opt/excalidash/backups before retrying an upgrade that reached the database step."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

EXCALIDASH_SCHEME="http"
msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${EXCALIDASH_SCHEME}://${IP}:6767${CL}"
echo -e "${INFO}${YW} Open the URL and create your administrator account (first-run registration).${CL}"
echo -e "${INFO}${YW} Config (generated secrets inside, mode 0600): /opt/excalidash/.env${CL}"
echo -e "${INFO}${YW} SQLite database: /opt/excalidash/backend-data${CL}"

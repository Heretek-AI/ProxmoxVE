#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ellite/scrob | https://scrob.app/

APP="Scrob"
var_tags="${var_tags:-media;tracking;jellyfin;plex}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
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

  if [[ ! -d /opt/scrob/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Checking for Updates"
  cd /opt/scrob || exit
  CURRENT_COMMIT=$(git rev-parse HEAD)
  $STD git fetch --tags --quiet origin
  LATEST_TAG=$(git tag --list 'v*' --sort=-v:refname | head -n 1)
  if [[ -z "${LATEST_TAG}" ]]; then
    msg_error "No release tag found for ${APP}!"
    exit
  fi
  LATEST_COMMIT=$(git rev-list -n 1 "${LATEST_TAG}")

  if [[ "${CURRENT_COMMIT}" == "${LATEST_COMMIT}" ]]; then
    msg_ok "No update required. Already at ${LATEST_TAG}."
    exit
  fi

  msg_info "Stopping Services"
  systemctl stop scrob-frontend scrob-backend
  msg_ok "Stopped Services"

  msg_info "Backing up Configuration"
  cp /opt/scrob/.env /opt/scrob_env_backup 2>/dev/null || true
  msg_ok "Backed up Configuration"

  msg_info "Updating ${APP} to ${LATEST_TAG}"
  cd /opt/scrob || exit
  $STD git checkout "${LATEST_TAG}"
  UPDATED_COMMIT=$(git rev-parse HEAD)
  if [[ "${UPDATED_COMMIT}" != "${LATEST_COMMIT}" ]]; then
    msg_error "Checkout of ${LATEST_TAG} did not land on the expected commit!"
    cp /opt/scrob_env_backup /opt/scrob/.env 2>/dev/null || true
    systemctl start scrob-backend scrob-frontend
    exit 1
  fi
  msg_ok "Updated ${APP} to ${LATEST_TAG}"

  msg_info "Installing Backend Dependencies"
  export UV_PYTHON_INSTALL_DIR="/opt/uv-python"
  cd /opt/scrob/backend || exit
  $STD uv sync --frozen --no-dev --python 3.12
  msg_ok "Installed Backend Dependencies"

  msg_info "Building Frontend"
  cd /opt/scrob/frontend || exit
  $STD npm ci
  $STD npm run build
  $STD npm prune --omit=dev
  msg_ok "Built Frontend"

  msg_info "Restoring Configuration"
  cp /opt/scrob_env_backup /opt/scrob/.env 2>/dev/null || true
  rm -f /opt/scrob_env_backup
  chown -R scrob:scrob /opt/scrob
  msg_ok "Restored Configuration"

  msg_info "Starting Services"
  systemctl start scrob-backend scrob-frontend
  msg_ok "Started Services"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:7330${CL}"
echo -e "${INFO}${YW} First-run setup token for the admin account (inside the LXC):${CL}"
echo -e "${TAB}cat /opt/scrob/backend/data/setup-token${CL}"

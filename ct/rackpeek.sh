#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Timmoth/RackPeek

APP="RackPeek"
var_tags="${var_tags:-inventory;homelab;documentation;docker}"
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

  if [[ ! -f /opt/rackpeek/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Keep the original Compose file available for rollback: the candidate
  # image is pulled before the service is stopped, and any failure after
  # stopping must restore this copy and restart the working installation
  # instead of leaving it offline.
  msg_info "Backing up Configuration"
  cp /opt/rackpeek/docker-compose.yml /opt/rackpeek_compose_backup
  msg_ok "Backed up Configuration"

  # Resolve the newest upstream release tag (GitHub "RackPeek-X.Y.Z" maps to
  # Docker Hub "vX.Y.Z"); fall back to "latest" if it cannot be resolved.
  local release_tag=""
  release_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/Timmoth/RackPeek/releases/latest" 2>/dev/null | jq -r '.tag_name' 2>/dev/null | sed 's/^RackPeek-v\{0,1\}/v/')" || release_tag=""
  if [[ ! "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    release_tag="latest"
  fi

  rackpeek_restore_service() {
    cp /opt/rackpeek_compose_backup /opt/rackpeek/docker-compose.yml 2>/dev/null || true
    msg_info "Restarting Service"
    systemctl start rackpeek 2>/dev/null || true
    msg_ok "Restarted Service"
  }

  # Pull the candidate image BEFORE stopping the service: a failed pull
  # then leaves the running installation untouched.
  msg_info "Updating ${APP} Image (aptacode/rackpeek:${release_tag})"
  sed -i "s|aptacode/rackpeek:[A-Za-z0-9._-]*|aptacode/rackpeek:${release_tag}|" /opt/rackpeek/docker-compose.yml
  cd /opt/rackpeek || exit
  if ! $STD docker compose pull; then
    msg_error "Pulling the new ${APP} image failed; restoring the previous configuration."
    rackpeek_restore_service
    exit 1
  fi
  msg_ok "Updated ${APP} Image"

  msg_info "Stopping Service"
  systemctl stop rackpeek
  msg_ok "Stopped Service"

  msg_info "Starting Service"
  if ! systemctl start rackpeek; then
    msg_error "Failed to start ${APP} with the new image; restoring the previous configuration."
    rackpeek_restore_service
    exit 1
  fi
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Inventory is stored in /opt/rackpeek/config/config.yaml${CL}"

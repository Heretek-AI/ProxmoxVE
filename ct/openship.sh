#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/oblien/openship

APP="OpenShip"
var_tags="${var_tags:-deployment;paas;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
# OpenShip is a Docker deployment platform: its api mounts the host
# (in-LXC) Docker socket to build and run deployed apps, and its bundled
# edge container uses host networking to bind :80/:443. That needs a
# privileged container with nesting+keyctl; upstream warns this makes the
# container effectively host-root-equivalent (same shape as ct/dokploy.sh).
var_unprivileged="${var_unprivileged:-0}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install/update script through
# lxc-attach. Both default empty on purpose: an empty var_openship_version
# inside the container means "latest release" to the updater, and an empty
# var_openship_public_url keeps the install-time LAN origin this container
# was created with (the updater never rewrites the compose .env).
export var_openship_version="${var_openship_version:-}"
export var_openship_public_url="${var_openship_public_url:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /root/.openship/bin/openship || ! -f /root/.openship/compose/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # openship-update (created by the installer) downloads and
  # checksum-verifies the target CLI payload, then re-runs upstream's
  # headless `up --compose --non-interactive` with the flags recorded at
  # install time, so the existing stack (container volumes and
  # ~/.openship/compose/.env secrets) is reused and only the
  # api/dashboard/edge images move to the new release. Host control
  # stays enabled exactly as installed; /root/.ssh/authorized_keys and
  # the stack state upstream manages are left alone.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/openship-update "${var_openship_version:-latest}"; then
    msg_error "Updating ${APP} failed; check 'openship doctor' and docker compose -f /root/.openship/compose/docker-compose.yml logs."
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3001${CL}"
echo -e "${INFO}${YW} First admin credentials are in /root/openship.creds (inside the container).${CL}"
echo -e "${INFO}${YW} OpenShip also binds the bundled edge on ports 80/443 of this container.${CL}"

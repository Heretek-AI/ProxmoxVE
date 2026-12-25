#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://getwud.app/

APP="What's Up Docker"
var_tags="${var_tags:-docker;monitoring;containers}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# WUD runs as a Docker container inside this LXC and watches the guest
# Docker daemon through /var/run/docker.sock. Docker-in-LXC works
# unprivileged with nesting enabled (the upstream Docker CT defaults the
# same way). The socket mount still grants root-equivalent control of
# this container's Docker daemon, so treat the LXC as trusted-only.
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"

header_info "$APP"
variables
# variables() derives NSAPP by lowercasing APP and stripping spaces only,
# which yields "what'supdocker" here; pin the slug AFTER variables() so
# core fetches the shipped install/whats-up-docker-install.sh instead of
# a nonexistent install/what'supdocker-install.sh (cf. ct/albyhub.sh).
NSAPP="whats-up-docker"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/whats-up-docker/compose.yaml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  # The image is pinned by version tag and digest in compose.yaml; pulling
  # and recreating applies that pin. To move to a newer WUD release, edit
  # the image tag/digest in /opt/whats-up-docker/compose.yaml first.
  $STD docker compose -f /opt/whats-up-docker/compose.yaml pull
  # Restart through the systemd wrapper installed with the Compose stack;
  # fall back to a direct compose up if the unit is absent.
  if [[ -f /etc/systemd/system/whats-up-docker.service ]]; then
    $STD systemctl restart whats-up-docker
  else
    $STD docker compose -f /opt/whats-up-docker/compose.yaml up -d
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} Sign in as admin with the generated password from /opt/whats-up-docker/.env inside the container (mode 600):${CL}"
echo -e "${TAB}${BGN}pct exec ${CTID} -- cat /opt/whats-up-docker/.env${CL}"

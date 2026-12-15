#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/appwrite/appwrite

APP="Appwrite"
var_tags="${var_tags:-backend;baas;docker}"
# Honest sizing for the full upstream stack: twenty services (Traefik,
# the Appwrite API/console/realtime/MQTT services and workers, the
# OpenRuntimes executor and orchestrator, PostgreSQL, Redis and
# ClickHouse) with an internal Docker executor that spawns function
# runtime containers. Upstream's documentation minimums (2 CPU, 4 GB
# RAM) only cover an idle console; 8 CPU / 16 GB / 40 GB is the floor
# this script provisions so first start does not OOM or stall inside
# the container's memory limit.
var_cpu="${var_cpu:-8}"
var_ram="${var_ram:-16384}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# The Appwrite executor and orchestrator services bind the in-guest
# Docker socket (the socket of the Docker daemon running inside this
# container, never the Proxmox host's) to spawn function runtimes, so
# they inherit exactly the same nesting requirement every other
# Docker-in-LXC script here has; no privileged LXC is requested.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP and the pinned Appwrite release, and an empty
# var_appwrite_version inside the container means "latest" to
# update_script — a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin.
export var_appwrite_hostname="${var_appwrite_hostname:-}"
export var_appwrite_version="${var_appwrite_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/appwrite-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="appwrite"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/appwrite/docker-compose.yml || ! -x /usr/local/bin/appwrite-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # appwrite-update resolves the newest Appwrite release (or the pinned
  # var_appwrite_version when the operator sets one) and its installer
  # digest, re-runs the upstream installer in upgrade mode against the
  # existing installation (which preserves the generated secrets in
  # /opt/appwrite/.env and backs up the previous compose and env
  # files), digest-pins the regenerated stack, pulls every image
  # before stopping anything, then restarts the stack and runs the
  # upstream database migration. Named volumes are never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/appwrite-update "${var_appwrite_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u appwrite and docker compose -f /opt/appwrite/docker-compose.yml logs. If the failure happened after the database migration step, restore /opt/appwrite and the appwrite_* volumes from your pre-update backup before retrying."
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
echo -e "${INFO}${YW} Access the web interface using the following URL:${CL}"
appwrite_url_host="${var_appwrite_hostname:-${IP}}"
if [[ "${appwrite_url_host}" == *:* && "${appwrite_url_host}" != \[*\] ]]; then
  appwrite_url_host="[${appwrite_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}http://${appwrite_url_host}${CL}"
echo -e "${INFO}${YW} Register the first administrator account in the Console (the first account creates the organization):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${appwrite_url_host}/console${CL}"

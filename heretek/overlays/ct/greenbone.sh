#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://greenbone.github.io/docs/latest/22.4/container/index.html

APP="Greenbone"
var_tags="${var_tags:-security;scanner;vulnerability;gvm;docker}"
# Defaults sized for the upstream 21-service Community Edition stack
# (19 container images, feed volumes, PostgreSQL): upstream documents
# 2 CPU / 4 GB RAM / 20 GB disk as the minimum and 4 CPU / 8 GB /
# 60 GB as recommended; 4 CPU / 16 GB / 60 GB is the default here
# because the first feed import and parallel scans are memory-hungry,
# and a 20 GB disk fills with feed data alone.
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-16384}"
var_disk="${var_disk:-60}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# PRIVILEGED LXC by default (loud warning on purpose): upstream's
# ospd-openvas scanner service runs with cap_add NET_ADMIN + NET_RAW
# and seccomp/apparmor=unconfined, and needs raw sockets plus
# promiscuous-mode packet capture for alive detection (e.g. boreas).
# An unprivileged LXC cannot provide promiscuous capture on its veth
# (the peer lives in the host network namespace) reliably, so - like
# ct/openvas.sh and ct/dokploy.sh on main - this script creates a
# privileged container. Only run it where that trust level is
# acceptable; a privileged LXC breakout is a host compromise.
var_unprivileged="${var_unprivileged:-0}"
# Docker inside an LXC needs nesting (overlay2) and keyctl regardless
# of privilege; the installer deploys the stack with Docker Compose
# inside this container's own network namespace.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/greenbone-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="greenbone"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/greenbone/docker-compose.yml || ! -x /usr/local/bin/greenbone-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # greenbone-update re-resolves every image digest from
  # registry.community.greenbone.net and pulls the new images BEFORE
  # anything is stopped or recreated (pull-before-stop), then moves
  # only the GB_*_IMAGE pins in /opt/greenbone/.env and recreates the
  # stack. The 17 named Docker volumes (feed data, PostgreSQL,
  # certificates, sockets) are never removed - the updater never runs
  # `docker compose down -v`. Once the pg-gvm-migrator service has run,
  # a migrated database cannot be read by the older gvmd/pg-gvm pins,
  # so post-migration failures leave the new pin live with restore
  # instructions instead of silently downgrading.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/greenbone-update; then
    msg_error "Updating ${APP} failed; check journalctl -u greenbone and docker compose -p greenbone --project-directory /opt/greenbone -f /opt/greenbone/docker-compose.yml logs. Back up the greenbone_* Docker volumes (especially greenbone_psql_data_vol) before retrying an upgrade that reached the database migration step."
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
echo -e "${INFO}${YW} Access the Greenbone Security Assistant using the following URL:${CL}"
greenbone_url_host="${IP}"
if [[ "${greenbone_url_host}" == *:* && "${greenbone_url_host}" != \[*\] ]]; then
  greenbone_url_host="[${greenbone_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}https://${greenbone_url_host}${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${greenbone_url_host}:9392${CL}"
echo -e "${INFO}${YW} Sign in as admin; the per-install generated password is in /opt/greenbone/.env (mode 600) inside this container:${CL}"
echo -e "${TAB}grep GREENBONE_ADMIN_PASSWORD /opt/greenbone/.env${CL}"
echo -e "${INFO}${YW} WARNING: PRIVILEGED LXC - the scanner requires NET_ADMIN/NET_RAW and unconfined seccomp/AppArmor inside its container (upstream requirement).${CL}"

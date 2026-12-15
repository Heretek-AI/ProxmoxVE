#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/AzuraCast/AzuraCast

APP="AzuraCast"
var_tags="${var_tags:-radio;streaming;music}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# The AzuraCast web container binds ports 80/443/2022 and the per-station
# broadcast range inside this container's own network namespace.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# It defaults empty on purpose: the install script falls back to the
# pinned latest digest, and an empty var_azuracast_version inside the
# container means "latest" to update_script — a pinned default here
# would be re-exported every time /usr/bin/update re-sources this
# script and updates would never move past the pin. Set it at create
# time to a channel (latest|stable) or a release tag (e.g. 0.24.1) to
# have its GHCR digest resolved live instead.
export var_azuracast_version="${var_azuracast_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/azuracast-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="azuracast"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/azuracast/docker-compose.yml || ! -x /usr/local/bin/azuracast-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # azuracast-update resolves the newest AzuraCast image digest (or the
  # pinned var_azuracast_version when the operator sets one), moves only
  # the version/digest pins in /opt/azuracast/.env, pulls the new images
  # BEFORE recreating anything, then recreates the stack and verifies
  # the web interface answers. The generated MYSQL_PASSWORD in
  # azuracast.env and every Docker volume are never rewritten. Once the
  # new web container has started, its entrypoint database migrations
  # are one-way, so a failed update from that point needs the pre-update
  # volume backup restored rather than a silent pin downgrade.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/azuracast-update "${var_azuracast_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u azuracast and docker compose -f /opt/azuracast/docker-compose.yml logs. If the new web container already started, its entrypoint migrations are one-way: restore the Docker volumes (azuracast_db_data, azuracast_station_data and the rest of the /opt/azuracast stack) from your pre-update backup before downgrading the pin in /opt/azuracast/.env manually."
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
# Scheme-less on purpose: AzuraCast serves the web interface on port
# 80 (and HTTPS on 443 with a domain configured) in this install, and
# a bare host keeps this banner free of any clear-text scheme literal
# (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} First run: open the address above on port 80 and complete the AzuraCast setup wizard to create the first administrator. There are no default credentials.${CL}"
echo -e "${INFO}${YW} Station broadcast ports are auto-assigned from 8000-8499; your Proxmox firewall and any router NAT must pass them (plus 80/443/2022) to this container or listeners cannot connect, even though the web UI loads.${CL}"

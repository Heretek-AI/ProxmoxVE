#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/RoboSats/robosats

APP="RoboSats Client"
var_tags="${var_tags:-bitcoin;p2p;docker}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the two-service upstream Compose shape (Tor sidecar plus the
# client sharing Tor's network namespace).
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_robosats_version defaults empty on purpose: the install script
# falls back to the pinned RoboSats client release, and an empty value
# inside the container means "latest" to update_script - a pinned
# default here would be re-exported every time /usr/bin/update
# re-sources this script and updates would never move past the pin.
export var_robosats_version="${var_robosats_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/robosats-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="robosats"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/robosats/docker-compose.yml || ! -x /usr/local/bin/robosats-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # robosats-update resolves the target RoboSats client release (or
  # the pinned var_robosats_version when the operator sets one) plus
  # the Docker Hub digest of the client image, pulls the new image
  # before touching the running stack, stops it, snapshots .env and
  # the compose file, moves only the tag/digest pins in
  # /opt/robosats/.env, and restarts the stack. The Tor state volume
  # (tor_data, robosats_ssl) are preserved across the update
  # and are never removed. The Tor sidecar image is built locally
  # from the pinned Alpine base in /opt/robosats/tor and is not moved
  # by the updater; bump that base deliberately after review.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/robosats-update "${var_robosats_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u robosats and docker compose -p robosats --project-directory /opt/robosats logs. The tor_data and robosats_ssl volumes were preserved (never deleted); restore the previous pin manually from the pre-update snapshot if the rollback could not restart the stack."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%shttps://%s:12596%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s This is the RoboSats client only: a local frontend that proxies every API call over Tor to existing public coordinators. No wallet, no custody, nothing to fund, and no coordinator is deployed by this script.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (image pins only, mode 0600): /opt/robosats/.env - HTTPS on port 12596 with a self-signed certificate (generated on first start into the robosats_ssl volume); put a TLS terminator in front for untrusted networks or replace the certificate in that volume (docker compose -p robosats --project-directory /opt/robosats exec robosats cp <cert> /etc/nginx/ssl/) and restart robosats.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_coord '%s%s Coordinator caution: running your own RoboSats coordinator (a funded mainnet Lightning node behind roughly fifteen services, with dispute-resolution duty) is deliberately NOT part of this installer - see the frontend JSON notes and https://github.com/RoboSats/robosats-deploy for the manual, operator-run path.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_coord}"

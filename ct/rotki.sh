#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rotki/rotki

APP="Rotki"
var_tags="${var_tags:-finance;crypto;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both defaults stay empty on purpose: the install script falls back
# to the pinned Rotki release and the container timezone, and an
# empty var_rotki_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every
# time /usr/bin/update re-sources this script and updates would
# never move past the pin.
export var_rotki_version="${var_rotki_version:-}"
export var_rotki_timezone="${var_rotki_timezone:-}"
# Publish bind for the container's port 8084, inside the LXC only.
# The default is loopback (127.0.0.1) because upstream warns never
# to publish the Rotki port directly: rotki was not built to be the
# only thing between the internet and your data. Set
# var_rotki_bind=0.0.0.0 only on a trusted LAN or VPN, or behind an
# authenticating TLS reverse proxy you control - the image speaks
# plain HTTP and has no TLS listener of its own.
export var_rotki_bind="${var_rotki_bind:-127.0.0.1}"

header_info "$APP"
variables
# Guarantee the slug matches install/rotki-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="rotki"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/rotki/docker-compose.yml || ! -x /usr/local/bin/rotki-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # rotki-update resolves the newest Rotki release (or the pinned
  # var_rotki_version when the operator sets one), pulls the new
  # digest-pinned image before stopping anything, moves only the
  # version/digest pin in /opt/rotki/.env, restarts the container
  # and probes the login page - restoring the previous pin when
  # the new version does not become ready. The generated session
  # key, the publish bind and the data under /opt/rotki/data are
  # never rewritten by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/rotki-update "${var_rotki_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u rotki and docker compose -f /opt/rotki/docker-compose.yml logs. Back up /opt/rotki/data and /opt/rotki/.env before retrying an update that reached the restart step."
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
if [[ "${var_rotki_bind}" == "127.0.0.1" ]]; then
  echo -e "${INFO}${YW} Rotki listens on loopback 127.0.0.1:8084 inside the container only (upstream warns never to publish its port directly). Reach it with an SSH tunnel to this container, or recreate with var_rotki_bind=0.0.0.0 for LAN/VPN access behind your own authenticating TLS proxy:${CL}"
else
  echo -e "${INFO}${YW} Access it using the following host and port (plain HTTP; keep it on a trusted LAN/VPN or behind an authenticating TLS reverse proxy - never publish it directly to the internet):${CL}"
fi
# Scheme-less on purpose: Rotki serves plain HTTP on port 8084 in
# this install behind your own TLS reverse proxy (the image has no
# TLS listener of its own), and a bare host keeps this banner free
# of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8084${CL}"
echo -e "${INFO}${YW} Create your Rotki account on the login screen at first start. The generated ROTKI_SESSION_KEY stays in /opt/rotki/.env (mode 0600, root only); keep it stable or every session is invalidated.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/appsmithorg/appsmith

APP="Appsmith"
var_tags="${var_tags:-development;low-code;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# Appsmith is a single-container supervisord appliance (see
# install/appsmith-install.sh): the embedded MongoDB, PostgreSQL and
# Redis all run inside that one container.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# All three default empty on purpose: the install script falls back to
# the pinned Appsmith release and generates the encryption password and
# salt itself, and an empty VAR_APPSMITH_VERSION inside the container
# means "latest" to update_script — a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin. The encryption password/salt
# are only ever seeded at first install (into /opt/appsmith/.env,
# mode 0600); changing them later makes every credential Appsmith has
# encrypted unreadable, so the update path never re-reads them.
export VAR_APPSMITH_VERSION="${VAR_APPSMITH_VERSION:-}"
export VAR_APPSMITH_ENCRYPTION_PASSWORD="${VAR_APPSMITH_ENCRYPTION_PASSWORD:-}"
export VAR_APPSMITH_ENCRYPTION_SALT="${VAR_APPSMITH_ENCRYPTION_SALT:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/appsmith-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="appsmith"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/appsmith/docker-compose.yml || ! -x /usr/local/bin/appsmith-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # appsmith-update resolves the newest Appsmith release (or the pinned
  # VAR_APPSMITH_VERSION when the operator sets one) and its Docker Hub
  # digest, pulls the new image BEFORE touching the running stack
  # (restoring the old pin if the pull fails), moves only the
  # version/digest pin in /opt/appsmith/.env, restarts the container
  # and gates on Appsmith's own in-container healthcheck. The stacks
  # volume (/opt/appsmith/stacks, holding the embedded MongoDB,
  # PostgreSQL, Redis data and the entrypoint-generated docker.env) is
  # never deleted or rewritten by the updater. Once the new release
  # has booted on the stacks data, its migrations (and the embedded
  # MongoDB 7.0 featureCompatibilityVersion floor) may make the data
  # unreadable by the previous release — on that failure path the
  # updater restores the old pin but leaves recovery to the operator:
  # restore /opt/appsmith/stacks and /opt/appsmith/.env from the
  # pre-update backup before starting the previous version again.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/appsmith-update "${VAR_APPSMITH_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u appsmith and docker compose -f /opt/appsmith/docker-compose.yml logs. If the new release already booted, restore /opt/appsmith/stacks and /opt/appsmith/.env from your pre-update backup before starting the previous version — a migrated stacks volume cannot be assumed readable by an older release."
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
echo -e "${INFO}${YW} Access it using the following host and port (plain HTTP; put a TLS reverse proxy (80/443) in front of port 8080 before exposing Appsmith beyond a trusted network):${CL}"
# Scheme-less on purpose: Appsmith serves plain HTTP on port 8080 in
# this install behind your own TLS reverse proxy (the container's own
# Caddy listener on 8080 is HTTP and 443 is not published here), and a
# bare host keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Create the first account in the web UI (first signup becomes the workspace administrator):${CL}"

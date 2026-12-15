#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/postalserver/postal

APP="Postal"
var_tags="${var_tags:-mail;smtp;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl;
# Postal's stack also binds ports 25/80/443 with network_mode: host
# containers, which share this container's network namespace.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP and the pinned Postal release, and an empty
# var_postal_version inside the container means "latest" to
# update_script — a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin.
export var_postal_hostname="${var_postal_hostname:-}"
export var_postal_version="${var_postal_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/postal-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="postal"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/postal/docker-compose.yml || ! -x /usr/local/bin/postal-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # postal-update resolves the newest Postal release (or the pinned
  # var_postal_version when the operator sets one), moves only the
  # version/digest pin in /opt/postal/.env, pulls the new image, runs
  # the upstream database upgrade (postal upgrade) and restarts the
  # stack — the sequence upstream's postal helper performs. The
  # generated config in /opt/postal/config and the MariaDB data are
  # never rewritten by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/postal-update "${var_postal_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u postal and docker compose -f /opt/postal/docker-compose.yml logs. Back up /opt/postal/config and /opt/postal/mariadb-data before retrying an upgrade that reached the database step."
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
postal_url_host="${var_postal_hostname:-${IP}}"
if [[ "${postal_url_host}" == *:* && "${postal_url_host}" != \[*\] ]]; then
  postal_url_host="[${postal_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}https://${postal_url_host}${CL}"
echo -e "${INFO}${YW} Create the first administrator inside the container (interactive):${CL}"
echo -e "${TAB}docker compose -p postal --project-directory /opt/postal --profile tools run --rm runner postal make-user${CL}"

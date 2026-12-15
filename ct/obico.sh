#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/TheSpaghettiDetective/obico-server
# Website: https://www.obico.io

APP="Obico"
var_tags="${var_tags:-3d-printer;ai;monitoring;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# It defaults empty on purpose: the install script falls back to the
# pinned Obico release, and an empty var_obico_version inside the
# container means "latest" to update_script — a pinned default here
# would be re-exported every time /usr/bin/update re-sources this
# script and updates would never move past the pin.
export var_obico_version="${var_obico_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/obico-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="obico"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/obico/docker-compose.yml || ! -x /usr/local/bin/obico-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # obico-update resolves the newest Obico CalVer release (or the
  # pinned var_obico_version when the operator sets one) and the GHCR
  # digests of both the web and ml-api-cpu images, moves only the
  # version/digest pins in /opt/obico/.env, pulls, and restarts the
  # stack; the web service's entrypoint runs migrate on start. The
  # generated secrets in /opt/obico/.env, the SQLite database in
  # /opt/obico/data and the media in /opt/obico/media are never
  # rewritten by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/obico-update "${var_obico_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u obico and docker compose -f /opt/obico/docker-compose.yml logs. Back up /opt/obico/data, /opt/obico/media and /opt/obico/.env before retrying an upgrade that reached the migration step."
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:3334${CL}"
echo -e "${INFO}${YW} First login at http://${IP}:3334/admin/ with the seeded upstream administrator root@example.com / supersecret — change that password immediately:${CL}"
echo -e "${TAB}http://${IP}:3334/admin/app/user/1/password/${CL}"

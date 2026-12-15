#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/taigaio/taiga-docker

APP="Taiga"
var_tags="${var_tags:-project-management;scrum;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for Taiga's nine-service Compose stack.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP with port 9000 and the pinned Taiga 6.9.0 release, and an
# empty var_taiga_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin.
export var_taiga_domain="${var_taiga_domain:-}"
export var_taiga_scheme="${var_taiga_scheme:-}"
export var_taiga_version="${var_taiga_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/taiga-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="taiga"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/taiga/docker-compose.yml || ! -x /usr/local/bin/taiga-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # taiga-update resolves the newest taiga-docker release (or the pinned
  # var_taiga_version when the operator sets one), verifies that all
  # four taigaio images exist at that version, moves only the
  # version/digest pins in /opt/taiga/.env, pulls the new images while
  # the old stack is still running, and only then restarts the stack.
  # The generated secrets and the named volumes are never rewritten by
  # the updater. Note the honest limit: the taiga-back entrypoint runs
  # Django migrations on startup, so once the new stack has started a
  # pin restore cannot un-migrate the database - back up the volumes
  # (above all taiga-db-data) before updating.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/taiga-update "${var_taiga_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u taiga and docker compose -f /opt/taiga/docker-compose.yml logs. If the new stack already started, its entrypoint may have migrated the database: restore the pre-update volume backup before downgrading the pin in /opt/taiga/.env manually."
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:9000${CL}"
echo -e "${INFO}${YW} The gateway speaks plain HTTP on port 9000 (the only published port). Behind a TLS reverse proxy, set TAIGA_SCHEME/TAIGA_DOMAIN/WEBSOCKETS_SCHEME in /opt/taiga/.env to match the public URL, then restart with systemctl restart taiga.${CL}"
echo -e "${INFO}${YW} Create the first superuser inside the container (interactive):${CL}"
echo -e "${TAB}docker compose -p taiga --project-directory /opt/taiga exec taiga-back python manage.py createsuperuser${CL}"

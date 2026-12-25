#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/allegro/ralph

APP="Ralph"
var_tags="${var_tags:-dcim;cmdb;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the five-service upstream Compose stack.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP (http://<ip>:80) and the pinned Ralph release, and an
# empty var_ralph_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin. Set var_ralph_url=https://ralph.example.com before
# creating the container when a TLS reverse proxy will serve Ralph
# under that public origin (it becomes the recorded public origin in
# /opt/ralph/.env; the container itself serves plain HTTP on port 80).
export var_ralph_url="${var_ralph_url:-}"
export var_ralph_version="${var_ralph_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ralph-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ralph"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/ralph/docker-compose.yml || ! -x /usr/local/bin/ralph-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # ralph-update resolves the target date-stamped Ralph release (or
  # the pinned var_ralph_version when the operator sets one) plus the
  # Docker Hub digests of every versioned image, pulls the new images
  # before touching the running stack, stops it, snapshots .env and
  # the compose file, moves only the version/digest pins in
  # /opt/ralph/.env, runs the upstream 'web upgrade' step (migrations,
  # menu rebuild) against the new image, and restarts the stack. The
  # upgrade step applies a new database schema before the web service
  # ever serves, so once it has run an older release cannot be
  # assumed to read the database: the updater restores the previous
  # pin on failure but the pre-update volume backup is the real
  # rollback for a migrated database. The Docker named volumes
  # (ralph_dbdata, ralph_media, ralph_static) are preserved across the
  # update and are never removed.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/ralph-update "${var_ralph_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u ralph and docker compose -p ralph --project-directory /opt/ralph logs. The ralph_dbdata, ralph_media and ralph_static volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated the database before rolling the pin back manually."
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
if [[ -n "${var_ralph_url:-}" ]]; then
  printf -v _cs_link '%s%s%s%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${var_ralph_url}" "${CL_RESET}"
else
  printf -v _cs_link '%s%s%shttp://%s:80%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
fi
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run: the installer created the superuser "ralph" with a generated password recorded in /opt/ralph/.env (mode 0600, RALPH_DEFAULT_SUPERUSER_PASSWORD) - read it from that file, log in, and change it. If that line is ever removed, the next init run falls back to a well-known default password.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/ralph/.env - plain HTTP on port 80; put a TLS terminator in front for untrusted networks. Only the nginx port 80 is published; web (8000), MySQL (3306) and Redis (6379) stay on the Compose network.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"

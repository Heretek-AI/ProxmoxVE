#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/HiEventsDev/Hi.Events

APP="Hi.Events"
var_tags="${var_tags:-events;ticketing;docker}"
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
# Defaults empty on purpose: the install script falls back to the pinned
# release, and an empty var_hievents_version inside the container means
# "latest" to update_script — a pinned default here would be re-exported
# every time /usr/bin/update re-sources this script and updates would
# never move past the pin.
export var_hievents_version="${var_hievents_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/hievents-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="hievents"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/hievents/docker-compose.yml || ! -x /usr/local/bin/hievents-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # hievents-update resolves the newest Hi.Events release (or the pinned
  # var_hievents_version when the operator sets one), moves only the
  # version/digest pin in /opt/hievents/.env, pulls the new image,
  # snapshots the PostgreSQL volume, recreates the stack (the all-in-one
  # image runs its database migrations on startup) and verifies that the
  # web interface answers afterwards. Generated secrets in .env and the
  # data volumes are never rewritten by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/hievents-update "${var_hievents_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u hievents -n 50 and docker compose -p hievents -f /opt/hievents/docker-compose.yml logs. If the failure happened after the new release started, its pin is left live (a migrated database cannot be assumed readable by the older release) — restore the pre-update snapshot from /opt/hievents/backups before downgrading the pin manually."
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
printf -v _cs_link '%s%s%s%s:8123%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s Open the URL and register: no default credentials are created, the first account you create is yours to keep.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/hievents/.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"

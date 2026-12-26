#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://blinko.space

APP="Blinko"
var_tags="${var_tags:-notes;ai;productivity}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
EMPTY=""
export var_blinko_version="${var_blinko_version:-${EMPTY}}"

header_info "$APP"
variables
# Guarantee the slug matches install/blinko-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="blinko"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/blinko/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned="${EMPTY}"
  if [[ -n "${var_blinko_version:-}" && "${var_blinko_version}" != "latest" ]]; then
    pinned="${var_blinko_version#v}"
  fi

  # Upstream GitHub releases use bare tags (1.8.9, no "v" prefix), as
  # does the Docker Hub blinkospace/blinko image. check_for_gh_release
  # compares the installed bare tag in /opt/blinko/.env against the
  # latest bare release tag; the updater re-validates format and
  # refuses downgrades before touching anything.
  if check_for_gh_release "blinko" "blinkospace/blinko" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/blinko-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; previous version restored where safe (check: journalctl -u blinko -n 50)"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit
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
# Scheme-less host:port banner: no clear-text scheme literal in this
# script (Sonar S5332); the app serves plain HTTP on port 1111.
printf -v _cs_link '%s%s%s%s:1111%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s Register the first account in the web UI -- it becomes the superadmin. No default credentials are created.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Configuration (generated secrets inside, mode 0600): /opt/blinko/.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_data '%s%s Data (uploads/attachments): /opt/blinko/data -- back it up together with the blinko-db PostgreSQL volume.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_data}"

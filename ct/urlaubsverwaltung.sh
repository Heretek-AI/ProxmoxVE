#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/urlaubsverwaltung/urlaubsverwaltung

APP="Urlaubsverwaltung"
var_tags="${var_tags:-hr;absence;vacation;workforce}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_urlaubsverwaltung_version="${var_urlaubsverwaltung_version:-}"

header_info "$APP"
variables
NSAPP="urlaubsverwaltung"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/urlaubsverwaltung/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Upstream release tags carry a prefix (urlaubsverwaltung-X.Y.Z); pass it
  # as the tag prefix so check_for_gh_release compares like with like, and
  # CHECK_UPDATE_RELEASE arrives as the raw upstream tag.
  local pinned=""
  if [[ -n "${var_urlaubsverwaltung_version:-}" && "${var_urlaubsverwaltung_version}" != "latest" ]]; then
    pinned="urlaubsverwaltung-${var_urlaubsverwaltung_version#urlaubsverwaltung-}"
  fi

  if check_for_gh_release "urlaubsverwaltung" "urlaubsverwaltung/urlaubsverwaltung" "${pinned}" "" "urlaubsverwaltung-"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/urlaubsverwaltung-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u urlaubsverwaltung -n 50"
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
printf -v _cs_link '%s%s%s%s:8080%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First login goes through the bundled Keycloak at http://%s:8090 (admin password in /opt/urlaubsverwaltung/.env); create a Keycloak user there, then sign in to Urlaubsverwaltung with it. The first Urlaubsverwaltung login becomes Office admin.%s' "${INFO}" "${YW}" "${CL_RESET}" "${IP}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/urlaubsverwaltung/.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"

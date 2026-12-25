#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/RARgames/4gaBoards

APP="4gaBoards"
var_tags="${var_tags:-kanban;project-management;tasks}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/4gaboards-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("4gaboards").
NSAPP="4gaboards"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/4gaboards/docker-compose.yml || ! -f /opt/4gaboards/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/4gaboards-update ]]; then
    msg_error "No ${APP} updater found at /usr/local/bin/4gaboards-update; reinstall the container to restore it."
    exit 1
  fi

  local current_version
  current_version="$(cat /opt/4gaboards/VERSION)"
  [[ "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/4gaboards/VERSION; refusing to update blind."
    exit 1
  }

  # Upstream publishes GHCR tags without the leading "v" (image
  # ghcr.io/rargames/4gaboards:3.3.17), while GitHub releases carry it
  # (v3.3.17); the updater resolves the newest release and strips the
  # "v" before rewriting the compose image tag.
  local pinned=""
  if [[ -n "${var_4gaboards_version:-}" && "${var_4gaboards_version}" != "latest" ]]; then
    pinned="v${var_4gaboards_version#v}"
  fi
  if check_for_gh_release "4gaboards" "RARgames/4gaBoards" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/4gaboards-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u 4gaboards -n 50"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:3000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s Default admin is demo / demo (change it after first login), taken from upstream Docker defaults.%s' "${INFO}" "${YW}" "${CL}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (secrets inside, mode 0600): /opt/4gaboards/.env ; app health is probed on loopback port 3000.%s' "${INFO}" "${YW}" "${CL}"
echo -e "${_cs_conf}"

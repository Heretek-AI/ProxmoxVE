#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://smp46.github.io/pingvin-share-x/introduction

APP="Pingvin Share X"
var_tags="${var_tags:-files;sharing;self-hosted}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

EMPTY=""

# Only exported variables reach the install script through lxc-attach.
export var_pingvin_share_x_version="${var_pingvin_share_x_version:-${EMPTY}}"

header_info "$APP"
variables
# Guarantee the slug matches install/pingvin-share-x-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="pingvin-share-x"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/pingvin-share-x/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned="${EMPTY}"
  if [[ -n "${var_pingvin_share_x_version:-}" && "${var_pingvin_share_x_version}" != "latest" ]]; then
    pinned="v${var_pingvin_share_x_version#v}"
  fi

  # Seed the core marker check_for_gh_release reads ($HOME/.pingvin-share-x)
  # from the installed pin in .env so an existing install is not reported
  # as not installed on every update run.
  local installed_version="${EMPTY}"
  if [[ -f /opt/pingvin-share-x/.env ]]; then
    installed_version="$(grep -E '^[[:space:]]*PINGVIN_VERSION=' /opt/pingvin-share-x/.env | head -n 1 | cut -d= -f2- | tr -d '[:space:]' || true)"
  fi
  if [[ -z "${installed_version}" && -r /opt/pingvin-share-x/VERSION ]]; then
    IFS= read -r installed_version </opt/pingvin-share-x/VERSION || true
  fi
  installed_version="${installed_version#v}"
  if [[ "${installed_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s\n' "${installed_version}" >"${HOME:-/root}/.pingvin-share-x"
  fi

  # rc 0 = newer release exists, 1 = already current; any other rc means
  # the check itself failed and the install must be left untouched.
  local update_rc=0
  check_for_gh_release "pingvin-share-x" "smp46/pingvin-share-x" "${pinned}" || update_rc=$?
  if [[ "${update_rc}" -ne 0 && "${update_rc}" -ne 1 ]]; then
    msg_error "Could not check for ${APP} updates (check_for_gh_release exit ${update_rc}); leaving ${APP} untouched."
    exit "${update_rc}"
  fi

  if [[ "${update_rc}" -eq 0 ]]; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/pingvin-share-x-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u pingvin-share-x -n 50"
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

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} Complete the first-run setup in your browser to create the administrator account.${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /opt/pingvin-share-x/.env${CL}"
echo -e "${INFO}${YW} Uploaded files and app data: /opt/pingvin-share-x/data${CL}"

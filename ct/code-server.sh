#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/coder/code-server

APP="code-server"
var_tags="${var_tags:-coding;development;vscode;ide}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_code_server_version="${var_code_server_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/code-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_code_server_version:-}" && "${var_code_server_version}" != "latest" ]]; then
    pinned="v${var_code_server_version#v}"
  fi

  if check_for_gh_release "code-server" "coder/code-server" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # code-server-update downloads the standalone tarball, verifies its
    # SHA-256 digest from the GitHub release asset metadata, and only
    # then swaps the install (rolling back on a failed start). The
    # generated password/config in /var/lib/code-server is untouched.
    $STD /usr/local/bin/code-server-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    # No unconditional start here: the updater restarts the service only
    # if it was running before the update (was_active), preserving an
    # intentionally stopped service.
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Password: generated at install time and shown once during install. Stored as an argon2 hashed-password (or, if hashing was unavailable, as plaintext) in /var/lib/code-server/.config/code-server/config.yaml (mode 0600). Change it there and restart: systemctl restart code-server${CL}"
echo -e "${INFO}${YW} WARNING: cert is false — plain HTTP on 0.0.0.0:8080. Put code-server behind a TLS reverse proxy (or VPN/mesh) before exposing it beyond your LAN; anyone who can reach the port can reach the login page.${CL}"

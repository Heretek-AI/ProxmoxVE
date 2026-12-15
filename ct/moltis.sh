#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/moltis-org/moltis

APP="Moltis"
var_tags="${var_tags:-ai;agent;assistant}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_moltis_version="${var_moltis_version:-}"

header_info "$APP"
variables
# Set the slug AFTER variables() so NSAPP/var_install always resolve to
# install/moltis-install.sh regardless of how variables() derives them.
NSAPP="moltis"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/moltis/moltis ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "moltis" "moltis-org/moltis" "${var_moltis_version:-}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # moltis-update downloads and verifies the release before stopping the
    # service for the binary swap, and restarts it on failure.
    $STD /usr/local/bin/moltis-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start moltis
    msg_ok "Started Service"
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
echo -e "${TAB}${GATEWAY}${BGN}${IP}:13131${CL}"
echo -e "${INFO}${YW} The web UI is served over HTTPS with a self-signed certificate. To trust the Moltis CA in your browser, download it from:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:13132/certs/ca.pem${CL}"

SETUP_CODE=""
for _ in $(seq 1 10); do
  SETUP_CODE=$(pct exec "$CTID" -- journalctl -u moltis --no-pager 2>/dev/null | grep -oP 'setup code: \K[A-Z0-9]+' | head -n 1)
  [[ -n "$SETUP_CODE" ]] && break
  sleep 2
done
if [[ -n "$SETUP_CODE" ]]; then
  echo -e "${INFO}${YW} Setup code: ${BGN}${SETUP_CODE}${CL}"
  echo -e "${INFO}${YW} Enter this code in the web UI to set your password${CL}"
fi
echo -e "${INFO}${YW} Config: /var/lib/moltis/.config/moltis/moltis.toml${CL}"

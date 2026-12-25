#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getAlby/hub

APP="Alby Hub"
var_tags="${var_tags:-bitcoin;lightning;wallet}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Defaults to empty ("latest" upstream release); the variable name keeps
# the getAlby/hub upstream project spelling so a pinned release travels
# unchanged between this script and install/alby-hub-install.sh.
export var_alby_hub_version="${var_alby_hub_version:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("albyhub-install"); set the slug explicitly AFTER
# variables() so core always resolves install/alby-hub-install.sh
# (cf. ct/addy-io.sh, ct/apache-superset.sh pattern).
NSAPP="alby-hub"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/albyhub/bin/albyhub ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local pinned=""
  if [[ -n "${var_alby_hub_version:-}" && "${var_alby_hub_version}" != "latest" ]]; then
    pinned="v${var_alby_hub_version#v}"
  fi

  if check_for_gh_release "albyhub" "getAlby/hub" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # Preserve an intentionally stopped service: record the pre-update
    # state so an admin-stopped hub stays stopped after the update
    # (alby-hub-update itself already only restarts a previously active
    # service; the start/is-active check below must not resurrect one).
    local was_active=0
    if systemctl is-active --quiet albyhub; then
      was_active=1
    fi
    # alby-hub-update downloads and verifies the release before stopping
    # the service for the binary swap, and restarts it on failure.
    $STD /usr/local/bin/alby-hub-update "${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated ${APP}"

    if [[ "${was_active}" -eq 1 ]]; then
      msg_info "Starting Service"
      systemctl start albyhub
      if ! systemctl is-active --quiet albyhub; then
        msg_error "${APP} did not start after update; check: journalctl -u albyhub"
        exit 1
      fi
      msg_ok "Started Service"
    fi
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
setup_code="$(pct exec "$CTID" -- sed -n 's/^SETUP_CODE=//p' /etc/albyhub/albyhub.env 2>/dev/null || true)"
if [[ -n "${setup_code}" ]]; then
  echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080?c=${setup_code}${CL}"
else
  echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
  echo -e "${INFO}${YW} Setup code: pct exec ${CTID} -- grep SETUP_CODE /etc/albyhub/albyhub.env${CL}"
fi
echo -e "${INFO}${YW} Config (SETUP_CODE inside, mode 0600): /etc/albyhub/albyhub.env${CL}"
echo -e "${INFO}${YW} Data directory (wallet seed + database): /var/lib/albyhub${CL}"

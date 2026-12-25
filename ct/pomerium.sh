#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.pomerium.com

APP="Pomerium"
var_tags="${var_tags:-identity-aware-proxy;authentication;security}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/sbin/pomerium || ! -f /etc/pomerium/config.yaml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "pomerium" "pomerium/pomerium"; then
    if [[ ! -x /usr/local/bin/pomerium-update ]]; then
      msg_error "/usr/local/bin/pomerium-update missing; reinstall ${APP} to restore the updater"
      exit 1
    fi

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # pomerium-update downloads the upstream .deb, verifies its SHA-256
    # against pomerium_checksums.txt, and installs it with
    # --force-confold (plus a config backup/restore) so
    # /etc/pomerium/config.yaml and its generated secrets survive.
    if ! /usr/local/bin/pomerium-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "Failed to update ${APP}; check: journalctl -u pomerium"
      exit 1
    fi
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start pomerium
    if ! systemctl is-active --quiet pomerium; then
      msg_error "${APP} failed to start after update; check: journalctl -u pomerium"
      exit 1
    fi
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:8443${CL}"
echo -e "${INFO}${YW} Before real use, edit /etc/pomerium/config.yaml (mode 0600, generated secrets inside — back it up privately, never commit it): set authenticate_service_url to a public HTTPS DNS name for this instance, create an OAuth2/OIDC app at your identity provider (e.g. Google or GitHub; this installer does not create one) with redirect URI <authenticate_service_url>/oauth2/callback, fill in idp_provider / idp_client_id / idp_client_secret, add routes, then run: systemctl restart pomerium${CL}"

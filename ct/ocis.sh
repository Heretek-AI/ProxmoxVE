#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/owncloud/ocis

APP="ownCloud Infinite Scale"
var_tags="${var_tags:-file-sharing;collaboration;owncloud;ocis}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_ocis_version="${var_ocis_version:-}"
export var_ocis_url="${var_ocis_url:-}"
export var_ocis_bind="${var_ocis_bind:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing it, so APP="ownCloud Infinite Scale" would resolve the
# installer as install/owncloudinfinitescale-install.sh, which this PR
# does not provide. Set the slug explicitly AFTER variables() so core
# always resolves install/ocis-install.sh (albyhub/keto pattern).
NSAPP="ocis"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/ocis/ocis ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  local update_rc=0
  check_for_gh_release "ocis" "owncloud/ocis" || update_rc=$?
  if [[ "${update_rc}" -eq 0 ]]; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # ocis-update downloads and verifies the release before stopping
    # the service for the binary swap, restarts the previous binary on
    # failure before the swap, and records the version markers only
    # after a successful start, so a failed update is retried next run.
    if ! $STD /usr/local/bin/ocis-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "Updating ${APP} failed; previous binary left in place (see above)."
      exit 1
    fi
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    if ! systemctl start ocis; then
      msg_error "Failed to start ${APP} with the new release (version marker already records ${CHECK_UPDATE_RELEASE}); fix the failure (journalctl -u ocis), then start the service or re-run update."
      exit 1
    fi
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  elif [[ "${update_rc}" -eq 1 ]] && ! systemctl is-active --quiet ocis; then
    # No update is available, but a previous attempt may have deployed the
    # current release and then failed to start it: ocis-update records the
    # tag in the version marker before this script starts the binary, so a
    # plain retry would see "no update" and leave the service stopped.
    # Recover by starting the current binary.
    msg_info "No update available; starting ${APP} service"
    if ! systemctl start ocis; then
      msg_error "Failed to start ${APP}; check journalctl -u ocis."
      exit 1
    fi
    msg_ok "Started ${APP} service"
  elif [[ "${update_rc}" -ne 0 && "${update_rc}" -ne 1 ]]; then
    msg_error "Release check failed (exit ${update_rc}); not reporting success."
    exit "${update_rc}"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:9200${CL}"
echo -e "${INFO}${YW} The proxy binds loopback 127.0.0.1:9200 by default (self-signed certificate); to serve the LAN, set BOTH PROXY_HTTP_ADDR=<lan-address>:9200 and OCIS_URL=https://<lan-address>:9200 in /etc/ocis/ocis.env (OCIS_URL is the OIDC issuer - changing only the bind leaves logins pointing at localhost), restart ocis, or put a TLS reverse proxy in front with OCIS_URL set to its public URL.${CL}"
echo -e "${INFO}${YW} Admin user: admin - generated password in /etc/ocis/admin-password.txt (mode 0600) and in /etc/ocis/ocis.yaml.${CL}"

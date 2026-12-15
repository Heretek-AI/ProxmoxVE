#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cry-inc/dmarc-report-viewer

APP="DMARC Report Viewer"
var_tags="${var_tags:-mail;monitoring;security}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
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

  if [[ ! -f /etc/systemd/system/dmarc-report-viewer.service ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  if check_for_gh_release "dmarc-report-viewer" "cry-inc/dmarc-report-viewer"; then
    msg_info "Stopping Service"
    systemctl stop dmarc-report-viewer
    msg_ok "Stopped Service"

    msg_info "Backing up Configuration"
    cp /opt/dmarc-report-viewer/dmarc-report-viewer.env /opt/dmarc-report-viewer_env_backup 2>/dev/null || true
    msg_ok "Backed up Configuration"

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "dmarc-report-viewer" "cry-inc/dmarc-report-viewer" "prebuild" "latest" "/opt/dmarc-report-viewer" "linux-$(arch_resolve "x86_64" "aarch64").zip"

    if [[ ! -x /opt/dmarc-report-viewer/dmarc-report-viewer ]]; then
      BIN_PATH="$(find /opt/dmarc-report-viewer -name dmarc-report-viewer -type f | head -n 1)"
      if [[ -n "$BIN_PATH" && "$BIN_PATH" != "/opt/dmarc-report-viewer/dmarc-report-viewer" ]]; then
        mv "$BIN_PATH" /opt/dmarc-report-viewer/dmarc-report-viewer
      fi
    fi
    chmod +x /opt/dmarc-report-viewer/dmarc-report-viewer

    msg_info "Restoring Configuration"
    if [[ -f /opt/dmarc-report-viewer_env_backup ]]; then
      cp /opt/dmarc-report-viewer_env_backup /opt/dmarc-report-viewer/dmarc-report-viewer.env
      chmod 600 /opt/dmarc-report-viewer/dmarc-report-viewer.env
      rm -f /opt/dmarc-report-viewer_env_backup
    fi
    msg_ok "Restored Configuration"

    msg_info "Starting Service"
    systemctl start dmarc-report-viewer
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Before first use, set IMAP_HOST, IMAP_USER and IMAP_PASSWORD in /opt/dmarc-report-viewer/dmarc-report-viewer.env, then run: systemctl restart dmarc-report-viewer${CL}"
echo -e "${INFO}${YW} Web UI credentials are in ~/dmarc-report-viewer.creds${CL}"

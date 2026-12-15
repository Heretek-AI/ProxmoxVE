#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/AnalogJ/scrutiny

APP="Scrutiny"
var_tags="${var_tags:-monitoring;smart;storage}"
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

  if [[ ! -x /opt/scrutiny/bin/scrutiny-web || ! -x /opt/scrutiny/bin/scrutiny-collector-metrics ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "scrutiny" "AnalogJ/scrutiny"; then
    msg_info "Stopping ${APP} Services"
    systemctl stop scrutiny-collector.timer scrutiny-web
    msg_ok "Stopped ${APP} Services"

    msg_info "Backing Up Data"
    cp /opt/scrutiny/config/scrutiny.yaml /opt/scrutiny_scrutiny_yaml_backup 2>/dev/null || true
    cp /opt/scrutiny/config/collector.yaml /opt/scrutiny_collector_yaml_backup 2>/dev/null || true
    msg_ok "Backed Up Data"

    msg_info "Updating ${APP} ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/scrutiny-install-binaries "${CHECK_UPDATE_RELEASE#v}"; then
      msg_error "Failed to update ${APP}; restarting services."
      systemctl start scrutiny-web
      systemctl start scrutiny-collector.timer
      exit 1
    fi
    msg_ok "Updated ${APP} ${CHECK_UPDATE_RELEASE}"

    msg_info "Restoring Data"
    cp /opt/scrutiny_scrutiny_yaml_backup /opt/scrutiny/config/scrutiny.yaml 2>/dev/null || true
    cp /opt/scrutiny_collector_yaml_backup /opt/scrutiny/config/collector.yaml 2>/dev/null || true
    rm -f /opt/scrutiny_scrutiny_yaml_backup /opt/scrutiny_collector_yaml_backup
    msg_ok "Restored Data"

    msg_info "Starting ${APP} Services"
    systemctl start scrutiny-web
    systemctl start scrutiny-collector.timer
    msg_ok "Started ${APP} Services"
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
echo -e "${INFO}${YW} Config: /opt/scrutiny/config/scrutiny.yaml (InfluxDB credentials are stored there)${CL}"

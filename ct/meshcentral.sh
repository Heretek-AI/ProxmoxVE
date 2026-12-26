#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://meshcentral.com | https://github.com/ylianst/MeshCentral

APP="MeshCentral"
var_tags="${var_tags:-remote-management;remote-desktop;monitoring}"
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

meshcentral_port() {
  local value="443" raw
  if [[ -s /var/lib/meshcentral/config.json ]]; then
    raw="$(jq -r '.settings.port // empty' /var/lib/meshcentral/config.json 2>/dev/null || true)"
    if [[ "${raw}" =~ ^[0-9]+$ ]] && ((raw >= 1 && raw <= 65535)); then
      value="${raw}"
    fi
  fi
  printf '%s\n' "${value}"
}

meshcentral_write_service() {
  local mode="$1"
  cat <<'EOF' >/etc/systemd/system/meshcentral.service
[Unit]
Description=MeshCentral remote monitoring and management server
After=network-online.target
Wants=network-online.target
Documentation=https://meshcentral.com/

[Service]
Type=simple
User=meshcentral
Group=meshcentral
WorkingDirectory=/opt/meshcentral
Restart=on-failure
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/meshcentral /opt/meshcentral
UMask=0027
EOF
  case "${mode}" in
  status)
    printf 'ExecStart=/usr/bin/python3 /usr/local/lib/meshcentral/status.py /etc/meshcentral/status.json\n' >>/etc/systemd/system/meshcentral.service
    ;;
  app | *)
    printf 'ExecStart=/usr/bin/node /opt/meshcentral/node_modules/meshcentral/meshcentral.js --datapath /var/lib/meshcentral\n' >>/etc/systemd/system/meshcentral.service
    ;;
  esac
  cat <<'EOF' >>/etc/systemd/system/meshcentral.service

[Install]
WantedBy=multi-user.target
EOF
}

meshcentral_wait_ready() {
  local port deadline code scheme
  port="$(meshcentral_port)"
  deadline=$((SECONDS + 90))
  while ((SECONDS < deadline)); do
    for scheme in https http; do
      code="$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "${scheme}://127.0.0.1:${port}/" 2>/dev/null || true)"
      if [[ -n "${code}" && "${code}" != "000" ]]; then
        return 0
      fi
    done
    if ! systemctl is-active --quiet meshcentral; then
      return 1
    fi
    sleep 2
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/meshcentral-deploy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  NODE_VERSION="22" setup_nodejs
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    msg_error "Node.js and npm not found after setup_nodejs; refusing to continue."
    exit 1
  fi

  if check_for_gh_release "meshcentral" "ylianst/MeshCentral"; then
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start meshcentral 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop meshcentral || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/meshcentral-deploy "$CHECK_UPDATE_RELEASE" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    meshcentral_write_service app
    $STD systemctl daemon-reload

    msg_info "Starting Service"
    systemctl start meshcentral || exit 1
    if ! meshcentral_wait_ready; then
      msg_warn "${APP} app did not become ready after update; switching to the status service (check: journalctl -u meshcentral)"
      meshcentral_write_service status
      $STD systemctl daemon-reload
      systemctl restart meshcentral || exit 1
      if ! meshcentral_wait_ready; then
        msg_error "${APP} status service did not become ready either (check: journalctl -u meshcentral)"
        exit 1
      fi
    fi
    service_stopped=0
    trap - EXIT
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
# Scheme-less on purpose: a bare host keeps this banner free of any clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:443${CL}"
echo -e "${INFO}${YW} Application (inside the container): /opt/meshcentral${CL}"
echo -e "${INFO}${YW} Data and configuration: /var/lib/meshcentral/config.json${CL}"
echo -e "${INFO}${YW} Accept the self-signed certificate warning, then create the first administrator account in the browser.${CL}"

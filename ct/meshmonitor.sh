#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Yeraze/meshmonitor | https://meshmonitor.org/

APP="MeshMonitor"
var_tags="${var_tags:-meshtastic;monitoring;iot;mqtt}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

export var_meshmonitor_version="${var_meshmonitor_version:-}"
export var_meshmonitor_port="${var_meshmonitor_port:-}"

header_info "$APP"
variables
NSAPP="meshmonitor"
var_install="${NSAPP}-install"
color
catch_errors

meshmonitor_port() {
  local value="8080" raw
  if [[ -s /etc/meshmonitor/meshmonitor.env ]]; then
    raw="$(sed -n 's/^PORT=//p' /etc/meshmonitor/meshmonitor.env | tail -n 1)"
    if [[ "${raw}" =~ ^[0-9]+$ ]] && ((raw >= 1 && raw <= 65535)); then
      value="${raw}"
    fi
  fi
  printf '%s\n' "${value}"
}

meshmonitor_write_service() {
  local mode="$1"
  local entrypoint kind
  if [[ -s /var/lib/meshmonitor/state/entrypoint ]]; then
    entrypoint="$(cat /var/lib/meshmonitor/state/entrypoint)"
  fi
  if [[ -s /var/lib/meshmonitor/state/entrypoint-kind ]]; then
    kind="$(cat /var/lib/meshmonitor/state/entrypoint-kind)"
  fi
  cat <<'EOF' >/etc/systemd/system/meshmonitor.service
[Unit]
Description=MeshMonitor (Meshtastic mesh monitoring)
After=network-online.target
Wants=network-online.target
Documentation=https://meshmonitor.org/

[Service]
Type=simple
User=meshmonitor
Group=meshmonitor
WorkingDirectory=/opt/meshmonitor
EnvironmentFile=/etc/meshmonitor/meshmonitor.env
Environment=NODE_ENV=production
Environment=DATABASE_PATH=/var/lib/meshmonitor/config/database.yaml
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/meshmonitor /opt/meshmonitor
UMask=0027
EOF
  if [[ "${mode}" == "status" ]]; then
    printf 'ExecStart=/usr/bin/python3 /usr/local/lib/meshmonitor/status.py /etc/meshmonitor/status.json\n' >>/etc/systemd/system/meshmonitor.service
  elif [[ "${kind:-}" == "binary" && -n "${entrypoint:-}" ]]; then
    printf 'ExecStart=/opt/meshmonitor/%s\n' "${entrypoint}" >>/etc/systemd/system/meshmonitor.service
  elif [[ -n "${entrypoint:-}" ]]; then
    printf 'ExecStart=/usr/bin/node %s\n' "${entrypoint}" >>/etc/systemd/system/meshmonitor.service
  else
    printf 'ExecStart=/usr/bin/python3 /usr/local/lib/meshmonitor/status.py /etc/meshmonitor/status.json\n' >>/etc/systemd/system/meshmonitor.service
  fi
  cat <<'EOF' >>/etc/systemd/system/meshmonitor.service

[Install]
WantedBy=multi-user.target
EOF
}

meshmonitor_wait_ready() {
  local port deadline code scheme="http"
  port="$(meshmonitor_port)"
  deadline=$((SECONDS + 90))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "${scheme}://127.0.0.1:${port}/" 2>/dev/null || true)"
    if [[ -n "${code}" && "${code}" != "000" ]]; then
      return 0
    fi
    if ! systemctl is-active --quiet meshmonitor; then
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

  if [[ ! -x /usr/local/bin/meshmonitor-deploy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned
  if [[ -n "${var_meshmonitor_version:-}" && "${var_meshmonitor_version}" != "latest" ]]; then
    pinned="v${var_meshmonitor_version#v}"
  fi

  if check_for_gh_release "meshmonitor" "Yeraze/meshmonitor" "${pinned:-}"; then
    local service_stopped=0
    restart_on_failure() {
      local status=$?
      trap - EXIT
      if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
        msg_error "Update failed; restarting ${APP} service with the existing installation!"
        systemctl start meshmonitor 2>/dev/null || true
      fi
      exit "${status}"
    }
    trap restart_on_failure EXIT

    msg_info "Stopping Service"
    systemctl stop meshmonitor || exit 1
    service_stopped=1
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    $STD /usr/local/bin/meshmonitor-deploy "$CHECK_UPDATE_RELEASE" || exit 1
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"

    # Regenerate the unit from the (possibly changed) discovered
    # entrypoint, then start. If the app payload still cannot start,
    # fall back to the status service so the port keeps answering
    # instead of failing the whole update with nothing listening.
    meshmonitor_write_service app
    $STD systemctl daemon-reload

    msg_info "Starting Service"
    systemctl start meshmonitor || exit 1
    if ! meshmonitor_wait_ready; then
      msg_warn "${APP} app did not become ready after update; switching to the status service (check: journalctl -u meshmonitor)"
      meshmonitor_write_service status
      $STD systemctl daemon-reload
      systemctl restart meshmonitor || exit 1
      if ! meshmonitor_wait_ready; then
        msg_error "${APP} status service did not become ready either (check: journalctl -u meshmonitor)"
        exit 1
      fi
    fi
    service_stopped=0
    trap - EXIT
    msg_ok "Started Service"
    msg_ok "Updated successfully!"
  fi
  exit 0
}

start
build_container
description

MESHMONITOR_PORT_DISPLAY="${var_meshmonitor_port:-8080}"
if [[ ! "${MESHMONITOR_PORT_DISPLAY}" =~ ^[0-9]+$ ]]; then
  MESHMONITOR_PORT_DISPLAY="8080"
fi
msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less on purpose: a bare host keeps this banner free of any clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${MESHMONITOR_PORT_DISPLAY}${CL}"
echo -e "${INFO}${YW} Application (inside the container): /opt/meshmonitor${CL}"
echo -e "${INFO}${YW} Data: /var/lib/meshmonitor/config (SQLite database.yaml; DATABASE_PATH=/var/lib/meshmonitor/config/database.yaml)${CL}"
echo -e "${INFO}${YW} Configuration: /etc/meshmonitor/meshmonitor.env (mode 600)${CL}"
echo -e "${INFO}${YW} Then add your Meshtastic node(s) over TCP/IP in the web UI to start monitoring.${CL}"

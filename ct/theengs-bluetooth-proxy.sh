#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theengs/gateway

APP="Theengs Bluetooth Proxy"
var_tags="${var_tags:-smarthome;bluetooth;mqtt}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"
var_mqtt_host="${var_mqtt_host:-127.0.0.1}"
var_mqtt_port="${var_mqtt_port:-1883}"
var_mqtt_user="${var_mqtt_user:-}"
var_mqtt_pass="${var_mqtt_pass:-}"
var_status_port="${var_status_port:-8091}"
export var_mqtt_host var_mqtt_port var_mqtt_user var_mqtt_pass var_status_port

header_info "$APP"
variables
# Guarantee the slug matches
# install/theengs-bluetooth-proxy-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="theengs-bluetooth-proxy"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/theengs-bluetooth-proxy/venv/bin/python ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "theengs-bluetooth-proxy" "theengs/gateway"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local version="${release#v}"
    local stage
    stage="$(mktemp -d /opt/theengs-bluetooth-proxy/.venv-stage.XXXXXX)"

    # Build and run-check the replacement venv BEFORE stopping the
    # service: any failure here leaves the running installation
    # completely untouched. Upstream tags are v-prefixed (e.g. v1.8.0);
    # the PyPI package version drops the "v".
    UV_PYTHON_INSTALL_DIR="/opt/theengs-bluetooth-proxy/uv-python" PYTHON_VERSION="3.13" setup_uv
    msg_info "Building ${APP} ${version} in a staging venv"
    if ! UV_PYTHON_INSTALL_DIR="/opt/theengs-bluetooth-proxy/uv-python" $STD uv venv --clear "${stage}" || ! $STD uv pip install -p "${stage}/bin/python" "TheengsGateway==${version}"; then
      msg_error "Failed to build ${APP} ${version} - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    if ! "${stage}/bin/python" -m TheengsGateway -h >/dev/null 2>&1; then
      msg_error "Built ${APP} ${version} does not run - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    msg_ok "Built and verified ${APP} ${version}"

    # The replacement is validated; only now stop the service for the
    # swap. The venv is invoked as `python -m TheengsGateway`, so the
    # directory swap is safe (no shebang paths embedded in launchers).
    local was_active=0
    local status_was_active=0
    if systemctl is-active --quiet theengs-bluetooth-proxy; then
      was_active=1
    fi
    if systemctl is-active --quiet theengs-bluetooth-proxy-status; then
      status_was_active=1
    fi
    msg_info "Stopping Service"
    systemctl stop theengs-bluetooth-proxy
    msg_ok "Stopped Service"

    rm -rf /opt/theengs-bluetooth-proxy/venv.prev
    if ! mv /opt/theengs-bluetooth-proxy/venv /opt/theengs-bluetooth-proxy/venv.prev || ! mv "${stage}" /opt/theengs-bluetooth-proxy/venv; then
      msg_error "Failed to swap in updated ${APP} venv - restoring previous venv"
      if [[ ! -d /opt/theengs-bluetooth-proxy/venv && -d /opt/theengs-bluetooth-proxy/venv.prev ]]; then
        mv /opt/theengs-bluetooth-proxy/venv.prev /opt/theengs-bluetooth-proxy/venv || true
      fi
      rm -rf "${stage}"
      if [[ "${was_active}" -eq 1 ]]; then
        systemctl start theengs-bluetooth-proxy
      fi
      exit 1
    fi
    if ! /opt/theengs-bluetooth-proxy/venv/bin/python -m TheengsGateway -h >/dev/null 2>&1; then
      msg_error "Updated ${APP} venv does not run - restoring previous venv"
      rm -rf /opt/theengs-bluetooth-proxy/venv
      mv /opt/theengs-bluetooth-proxy/venv.prev /opt/theengs-bluetooth-proxy/venv
      if [[ "${was_active}" -eq 1 ]]; then
        systemctl start theengs-bluetooth-proxy
      fi
      exit 1
    fi
    msg_ok "Updated ${APP}"

    if [[ "${was_active}" -eq 1 ]]; then
      msg_info "Starting Service"
      systemctl start theengs-bluetooth-proxy
      msg_ok "Started Service"
      # Bounded startup check; the service is Restart=always, so a
      # transient exit is retried automatically. Keep venv.prev until
      # the service proves it stays up; on failure restore the old venv.
      local healthy=0
      local attempt
      for attempt in $(seq 1 15); do
        if systemctl is-active --quiet theengs-bluetooth-proxy; then
          healthy=1
          break
        fi
        sleep 2
      done
      if [[ "${healthy}" != "1" ]]; then
        msg_error "Updated ${APP} failed to start - restoring previous venv"
        systemctl stop theengs-bluetooth-proxy >/dev/null 2>&1 || true
        rm -rf /opt/theengs-bluetooth-proxy/venv
        mv /opt/theengs-bluetooth-proxy/venv.prev /opt/theengs-bluetooth-proxy/venv || true
        if [[ -d /opt/theengs-bluetooth-proxy/venv ]]; then
          systemctl start theengs-bluetooth-proxy || true
        fi
        exit 1
      fi
    else
      msg_ok "Service was not running and stays stopped (it is enabled and starts on the next container reboot, even without a Bluetooth adapter)"
    fi
    if [[ "${status_was_active}" -eq 1 ]]; then
      systemctl restart theengs-bluetooth-proxy-status || true
    fi
    rm -rf /opt/theengs-bluetooth-proxy/venv.prev
    printf '%s\n' "${release}" >"$HOME/.theengs-bluetooth-proxy"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Status page (localhost only, inside the container): http://127.0.0.1:8091/ - upstream has no web UI, the gateway publishes BLE sensors to MQTT.${CL}"
echo -e "${INFO}${YW} Edit /etc/theengs-bluetooth-proxy.env (MQTT broker, user/pass) then restart:${CL}"
echo -e "${TAB}systemctl restart theengs-bluetooth-proxy${CL}"
echo -e "${INFO}${YW} A Bluetooth adapter must be available to this container; USB passthrough to an LXC does not work (the kernel rejects Bluetooth sockets outside the initial network namespace) - run it in a VM with the dongle passed through, see the notes on the website.${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u theengs-bluetooth-proxy -f${CL}"

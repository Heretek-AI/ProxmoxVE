#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/theengs/gateway

APP="Theengs Gateway"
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
export var_mqtt_host var_mqtt_port var_mqtt_user var_mqtt_pass

header_info "$APP"
variables
# Guarantee the slug matches install/theengs-gateway-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="theengs-gateway"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/theengs-gateway/venv/bin/python ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "theengs-gateway" "theengs/gateway"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local version="${release#v}"
    local stage
    stage="$(mktemp -d /opt/theengs-gateway/.venv-stage.XXXXXX)"

    # Build and run-check the replacement venv BEFORE stopping the
    # service: any failure here leaves the running installation
    # completely untouched. Upstream tags are v-prefixed (e.g. v1.8.0);
    # the PyPI package version drops the "v".
    UV_PYTHON_INSTALL_DIR="/opt/theengs-gateway/uv-python" PYTHON_VERSION="3.13" setup_uv
    msg_info "Building ${APP} ${version} in a staging venv"
    if ! UV_PYTHON_INSTALL_DIR="/opt/theengs-gateway/uv-python" $STD uv venv --clear "${stage}" || ! $STD uv pip install -p "${stage}/bin/python" "TheengsGateway==${version}"; then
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
    if systemctl is-active --quiet theengs-gateway; then
      was_active=1
    fi
    msg_info "Stopping Service"
    systemctl stop theengs-gateway
    msg_ok "Stopped Service"

    rm -rf /opt/theengs-gateway/venv.prev
    if ! mv /opt/theengs-gateway/venv /opt/theengs-gateway/venv.prev || ! mv "${stage}" /opt/theengs-gateway/venv; then
      msg_error "Failed to swap in updated ${APP} venv - restoring previous venv"
      if [[ ! -d /opt/theengs-gateway/venv && -d /opt/theengs-gateway/venv.prev ]]; then
        mv /opt/theengs-gateway/venv.prev /opt/theengs-gateway/venv || true
      fi
      rm -rf "${stage}"
      if [[ "${was_active}" -eq 1 ]]; then
        systemctl start theengs-gateway
      fi
      exit 1
    fi
    if ! /opt/theengs-gateway/venv/bin/python -m TheengsGateway -h >/dev/null 2>&1; then
      msg_error "Updated ${APP} venv does not run - restoring previous venv"
      rm -rf /opt/theengs-gateway/venv
      mv /opt/theengs-gateway/venv.prev /opt/theengs-gateway/venv
      if [[ "${was_active}" -eq 1 ]]; then
        systemctl start theengs-gateway
      fi
      exit 1
    fi
    msg_ok "Updated ${APP}"

    if [[ "${was_active}" -eq 1 ]]; then
      msg_info "Starting Service"
      systemctl start theengs-gateway
      msg_ok "Started Service"
      # Bounded startup check: keep venv.prev and the prior version
      # marker until the configured service proves it starts. A failed
      # start restores the previous venv and marker so a retry is real.
      local healthy=0
      local attempt
      for attempt in $(seq 1 15); do
        if systemctl is-active --quiet theengs-gateway; then
          healthy=1
          break
        fi
        sleep 2
      done
      if [[ "${healthy}" != "1" ]]; then
        msg_error "Updated ${APP} failed to start - restoring previous venv"
        systemctl stop theengs-gateway >/dev/null 2>&1 || true
        rm -rf /opt/theengs-gateway/venv
        mv /opt/theengs-gateway/venv.prev /opt/theengs-gateway/venv || true
        if [[ -d /opt/theengs-gateway/venv ]]; then
          systemctl start theengs-gateway || true
        fi
        exit 1
      fi
    else
      msg_ok "Service was not running and stays stopped (it is enabled and starts on the next container reboot, even without a Bluetooth adapter)"
    fi
    rm -rf /opt/theengs-gateway/venv.prev
    printf '%s\n' "${release}" >"$HOME/.theengs-gateway"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} No web interface - Theengs Gateway bridges BLE sensors to MQTT.${CL}"
echo -e "${INFO}${YW} Edit /opt/theengs-gateway/theengsgw.conf (MQTT broker, topics) then restart:${CL}"
echo -e "${TAB}systemctl restart theengs-gateway${CL}"
echo -e "${INFO}${YW} A Bluetooth adapter must be available to this container; USB passthrough to an LXC does not work (the kernel rejects Bluetooth sockets outside the initial network namespace) - see the Theengs Gateway notes on the website for supported host-side steps.${CL}"
echo -e "${INFO}${YW} The service is enabled but left stopped by the installer; it starts on the next container reboot, even without a Bluetooth adapter. Once an adapter is available, restart it with:${CL}"
echo -e "${TAB}systemctl restart theengs-gateway${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u theengs-gateway -f${CL}"

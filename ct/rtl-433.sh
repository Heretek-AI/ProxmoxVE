#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/merbanan/rtl_433

APP="RTL-433"
var_tags="${var_tags:-radio;sdr;mqtt;iot}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_mqtt_broker="${var_mqtt_broker:-mqtt://127.0.0.1:1883}"
export var_mqtt_broker

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/rtl-433/rtl_433 ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "rtl-433" "merbanan/rtl_433"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local asset="rtl_433-rtlsdr-openssl3-Linux-$(uname -m | sed -e 's/x86_64/amd64/' -e 's/aarch64/arm64/')-${release}.zip"
    local base_url="https://github.com/merbanan/rtl_433/releases/download/${release}"
    local tmpdir stage expected actual
    tmpdir="$(mktemp -d)"
    stage="$(mktemp -d /opt/.rtl-433-new.XXXXXX)"

    # Download, verify, unpack and run-check the replacement BEFORE
    # stopping the service: any failure here leaves the running service
    # and the working binary completely untouched.
    msg_info "Downloading ${APP} ${release}"
    if ! curl -fsSL --proto '=https' -o "${tmpdir}/${asset}" "${base_url}/${asset}"; then
      msg_error "Failed to download ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}"
      exit 1
    fi
    msg_ok "Downloaded ${APP} ${release}"

    msg_info "Verifying SHA256 checksum"
    if ! expected="$(curl -fsSL --proto '=https' "https://api.github.com/repos/merbanan/rtl_433/releases/tags/${release}" | jq -r --arg asset "${asset}" '.assets[] | select(.name == $asset) | .digest | sub("^sha256:"; "")')"; then
      msg_error "Failed to fetch SHA256 digest for ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}"
      exit 1
    fi
    actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
    if [[ -z "${expected}" || "${expected}" != "${actual}" ]]; then
      msg_error "SHA256 mismatch for ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}"
      exit 1
    fi
    msg_ok "Verified SHA256 checksum"

    msg_info "Updating ${APP}"
    if ! unzip -q "${tmpdir}/${asset}" -d "${stage}"; then
      msg_error "Failed to unpack ${asset} - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}"
      exit 1
    fi
    if [[ ! -x "${stage}/rtl_433" ]]; then
      msg_error "Unpacked archive contains no rtl_433 binary - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}"
      exit 1
    fi
    # The upstream Linux binary links against librtlsdr.so.2 (built on Ubuntu
    # 24.04); Debian 13 ships SONAME librtlsdr.so.0 with the same symbols.
    # Rewrite the DT_NEEDED entry in place (same byte length).
    sed -i 's/librtlsdr\.so\.2/librtlsdr.so.0/' "${stage}/rtl_433"
    chmod +x "${stage}/rtl_433"
    if ! "${stage}/rtl_433" -V >/dev/null 2>&1; then
      msg_error "Updated ${APP} binary does not run - aborting update, existing installation untouched"
      rm -rf "${tmpdir}" "${stage}"
      exit 1
    fi

    # The replacement is validated; only now stop the service for the swap.
    msg_info "Stopping Service"
    systemctl stop rtl-433 || true
    systemctl stop rtl-433-status || true
    msg_ok "Stopped Service"

    # Guard the whole copy step: under set -e a failing cp in
    # `cp ... && chmod ...` does not abort (cp is not the last command
    # in the list), which would move a partial .new over the working
    # binary. Rename only after copy+chmod both succeed; on failure
    # drop .new and restart the previous service on the old binary.
    if ! cp "${stage}/rtl_433" "/opt/rtl-433/rtl_433.new" || ! chmod +x "/opt/rtl-433/rtl_433.new"; then
      msg_error "Failed to stage updated ${APP} binary - aborting update, existing binary untouched"
      rm -f /opt/rtl-433/rtl_433.new
      rm -rf "${tmpdir}" "${stage}"
      systemctl start rtl-433 2>/dev/null || true
      systemctl start rtl-433-status 2>/dev/null || true
      exit 1
    fi
    if ! mv "/opt/rtl-433/rtl_433.new" "/opt/rtl-433/rtl_433"; then
      msg_error "Failed to install updated ${APP} binary - aborting update, existing binary untouched"
      rm -f /opt/rtl-433/rtl_433.new
      rm -rf "${tmpdir}" "${stage}"
      systemctl start rtl-433 2>/dev/null || true
      systemctl start rtl-433-status 2>/dev/null || true
      exit 1
    fi
    printf '%s\n' "${release}" >"$HOME/.rtl-433"
    rm -rf "${tmpdir}" "${stage}"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start rtl-433 2>/dev/null || true
    systemctl start rtl-433-status || exit 1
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
echo -e "${INFO}${YW} Status page (port 8383):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8383${CL}"
echo -e "${INFO}${YW} Edit /opt/rtl-433/rtl_433.conf (frequency, MQTT broker) then restart:${CL}"
echo -e "${TAB}systemctl restart rtl-433${CL}"
echo -e "${INFO}${YW} An RTL-SDR dongle must be passed through to this unprivileged LXC${CL}"
echo -e "${INFO}${YW} (see the RTL-433 notes on the website for the host-side steps).${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u rtl-433 -f${CL}"

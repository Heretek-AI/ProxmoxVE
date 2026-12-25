#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/markqvist/Reticulum

APP="Reticulum"
var_tags="${var_tags:-network;mesh;reticulum}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_reticulum_port="${var_reticulum_port:-4242}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/reticulum/venv/bin/rnsd ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # The "reticulum-version" slug makes check_for_gh_release read
  # $HOME/.reticulum-version. It must not read $HOME/.reticulum:
  # Reticulum itself owns that path as its default config directory,
  # and a regular file there would break local runs as root.
  if check_for_gh_release "reticulum-version" "markqvist/Reticulum"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local version="${release#v}"
    [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      msg_error "Unexpected ${APP} release tag: ${release}"
      exit 1
    }
    local stage
    stage="$(mktemp -d /opt/reticulum/.venv-stage.XXXXXX)"

    # Build and run-check the replacement venv BEFORE stopping the
    # service: any failure here leaves the running installation
    # completely untouched. Upstream tags are bare versions (e.g.
    # 1.6.2) and the PyPI package is "rns" at the same version.
    UV_PYTHON_INSTALL_DIR="/opt/reticulum/uv-python" PYTHON_VERSION="3.13" setup_uv
    msg_info "Building ${APP} ${version} in a staging venv"
    if ! UV_PYTHON_INSTALL_DIR="/opt/reticulum/uv-python" $STD uv venv --clear "${stage}" || ! $STD uv pip install -p "${stage}/bin/python" "rns==${version}"; then
      msg_error "Failed to build ${APP} ${version} - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    if ! "${stage}/bin/rnsd" --version >/dev/null 2>&1; then
      msg_error "Built ${APP} ${version} does not run - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    msg_ok "Built and verified ${APP} ${version}"

    # The replacement is validated; only now stop the service for the
    # swap. The configuration in /etc/reticulum is never touched.
    local was_active=0
    if systemctl is-active --quiet reticulum; then
      was_active=1
    fi
    msg_info "Stopping Service"
    systemctl stop reticulum
    msg_ok "Stopped Service"

    rm -rf /opt/reticulum/venv.prev
    if ! mv /opt/reticulum/venv /opt/reticulum/venv.prev || ! mv "${stage}" /opt/reticulum/venv; then
      msg_error "Failed to swap in updated ${APP} venv - restoring previous venv"
      if [[ ! -d /opt/reticulum/venv && -d /opt/reticulum/venv.prev ]]; then
        mv /opt/reticulum/venv.prev /opt/reticulum/venv || true
      fi
      rm -rf "${stage}"
      if [[ "${was_active}" -eq 1 ]]; then
        systemctl start reticulum
      fi
      exit 1
    fi
    if ! /opt/reticulum/venv/bin/rnsd --version >/dev/null 2>&1; then
      msg_error "Updated ${APP} venv does not run - restoring previous venv"
      rm -rf /opt/reticulum/venv
      mv /opt/reticulum/venv.prev /opt/reticulum/venv
      if [[ "${was_active}" -eq 1 ]]; then
        systemctl start reticulum
      fi
      exit 1
    fi
    msg_ok "Updated ${APP}"

    if [[ "${was_active}" -eq 1 ]]; then
      msg_info "Starting Service"
      systemctl start reticulum
      msg_ok "Started Service"
      # Bounded startup check: keep venv.prev and the prior version
      # marker until the configured service proves it starts. A failed
      # start restores the previous venv and marker so a retry is real.
      local healthy=0
      local attempt
      for attempt in $(seq 1 15); do
        if systemctl is-active --quiet reticulum; then
          healthy=1
          break
        fi
        sleep 2
      done
      if [[ "${healthy}" != "1" ]]; then
        msg_error "Updated ${APP} failed to start - restoring previous venv"
        systemctl stop reticulum >/dev/null 2>&1 || true
        rm -rf /opt/reticulum/venv
        mv /opt/reticulum/venv.prev /opt/reticulum/venv || true
        if [[ -d /opt/reticulum/venv ]]; then
          systemctl start reticulum || true
        fi
        exit 1
      fi
    else
      msg_ok "Service was not running and stays stopped"
    fi
    rm -rf /opt/reticulum/venv.prev
    printf '%s\n' "${release}" >"$HOME/.reticulum-version"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} transport node setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} No web interface - this node accepts Reticulum peers on TCP port ${var_reticulum_port} (plus AutoInterface LAN discovery).${CL}"
echo -e "${INFO}${YW} From another Reticulum host, add a TCPClientInterface with target_host=${IP} and target_port=${var_reticulum_port}, or reach it via AutoInterface on the same LAN.${CL}"
echo -e "${INFO}${YW} Edit /etc/reticulum/config (interfaces, transport), then restart:${CL}"
echo -e "${TAB}systemctl restart reticulum${CL}"
echo -e "${INFO}${YW} Status: rnstatus${CL}"
echo -e "${INFO}${YW} Logs: tail -f /etc/reticulum/logfile  (rnsd --service logs to file, not the journal)${CL}"

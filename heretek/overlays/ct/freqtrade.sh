#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/freqtrade/freqtrade

APP="Freqtrade"
var_tags="${var_tags:-finance;trading;bots;cryptocurrency}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/freqtrade-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="freqtrade"
var_install="${NSAPP}-install"
color
catch_errors

# Freqtrade update recovery for the /usr/bin/update path: the updater
# below builds and verifies the replacement venv BEFORE stopping the
# service, and rolls back to the previous venv if the swapped-in one
# fails its --version or API-ping checks. This EXIT handler is the
# second line of defence: if this script fails after the service was
# stopped for the swap, it starts the service again. Core's on_exit
# ends with exit, so it must run last; prime $? with the captured
# code before calling it.
_ft_was_active=0
_ft_service_stopped=0
ft_restart_service_on_exit() {
  if [[ "$_ft_service_stopped" == "1" && "$_ft_was_active" == "1" ]]; then
    systemctl start freqtrade >/dev/null 2>&1 || true
    _ft_service_stopped=0
  fi
}
ft_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  ft_restart_service_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/freqtrade/venv/bin/freqtrade ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'ft_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped.
  _ft_was_active=0
  if systemctl is-active --quiet freqtrade; then
    _ft_was_active=1
  fi

  if check_for_gh_release "freqtrade" "freqtrade/freqtrade"; then
    local release="${CHECK_UPDATE_RELEASE}"
    local version="${release#v}"
    if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
      msg_error "Unexpected Freqtrade release tag '${release}' - aborting update, existing installation untouched"
      exit 1
    fi

    local stage
    stage="$(mktemp -d /opt/freqtrade/.venv-stage.XXXXXX)"

    # Build and run-check the replacement venv BEFORE stopping the
    # service: any failure here leaves the running installation
    # completely untouched. Upstream Freqtrade tags carry no "v"
    # prefix (e.g. 2026.11) and the PyPI package version matches.
    UV_PYTHON_INSTALL_DIR="/opt/freqtrade/uv-python" PYTHON_VERSION="3.13" setup_uv
    msg_info "Building ${APP} ${version} in a staging venv"
    if ! UV_PYTHON_INSTALL_DIR="/opt/freqtrade/uv-python" $STD uv venv --clear "${stage}" ||
      ! $STD uv pip install -p "${stage}/bin/python" "freqtrade==${version}"; then
      msg_error "Failed to build ${APP} ${version} - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    if ! "${stage}/bin/freqtrade" --version >/dev/null 2>&1; then
      msg_error "Built ${APP} ${version} does not run - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    # FreqUI static files live inside the venv and are fetched by
    # upstream's own install-ui command from the freqtrade/frequi
    # release; a failure here also leaves the old installation intact.
    if ! $STD "${stage}/bin/freqtrade" install-ui >/dev/null 2>&1; then
      msg_error "Failed to install FreqUI for ${APP} ${version} - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    # Offline validation of the existing config + strategy against
    # the new code (no exchange connection is made by this command).
    if ! runuser -u freqtrade -- env HOME=/opt/freqtrade "${stage}/bin/freqtrade" list-strategies --config /opt/freqtrade/user_data/config.json >/dev/null 2>&1; then
      msg_error "Existing Freqtrade configuration does not validate against ${version} - aborting update, existing installation untouched"
      rm -rf "${stage}"
      exit 1
    fi
    msg_ok "Built and verified ${APP} ${version}"

    # The replacement is validated; only now stop the service for
    # the swap. Config, strategies and the trades database live in
    # /opt/freqtrade/user_data, outside the venv, and are preserved.
    if [[ "${_ft_was_active}" -eq 1 ]]; then
      msg_info "Stopping Service"
      systemctl stop freqtrade
      _ft_service_stopped=1
      msg_ok "Stopped Service"
    fi

    rm -rf /opt/freqtrade/venv.prev
    if ! mv /opt/freqtrade/venv /opt/freqtrade/venv.prev || ! mv "${stage}" /opt/freqtrade/venv; then
      msg_error "Failed to swap in updated ${APP} venv - restoring previous venv"
      if [[ ! -d /opt/freqtrade/venv && -d /opt/freqtrade/venv.prev ]]; then
        mv /opt/freqtrade/venv.prev /opt/freqtrade/venv || true
      fi
      rm -rf "${stage}"
      if [[ "${_ft_was_active}" -eq 1 ]]; then
        systemctl start freqtrade || true
        _ft_service_stopped=0
      fi
      exit 1
    fi
    if ! /opt/freqtrade/venv/bin/freqtrade --version >/dev/null 2>&1; then
      msg_error "Updated ${APP} venv does not run - restoring previous venv"
      rm -rf /opt/freqtrade/venv
      mv /opt/freqtrade/venv.prev /opt/freqtrade/venv
      if [[ "${_ft_was_active}" -eq 1 ]]; then
        systemctl start freqtrade || true
        _ft_service_stopped=0
      fi
      exit 1
    fi
    msg_ok "Updated ${APP}"

    if [[ "${_ft_was_active}" -eq 1 ]]; then
      msg_info "Starting Service"
      systemctl start freqtrade
      _ft_service_stopped=0
      msg_ok "Started Service"
      # Bounded startup check: keep venv.prev until the REST API
      # answers /ping. A bot that cannot reach its configured
      # exchange (for example a geo-blocked Binance) exits before
      # the API comes up on both versions; rolling back then still
      # restores the last known-good venv. See the catalogue notes.
      local healthy=0
      local attempt
      for attempt in $(seq 1 30); do
        if curl -fsS --max-time 3 http://127.0.0.1:8080/api/v1/ping 2>/dev/null | grep -q pong; then
          healthy=1
          break
        fi
        sleep 2
      done
      if [[ "${healthy}" != "1" ]]; then
        msg_error "Updated ${APP} API did not answer - restoring previous venv (check journalctl -u freqtrade; the configured exchange may be unreachable from this container)"
        systemctl stop freqtrade >/dev/null 2>&1 || true
        rm -rf /opt/freqtrade/venv
        mv /opt/freqtrade/venv.prev /opt/freqtrade/venv || true
        if [[ -d /opt/freqtrade/venv ]]; then
          systemctl start freqtrade || true
        fi
        exit 1
      fi
    else
      msg_ok "Service was not running and stays stopped"
    fi
    rm -rf /opt/freqtrade/venv.prev
    printf '%s\n' "${release}" >"$HOME/.freqtrade"
    printf '%s\n' "${version}" >/opt/freqtrade/VERSION
    chown freqtrade:freqtrade /opt/freqtrade/VERSION
    msg_ok "Updated successfully!"
    msg_custom "⚠️" "${YW}" "Back up /opt/freqtrade/user_data (config.json holds the API/JWT secrets and tradesv3.sqlite the trade history) before updating; see the Freqtrade catalogue notes."
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access FreqUI and the REST API using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} Dry-run only: no exchange keys are configured and no real orders are placed. API login (generated, mode 600): /root/freqtrade-credentials${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u freqtrade -f${CL}"

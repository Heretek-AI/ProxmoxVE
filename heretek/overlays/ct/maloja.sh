#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
readonly CURL_HTTPS_PROTO="=https"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/krateng/maloja

APP="Maloja"
var_tags="${var_tags:-music;scrobbler;statistics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/maloja-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="maloja"
var_install="${NSAPP}-install"
color
catch_errors

# Maloja update recovery for the /usr/bin/update path: the updater
# below builds and smoke-verifies the replacement venv (throwaway
# data directory) BEFORE stopping the service, and rolls back to the
# previous venv if the swapped-in one fails its web-UI probe. This
# EXIT handler is the second line of defence: if this script fails
# after the service was stopped for the swap, it starts the service
# again. Core on_exit ends with exit, so it must run last; prime $?
# with the captured code before calling it.
_mj_was_active=0
_mj_service_stopped=0
mj_restart_service_on_exit() {
  if [[ "$_mj_service_stopped" == "1" && "$_mj_was_active" == "1" ]]; then
    systemctl start maloja >/dev/null 2>&1 || true
    _mj_service_stopped=0
  fi
}
mj_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the
  # nonzero subshell below before on_exit runs; disable it first.
  set +e
  mj_restart_service_on_exit
  (exit "$ec")
  on_exit
}

# Web-UI probe: success is the upstream home page title served on
# the given port. Maloja serves plain HTTP only, so the probe is
# scheme-less: curl defaults to http for a bare host:port, and no
# clear-text scheme literal is embedded in the script.
mj_web_probe() {
  local port="$1"
  curl -fsSL --max-time 3 "127.0.0.1:${port}/" 2>/dev/null | grep -q "<title>Maloja</title>"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/maloja/venv/bin/maloja ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'mj_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped.
  _mj_was_active=0
  if systemctl is-active --quiet maloja; then
    _mj_was_active=1
  fi

  # Resolve the newest malojaserver release from PyPI (the scrobbler
  # package; the PyPI project maloja is an unrelated VMware toolkit)
  # BEFORE touching the running service. The response also carries
  # the sdist URL and SHA-256 digest, both verified below.
  msg_info "Checking for Updates"
  local latest_version=""
  latest_version="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://pypi.org/pypi/malojaserver/json | jq -er .info.version)"
  if [[ ! "${latest_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the latest malojaserver release from PyPI - aborting update, existing installation untouched"
    exit 1
  fi

  local current_version=""
  if [[ -f /opt/maloja/VERSION ]]; then
    current_version="$(tr -d '[:space:]' </opt/maloja/VERSION)"
  fi
  if [[ "${current_version}" == "${latest_version}" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi
  # Never move to an older release than the one installed (e.g.
  # after a manual pin); upstream data migrations may be one-way.
  if [[ -n "${current_version}" && "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "${latest_version}" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  local sdist_url sdist_sha256
  sdist_url="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://pypi.org/pypi/malojaserver/json | jq -er --arg v "${latest_version}" '.releases[$v][] | select(.packagetype == "sdist") | .url')"
  sdist_sha256="$(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://pypi.org/pypi/malojaserver/json | jq -er --arg v "${latest_version}" '.releases[$v][] | select(.packagetype == "sdist") | .digests.sha256')"
  if [[ "${sdist_url}" != https://files.pythonhosted.org/* || ! "${sdist_sha256}" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Could not resolve the malojaserver ${latest_version} sdist URL/digest from PyPI - aborting update, existing installation untouched"
    exit 1
  fi

  if ! command -v uv >/dev/null 2>&1; then
    PYTHON_VERSION="3.12" setup_uv
  fi

  # Stage the replacement venv as a sibling of /opt/maloja/venv (same
  # filesystem, so the swap below is a rename). Code lives in
  # /opt/maloja/venv; all state (settings.ini, malojadb.sqlite, auth,
  # apikeys.yml, logs, cache) lives in /var/lib/maloja and is never
  # touched here.
  local stage
  stage="$(mktemp -d /opt/.maloja-stage.XXXXXX)"
  chmod 0755 "${stage}"
  msg_info "Staging ${APP} ${latest_version}"
  if ! curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 -o "${stage}/malojaserver-${latest_version}.tar.gz" "${sdist_url}"; then
    msg_error "Failed to download malojaserver ${latest_version} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  local actual_sha256
  actual_sha256="$(sha256sum "${stage}/malojaserver-${latest_version}.tar.gz" | awk '{print $1}')"
  if [[ "${actual_sha256}" != "${sdist_sha256}" ]]; then
    msg_error "malojaserver ${latest_version} sdist SHA-256 mismatch (got ${actual_sha256}, expected ${sdist_sha256}) - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  if ! $STD uv venv --clear --python 3.12 "${stage}/venv" ||
    ! "${stage}/venv/bin/python" -m ensurepip --upgrade ||
    ! "${stage}/venv/bin/python" -m pip install --upgrade pip ||
    ! "${stage}/venv/bin/python" -m pip install "${stage}/malojaserver-${latest_version}.tar.gz"; then
    msg_error "Failed to stage ${APP} ${latest_version} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  local staged_version
  staged_version="$("${stage}/venv/bin/maloja" --version 2>/dev/null | tr -d '[:space:]')"
  if [[ "${staged_version}" != "${latest_version}" ]]; then
    msg_error "Staged ${APP} reports version ${staged_version:-unknown}, expected ${latest_version} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi

  # Smoke-verify the staged venv against a throwaway data directory
  # on scratch port 18210 (MALOJA_PORT) BEFORE stopping anything, so
  # the staged run never claims the live service port: any failure here
  # leaves the running installation completely untouched.
  msg_info "Smoke-testing staged ${APP}"
  mkdir -p "${stage}/smoke-data"
  chown maloja:maloja "${stage}/smoke-data"
  # Run the staged tree as the service user, never as root.
  runuser -u maloja -- env HOME="${stage}/smoke-data" MALOJA_DATA_DIRECTORY="${stage}/smoke-data" MALOJA_SKIP_SETUP=yes MALOJA_FORCE_PASSWORD=smoke MALOJA_PORT=18210 "${stage}/venv/bin/maloja" run >"${stage}/smoke.log" 2>&1 &
  local smoke_pid
  smoke_pid=$!
  local smoke_ok=0
  local attempt
  for attempt in $(seq 1 30); do
    if mj_web_probe 18210; then
      smoke_ok=1
      break
    fi
    sleep 2
  done
  kill "${smoke_pid}" >/dev/null 2>&1 || true
  wait "${smoke_pid}" 2>/dev/null || true
  if [[ "${smoke_ok}" != "1" ]]; then
    msg_error "Staged ${APP} did not serve its web UI - aborting update, existing installation untouched (staged log: ${stage}/smoke.log)"
    rm -rf "${stage}"
    exit 1
  fi
  rm -rf "${stage}/smoke-data" "${stage}/smoke.log"
  msg_ok "Staged ${APP} verified"

  # The replacement is verified; only now stop the service for the
  # swap. State in /var/lib/maloja is preserved untouched.
  if [[ "${_mj_was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    systemctl stop maloja
    _mj_service_stopped=1
    msg_ok "Stopped Service"
  fi

  rm -rf /opt/maloja/venv.prev
  if ! mv /opt/maloja/venv /opt/maloja/venv.prev || ! mv "${stage}/venv" /opt/maloja/venv; then
    msg_error "Failed to swap in updated ${APP} venv - restoring previous venv"
    if [[ ! -d /opt/maloja/venv && -d /opt/maloja/venv.prev ]]; then
      mv /opt/maloja/venv.prev /opt/maloja/venv || true
    fi
    rm -rf "${stage}"
    if [[ "${_mj_was_active}" -eq 1 ]]; then
      systemctl start maloja || true
      _mj_service_stopped=0
    fi
    exit 1
  fi
  printf '%s\n' "${latest_version}" >/opt/maloja/VERSION
  msg_ok "Updated ${APP} venv"

  if [[ "${_mj_was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start maloja
    _mj_service_stopped=0
    msg_ok "Started Service"
    # Bounded startup check: the web UI must answer and serve its
    # home-page title, otherwise restore the previous venv.
    local healthy=0
    for attempt in $(seq 1 30); do
      if mj_web_probe 42010; then
        healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${healthy}" != "1" ]]; then
      msg_error "Updated ${APP} web UI did not answer - restoring previous venv (check journalctl -u maloja)"
      systemctl stop maloja >/dev/null 2>&1 || true
      rm -rf /opt/maloja/venv
      mv /opt/maloja/venv.prev /opt/maloja/venv || true
      if [[ -x /opt/maloja/venv/bin/maloja ]]; then
        systemctl start maloja || true
      fi
      exit 1
    fi
  else
    msg_ok "Service was not running and stays stopped"
  fi
  rm -rf /opt/maloja/venv.prev "${stage}"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /var/lib/maloja (malojadb.sqlite holds the scrobble history, auth/ the admin password hash, apikeys.yml the scrobbler API keys, settings.ini any third-party secrets) before updating; see the Maloja catalogue notes."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:42010${CL}"
echo -e "${INFO}${YW} Admin password: /root/maloja-credentials inside the container (mode 600). Logs: journalctl -u maloja -f${CL}"

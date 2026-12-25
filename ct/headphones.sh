#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rembo10/headphones

APP="Headphones"
var_tags="${var_tags:-music;downloads;usenet;torrent}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/headphones-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="headphones"
var_install="${NSAPP}-install"
color
catch_errors

# Headphones update recovery for the /usr/bin/update path: the updater
# below builds and smoke-verifies the replacement tree (fresh venv,
# throwaway datadir) BEFORE stopping the service, and rolls back to
# the previous tree if the swapped-in one fails its web-UI probe.
# This EXIT handler is the second line of defence: if this script
# fails after the service was stopped for the swap, it starts the
# service again. Core's on_exit ends with exit, so it must run last;
# prime $? with the captured code before calling it.
_hp_was_active=0
_hp_service_stopped=0
hp_restart_service_on_exit() {
  if [[ "$_hp_service_stopped" == "1" && "$_hp_was_active" == "1" ]]; then
    systemctl start headphones >/dev/null 2>&1 || true
    _hp_service_stopped=0
  fi
}
hp_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  hp_restart_service_on_exit
  (exit "$ec")
  on_exit
}

# Web-UI probe: success is the upstream home page title after the
# / -> /home redirect. Pass empty user/pass for a no-auth instance
# (the staging smoke test), or the credentials read from the live
# config for the real service port.
hp_web_probe() {
  local user="$1" pass="$2" port="$3"
  if [[ -n "${user}" && -n "${pass}" ]]; then
    curl -fsSL -u "${user}:${pass}" --max-time 3 "http://127.0.0.1:${port}/" 2>/dev/null | grep -q "<title>Headphones"
  else
    curl -fsSL --max-time 3 "http://127.0.0.1:${port}/" 2>/dev/null | grep -q "<title>Headphones"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/headphones/venv/bin/python || ! -f /opt/headphones/Headphones.py ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'hp_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped.
  _hp_was_active=0
  if systemctl is-active --quiet headphones; then
    _hp_was_active=1
  fi

  # Web credentials for the post-swap probe, read from the live
  # config with the current venv's python (configparser, no
  # interpolation so %-signs in a user-set password survive). Empty
  # values mean the operator turned web auth off in the UI.
  local hp_user hp_pass hp_py="/opt/headphones/venv/bin/python"
  hp_user="$("${hp_py}" -c 'import configparser; c = configparser.ConfigParser(interpolation=None); c.read("/var/lib/headphones/config.ini"); print(c.get("General", "http_username", fallback="") or "")' 2>/dev/null || true)"
  hp_pass="$("${hp_py}" -c 'import configparser; c = configparser.ConfigParser(interpolation=None); c.read("/var/lib/headphones/config.ini"); print(c.get("General", "http_password", fallback="") or "")' 2>/dev/null || true)"

  local latest_sha=""
  latest_sha="$(git ls-remote https://github.com/rembo10/headphones.git HEAD 2>/dev/null | awk 'NR == 1 {print $1}')"
  if [[ ! "${latest_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Could not resolve the latest upstream ${APP} commit - aborting update, existing installation untouched"
    exit 1
  fi

  local current_sha=""
  if [[ -f /opt/headphones/VERSION ]]; then
    current_sha="$(tr -d '[:space:]' </opt/headphones/VERSION)"
  fi
  if [[ "${current_sha}" == "${latest_sha}" ]]; then
    msg_ok "${APP} is already at the latest upstream commit (${latest_sha})"
    exit 0
  fi

  # Stage the replacement tree as a sibling of /opt/headphones (same
  # filesystem, so the swap below is a rename). Code lives in
  # /opt/headphones; all state (config.ini, headphones.db, cache,
  # logs) lives in /var/lib/headphones and is never touched here.
  local stage
  stage="$(mktemp -d /opt/.headphones-stage.XXXXXX)"
  chmod 0755 "${stage}"
  msg_info "Staging ${APP} ${latest_sha}"
  if ! git init -q "${stage}" ||
    ! git -C "${stage}" remote add origin "https://github.com/rembo10/headphones.git" ||
    ! git -C "${stage}" fetch -q --depth 1 origin "${latest_sha}" ||
    ! git -C "${stage}" checkout -q FETCH_HEAD ||
    ! $STD python3 -m venv "${stage}/venv"; then
    msg_error "Failed to stage ${APP} ${latest_sha} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  if [[ "$(git -C "${stage}" rev-parse HEAD)" != "${latest_sha}" ]]; then
    msg_error "Staged ${APP} tree is not at ${latest_sha} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi

  # Smoke-verify the staged tree against a throwaway datadir on a
  # scratch port BEFORE stopping anything: any failure here leaves
  # the running installation completely untouched.
  msg_info "Smoke-testing staged ${APP}"
  mkdir -p "${stage}/smoke-data"
  chown headphones:headphones "${stage}/smoke-data"
  # Run the untrusted staged tree as the service user, never as root.
  runuser -u headphones -- env HOME="${stage}/smoke-data" "${stage}/venv/bin/python" "${stage}/Headphones.py" --datadir "${stage}/smoke-data" --nolaunch --host 127.0.0.1 --port 18181 >"${stage}/smoke.log" 2>&1 &
  local smoke_pid
  smoke_pid=$!
  local smoke_ok=0
  local attempt
  for attempt in $(seq 1 30); do
    if hp_web_probe "" "" 18181; then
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
  # swap. State in /var/lib/headphones is preserved untouched.
  if [[ "${_hp_was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    systemctl stop headphones
    _hp_service_stopped=1
    msg_ok "Stopped Service"
  fi

  rm -rf /opt/headphones.prev
  if ! mv /opt/headphones /opt/headphones.prev || ! mv "${stage}" /opt/headphones; then
    msg_error "Failed to swap in updated ${APP} tree - restoring previous tree"
    if [[ ! -d /opt/headphones && -d /opt/headphones.prev ]]; then
      mv /opt/headphones.prev /opt/headphones || true
    fi
    rm -rf "${stage}"
    if [[ "${_hp_was_active}" -eq 1 ]]; then
      systemctl start headphones || true
      _hp_service_stopped=0
    fi
    exit 1
  fi
  printf '%s\n' "${latest_sha}" >/opt/headphones/VERSION
  msg_ok "Updated ${APP} tree"

  if [[ "${_hp_was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start headphones
    _hp_service_stopped=0
    msg_ok "Started Service"
    # Bounded startup check: the web UI must answer and serve its
    # home-page title, otherwise restore the previous tree.
    local healthy=0
    for attempt in $(seq 1 30); do
      if hp_web_probe "${hp_user}" "${hp_pass}" 8181; then
        healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${healthy}" != "1" ]]; then
      msg_error "Updated ${APP} web UI did not answer - restoring previous tree (check journalctl -u headphones)"
      systemctl stop headphones >/dev/null 2>&1 || true
      rm -rf /opt/headphones
      mv /opt/headphones.prev /opt/headphones || true
      if [[ -f /opt/headphones/Headphones.py ]]; then
        systemctl start headphones || true
      fi
      exit 1
    fi
  else
    msg_ok "Service was not running and stays stopped"
  fi
  rm -rf /opt/headphones.prev
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /var/lib/headphones (config.ini holds the web password and every companion-downloader API key, headphones.db the library state) before updating; see the Headphones catalogue notes."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8181${CL}"
echo -e "${INFO}${YW} Web login (admin): /root/headphones-credentials inside the container (mode 600). Logs: journalctl -u headphones -f${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/natankeddem/autopve

APP="AutoPVE"
var_tags="${var_tags:-proxmox;automation;answer-file}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/autopve-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="autopve"
var_install="${NSAPP}-install"
color
catch_errors

# AutoPVE update recovery for the /usr/bin/update path: the updater
# below builds the replacement tree (fresh venv, pip install from the
# pinned requirements.txt, byte-compile check) BEFORE stopping the
# service, and rolls back to the previous tree if the swapped-in one
# fails its web-UI probe. This EXIT handler is the second line of
# defence: if this script fails after the service was stopped for
# the swap, it starts the service again. Core on_exit ends with exit,
# so it must run last; prime $? with the captured code before
# calling it.
_ap_was_active=0
_ap_service_stopped=0
ap_restart_service_on_exit() {
  if [[ "$_ap_service_stopped" == "1" && "$_ap_was_active" == "1" ]]; then
    systemctl start autopve >/dev/null 2>&1 || true
    _ap_service_stopped=0
  fi
}
ap_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  ap_restart_service_on_exit
  (exit "$ec")
  on_exit
}

# Web-UI probe: success is the upstream home page title. AutoPVE has
# no web-UI authentication, so the probe needs no credentials. The
# address is scheme-less: the app serves plain HTTP on its local
# listen address and curl defaults to http for a bare host:port.
ap_web_probe() {
  curl -fsSL --max-time 3 "127.0.0.1:8080/" 2>/dev/null | grep -q "<title>autopve"
}

# Point the code tree at the persistent state tree. Upstream resolves
# data/ and logs/ relative to its working directory (/opt/autopve),
# so both are symlinks into /var/lib/autopve: answers (including the
# seeded Default answer), playbooks, uploaded files, the generated
# SSH key and log files survive code updates untouched.
ap_link_state() {
  local tree="$1"
  if [[ ! -e "${tree}/data" && ! -L "${tree}/data" ]]; then
    ln -s /var/lib/autopve/data "${tree}/data"
  fi
  if [[ ! -e "${tree}/logs" && ! -L "${tree}/logs" ]]; then
    ln -s /var/lib/autopve/logs "${tree}/logs"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/autopve/venv/bin/python || ! -f /opt/autopve/main.py ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'ap_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped.
  _ap_was_active=0
  if systemctl is-active --quiet autopve; then
    _ap_was_active=1
  fi

  local repo_url="https://github.com/natankeddem/autopve.git"
  local latest_sha=""
  latest_sha="$(git ls-remote "${repo_url}" HEAD 2>/dev/null | awk 'NR == 1 {print $1}')"
  if [[ ! "${latest_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Could not resolve the latest upstream ${APP} commit - aborting update, existing installation untouched"
    exit 1
  fi

  local current_sha=""
  if [[ -f /opt/autopve/VERSION ]]; then
    current_sha="$(tr -d '[:space:]' </opt/autopve/VERSION)"
  fi
  if [[ "${current_sha}" == "${latest_sha}" ]]; then
    msg_ok "${APP} is already at the latest upstream commit (${latest_sha})"
    exit 0
  fi

  # Stage the replacement tree as a sibling of /opt/autopve (same
  # filesystem, so the swap below is a rename). Code lives in
  # /opt/autopve; all state lives in /var/lib/autopve and is never
  # touched here. The fresh venv is fully built and byte-compiled
  # before anything is stopped: any failure here leaves the running
  # installation completely untouched.
  local stage
  stage="$(mktemp -d /opt/.autopve-stage.XXXXXX)"
  chmod 0755 "${stage}"
  msg_info "Staging ${APP} ${latest_sha}"
  if ! git init -q "${stage}" ||
    ! git -C "${stage}" remote add origin "${repo_url}" ||
    ! git -C "${stage}" fetch -q --depth 1 origin "${latest_sha}" ||
    ! git -C "${stage}" checkout -q FETCH_HEAD ||
    ! $STD python3 -m venv "${stage}/venv" ||
    ! $STD "${stage}/venv/bin/python" -m pip install --no-cache-dir -r "${stage}/requirements.txt"; then
    msg_error "Failed to stage ${APP} ${latest_sha} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  if [[ "$(git -C "${stage}" rev-parse HEAD)" != "${latest_sha}" ]]; then
    msg_error "Staged ${APP} tree is not at ${latest_sha} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  local compile_failed=0 py_file
  while IFS= read -r py_file; do
    "${stage}/venv/bin/python" -m py_compile "${py_file}" || compile_failed=1
  done < <(find "${stage}/autopve" -name '*.py' -type f)
  "${stage}/venv/bin/python" -m py_compile "${stage}/main.py" "${stage}/mylogging.py" || compile_failed=1
  if [[ "${compile_failed}" -ne 0 ]]; then
    msg_error "Staged ${APP} tree does not byte-compile - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  msg_ok "Staged ${APP} verified"

  # The replacement is built; only now stop the service for the
  # swap. State in /var/lib/autopve is preserved untouched.
  if [[ "${_ap_was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    systemctl stop autopve
    _ap_service_stopped=1
    msg_ok "Stopped Service"
  fi

  rm -rf /opt/autopve.prev
  if ! mv /opt/autopve /opt/autopve.prev || ! mv "${stage}" /opt/autopve; then
    msg_error "Failed to swap in updated ${APP} tree - restoring previous tree"
    if [[ ! -d /opt/autopve && -d /opt/autopve.prev ]]; then
      mv /opt/autopve.prev /opt/autopve || true
    fi
    rm -rf "${stage}"
    if [[ "${_ap_was_active}" -eq 1 ]]; then
      systemctl start autopve || true
      _ap_service_stopped=0
    fi
    exit 1
  fi
  printf '%s\n' "${latest_sha}" >/opt/autopve/VERSION
  ap_link_state /opt/autopve
  msg_ok "Updated ${APP} tree"

  if [[ "${_ap_was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start autopve
    _ap_service_stopped=0
    msg_ok "Started Service"
    # Bounded startup check: the web UI must answer and serve its
    # home-page title, otherwise restore the previous tree.
    local healthy=0
    local attempt
    for attempt in $(seq 1 30); do
      if ap_web_probe; then
        healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${healthy}" != "1" ]]; then
      msg_error "Updated ${APP} web UI did not answer - restoring previous tree (check journalctl -u autopve)"
      systemctl stop autopve >/dev/null 2>&1 || true
      rm -rf /opt/autopve
      mv /opt/autopve.prev /opt/autopve || true
      if [[ -f /opt/autopve/main.py ]]; then
        systemctl start autopve || true
      fi
      exit 1
    fi
  else
    msg_ok "Service was not running and stays stopped"
  fi
  rm -rf /opt/autopve.prev
  msg_ok "Updated successfully!"
  echo -e "${INFO}${YW} Back up /var/lib/autopve before updating (data/storage-general.json holds every answer, including root passwords in plaintext, plus playbooks, uploaded files and the generated SSH key).${CL}"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} No GUI login exists - keep port 8080 on a trusted LAN/VPN only, and change the seeded Default answer root-password before the first install. Logs: journalctl -u autopve -f${CL}"

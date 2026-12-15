#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cenodude/CrossWatch | https://www.crosswatch.app/

APP="CrossWatch"
var_tags="${var_tags:-media;sync;plex;jellyfin;trakt}"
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/crosswatch/.git ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Completion marker: recorded only after the checkout, the dependency
  # install, and the service restart all succeed. A checkout alone must
  # never count as a completed update: if the dep install fails after
  # checkout, HEAD already points at the new tag, so comparing HEAD alone
  # would make a retry wrongly report "No update required" and leave the
  # service stopped.
  local version_marker="/opt/crosswatch/.installed-version"
  local service_stopped=0

  # On any failure after the service was stopped, restart it with whatever
  # code is on disk so a failed update preserves availability. The marker
  # is deliberately not written on this path, so a retry re-runs the
  # remaining dependency install/restart steps below. Configuration under
  # /opt/crosswatch/config is untracked and untouched by checkout.
  restore_service_on_failure() {
    local status=$?
    trap - EXIT
    if [[ "${status}" -ne 0 && "${service_stopped}" -eq 1 ]]; then
      msg_error "Update failed; restarting service!"
      systemctl start crosswatch 2>/dev/null || true
    fi
    exit "${status}"
  }
  trap restore_service_on_failure EXIT

  # True when process "${_pid}" owns the listening socket for TCP
  # port "${_port}": the fd table under /proc/<pid>/fd must reference
  # the socket inode that /proc/net/tcp{,6} lists as LISTEN (state
  # 0A) on that port. Pure procfs -- no ss/lsof dependency.
  unit_owns_listen_socket() {
    local _pid="$1" _port="$2" _inode="" _fd="" _target=""
    [[ -n "${_pid}" && "${_pid}" != "0" && -d "/proc/${_pid}/fd" ]] || return 1
    _inode="$(awk -v port="${_port}" '{ n = split($2, a, ":"); if (n == 2 && a[2] == sprintf("%04X", port) && $4 == "0A") { print $10; exit } }' /proc/net/tcp /proc/net/tcp6 2>/dev/null)"
    [[ -n "${_inode}" ]] || return 1
    for _fd in "/proc/${_pid}/fd/"*; do
      _target="$(readlink "${_fd}" 2>/dev/null || true)"
      if [[ "${_target}" == "socket:[${_inode}]" ]]; then
        return 0
      fi
    done
    return 1
  }

  # Type=simple lets `systemctl start` return before Python is
  # listening, so completion is only recorded once the app itself
  # answers. /healthz is upstream's public health endpoint. The
  # unit must also be active with its main process owning the
  # port-8787 listener: an HTTP 200 from a foreign process holding
  # 8787 (CrossWatch failed to bind) must never be recorded as a
  # successful update.
  wait_for_crosswatch_ready() {
    local attempt main_pid=""
    for attempt in $(seq 1 30); do
      main_pid="$(systemctl show crosswatch --property=MainPID --value 2>/dev/null || true)"
      if systemctl is-active --quiet crosswatch && unit_owns_listen_socket "${main_pid}" 8787; then
        if curl -fsS --max-time 3 --connect-timeout 2 http://127.0.0.1:8787/healthz >/dev/null 2>&1; then
          return 0
        fi
      fi
      sleep 2
    done
    return 1
  }

  msg_info "Checking for Updates"
  cd /opt/crosswatch || exit
  # This updater runs as root but the checkout is owned by the
  # crosswatch user; without safe.directory Git refuses the repo as
  # dubious ownership before the service is ever stopped. Set it here
  # too so installs made before the installer registered it self-heal.
  # --add only when absent: the replacing form alone destroys any
  # other safe.directory entries (and fails outright with two or
  # more), silently leaving the checkout unregistered.
  if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq /opt/crosswatch; then
    git config --system --add safe.directory /opt/crosswatch 2>/dev/null || true
  fi
  CURRENT_COMMIT=$(git rev-parse HEAD)
  $STD git fetch --tags --quiet origin
  LATEST_TAG=$(git tag --list 'v[0-9]*' --sort=-v:refname | head -n 1)
  if [[ -z "${LATEST_TAG}" ]]; then
    msg_error "No release tag found for ${APP}!"
    exit 1
  fi
  LATEST_COMMIT=$(git rev-list -n 1 "${LATEST_TAG}")

  INSTALLED_VERSION="$(cat "${version_marker}" 2>/dev/null || true)"
  if [[ "${CURRENT_COMMIT}" == "${LATEST_COMMIT}" && "${INSTALLED_VERSION}" == "${LATEST_TAG}" ]]; then
    trap - EXIT
    msg_ok "No update required. Already at ${LATEST_TAG}."
    exit
  fi

  msg_info "Stopping Service"
  systemctl stop crosswatch
  service_stopped=1
  msg_ok "Stopped Service"

  if [[ "${CURRENT_COMMIT}" != "${LATEST_COMMIT}" ]]; then
    msg_info "Updating ${APP} to ${LATEST_TAG}"
    cd /opt/crosswatch || exit
    $STD git checkout "${LATEST_TAG}" || exit 1
    UPDATED_COMMIT=$(git rev-parse HEAD)
    if [[ "${UPDATED_COMMIT}" != "${LATEST_COMMIT}" ]]; then
      msg_error "Checkout of ${LATEST_TAG} did not land on the expected commit!"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${LATEST_TAG}"
  else
    # HEAD is already at the target but the marker is missing/stale: a
    # previous attempt checked out the tag and then failed. Re-run the
    # remainder instead of reporting "No update required".
    msg_info "Resuming ${APP} update to ${LATEST_TAG}; previous attempt did not complete"
  fi

  msg_info "Installing Dependencies"
  export UV_PYTHON_INSTALL_DIR="/opt/uv-python"
  cd /opt/crosswatch || exit
  $STD uv pip install -r requirements.txt -p /opt/crosswatch/.venv/bin/python || exit 1
  msg_ok "Installed Dependencies"

  msg_info "Restoring Ownership"
  $STD chown -R crosswatch:crosswatch /opt/crosswatch || exit 1
  msg_ok "Restored Ownership"

  msg_info "Starting Service"
  systemctl start crosswatch || exit 1
  # service_stopped stays 1 (and the marker stays unwritten) until the
  # app answers, so a startup failure (e.g. port 8787 still occupied)
  # is retried by the EXIT trap instead of being recorded as updated.
  if ! wait_for_crosswatch_ready; then
    msg_error "${APP} did not answer on http://127.0.0.1:8787/healthz; not recording update completion!"
    exit 1
  fi
  service_stopped=0
  msg_ok "Started Service"

  # Only a fully successful install + restart counts as updated.
  printf '%s\n' "${LATEST_TAG}" >"${version_marker}" || exit 1
  trap - EXIT
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8787${CL}"

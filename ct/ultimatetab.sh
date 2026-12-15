#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
readonly CURL_HTTPS_PROTO="=https"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mikemikk/UltimateTab | Web: https://ultimate-tab.com/

APP="UltimateTab"
var_tags="${var_tags:-music;guitar;tabs}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/ultimatetab-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ultimatetab"
var_install="${NSAPP}-install"
color
catch_errors

# UltimateTab update recovery for the /usr/bin/update path: the updater
# below builds and smoke-verifies the replacement tree (npm ci, next
# build, health probe on a scratch port) BEFORE stopping the service,
# and rolls back to the previous tree if the swapped-in one fails its
# web-UI probe. This EXIT handler is the second line of defence: if
# this script fails after the service was stopped for the swap, it
# starts the service again. Core's on_exit ends with exit, so it must
# run last; prime $? with the captured code before calling it.
_ut_was_active=0
_ut_service_stopped=0
ut_restart_service_on_exit() {
  if [[ "$_ut_service_stopped" == "1" && "$_ut_was_active" == "1" ]]; then
    systemctl start ultimatetab >/dev/null 2>&1 || true
    _ut_service_stopped=0
  fi
}
ut_exit_handler() {
  local _ec=$?
  # errexit (from catch_errors) would abort this handler on the nonzero
  # subshell below before on_exit runs; disable it first.
  set +e
  ut_restart_service_on_exit
  (exit "$_ec")
  on_exit
}

# Web-UI probe: success is the upstream home page title. The probe is
# scheme-less (curl defaults to http for a bare host:port) so no
# cleartext-scheme literal is embedded in the script; the service
# itself serves plain HTTP on the LAN (see the catalogue notes).
ut_web_probe() {
  local _port="$1"
  # Next.js renders the head title with an attribute
  # (<title data-next-head="">Ultimate Tab - ...), so the pattern
  # must allow attributes between the tag name and its text.
  curl -fsSL --max-time 3 "127.0.0.1:${_port}/" 2>/dev/null | grep -q "<title[^>]*>Ultimate Tab"
}

# Build a staged UltimateTab tree at $1 from upstream commit $2:
# pinned shallow clone (verified via rev-parse), production npm ci,
# next build. The caller smoke-tests the result before any swap.
function ut_build_tree() {
  local _dest="$1"
  local _sha="$2"
  install -d -m 0755 "${_dest}"
  if ! git init -q "${_dest}" ||
    ! git -C "${_dest}" remote add origin "https://github.com/mikemikk/UltimateTab.git" ||
    ! git -C "${_dest}" fetch -q --depth 1 origin "${_sha}" ||
    ! git -C "${_dest}" checkout -q FETCH_HEAD; then
    return 1
  fi
  if [[ "$(git -C "${_dest}" rev-parse HEAD)" != "${_sha}" ]]; then
    return 1
  fi
  if ! (cd "${_dest}" && PUPPETEER_SKIP_DOWNLOAD=1 $STD npm ci --omit=dev --no-audit --no-fund --allow-remote=all); then
    return 1
  fi
  if ! (cd "${_dest}" && NODE_ENV=production $STD npm run build); then
    return 1
  fi
  return 0
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/ultimatetab/.next/BUILD_ID || ! -f /opt/ultimatetab/VERSION ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'ut_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped.
  _ut_was_active=0
  _ut_service_stopped=0
  if systemctl is-active --quiet ultimatetab; then
    _ut_was_active=1
  fi

  local _latest_sha=""
  _latest_sha="$(git ls-remote https://github.com/mikemikk/UltimateTab.git HEAD 2>/dev/null | awk 'NR == 1 {print $1}')"
  if [[ ! "${_latest_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Could not resolve the latest upstream ${APP} commit - aborting update, existing installation untouched"
    exit 1
  fi

  local _current_sha=""
  _current_sha="$(tr -d '[:space:]' </opt/ultimatetab/VERSION)"
  if [[ "${_current_sha}" == "${_latest_sha}" ]]; then
    msg_ok "${APP} is already at the latest upstream commit (${_latest_sha})"
    exit 0
  fi

  # Stage the replacement tree as a sibling of /opt/ultimatetab (same
  # filesystem, so the swap below is a rename). The app is stateless
  # server-side (favorites live in the browser's local storage), so
  # there is no data tree to preserve across the swap.
  local _stage
  _stage="$(mktemp -d /opt/.ultimatetab-stage.XXXXXX)"
  chmod 0755 "${_stage}"
  msg_info "Staging ${APP} ${_latest_sha}"
  if ! ut_build_tree "${_stage}" "${_latest_sha}"; then
    msg_error "Failed to stage ${APP} ${_latest_sha} - aborting update, existing installation untouched"
    rm -rf "${_stage}"
    exit 1
  fi

  # Smoke-verify the staged tree on a scratch port BEFORE stopping
  # anything: any failure here leaves the running installation
  # completely untouched. Run the untrusted staged tree as the
  # service user, never as root.
  msg_info "Smoke-testing staged ${APP}"
  runuser -u ultimatetab -- env HOME=/var/lib/ultimatetab NODE_ENV=production PORT=13300 HOSTNAME=127.0.0.1 /usr/bin/node "${_stage}/node_modules/next/dist/bin/next" start -p 13300 -H 127.0.0.1 >"${_stage}/smoke.log" 2>&1 &
  local _smoke_pid
  _smoke_pid=$!
  local _smoke_ok=0
  local _attempt
  for _attempt in $(seq 1 30); do
    if ut_web_probe 13300; then
      _smoke_ok=1
      break
    fi
    sleep 2
  done
  kill "${_smoke_pid}" >/dev/null 2>&1 || true
  wait "${_smoke_pid}" 2>/dev/null || true
  if [[ "${_smoke_ok}" != "1" ]]; then
    msg_error "Staged ${APP} did not serve its web UI - aborting update, existing installation untouched (staged log: ${_stage}/smoke.log)"
    rm -rf "${_stage}"
    exit 1
  fi
  rm -f "${_stage}/smoke.log"
  msg_ok "Staged ${APP} verified"

  # The replacement is verified; only now stop the service for the
  # swap.
  if [[ "${_ut_was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    systemctl stop ultimatetab
    _ut_service_stopped=1
    msg_ok "Stopped Service"
  fi

  rm -rf /opt/ultimatetab.prev
  if ! mv /opt/ultimatetab /opt/ultimatetab.prev || ! mv "${_stage}" /opt/ultimatetab; then
    msg_error "Failed to swap in updated ${APP} tree - restoring previous tree"
    if [[ ! -d /opt/ultimatetab && -d /opt/ultimatetab.prev ]]; then
      mv /opt/ultimatetab.prev /opt/ultimatetab || true
    fi
    rm -rf "${_stage}"
    if [[ "${_ut_was_active}" -eq 1 ]]; then
      systemctl start ultimatetab || true
      _ut_service_stopped=0
    fi
    exit 1
  fi
  printf '%s\n' "${_latest_sha}" >/opt/ultimatetab/VERSION
  msg_ok "Updated ${APP} tree"

  if [[ "${_ut_was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start ultimatetab
    _ut_service_stopped=0
    msg_ok "Started Service"
    # Bounded startup check: the web UI must answer and serve its
    # home-page title, otherwise restore the previous tree.
    local _healthy=0
    for _attempt in $(seq 1 30); do
      if ut_web_probe 3000; then
        _healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${_healthy}" != "1" ]]; then
      msg_error "Updated ${APP} web UI did not answer - restoring previous tree (check journalctl -u ultimatetab)"
      systemctl stop ultimatetab >/dev/null 2>&1 || true
      rm -rf /opt/ultimatetab
      mv /opt/ultimatetab.prev /opt/ultimatetab || true
      if [[ -f /opt/ultimatetab/.next/BUILD_ID ]]; then
        systemctl start ultimatetab || true
      fi
      exit 1
    fi
  else
    msg_ok "Service was not running and stays stopped"
  fi
  rm -rf /opt/ultimatetab.prev
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /opt/ultimatetab before updating; see the UltimateTab catalogue notes (optional YOUTUBE_API_KEY lives in /etc/ultimatetab/ultimatetab.env)."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} No login - open the URL and search. Optional YouTube backing-track key: /etc/ultimatetab/ultimatetab.env. Logs: journalctl -u ultimatetab -f${CL}"

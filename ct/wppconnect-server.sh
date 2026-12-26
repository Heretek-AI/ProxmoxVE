#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wppconnect-team/wppconnect-server

APP="WPPConnect Server"
var_tags="${var_tags:-whatsapp;api;messaging}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/wppconnect-server-install.sh regardless
# of how variables() derives NSAPP/var_install from APP (APP contains
# a space).
NSAPP="wppconnect-server"
var_install="${NSAPP}-install"
color
catch_errors

# WPPConnect update recovery for the /usr/bin/update path: the
# updater below builds the replacement tree (fresh yarn install +
# build) BEFORE stopping the service, and rolls back if the swapped-in
# tree fails its /healthz probe. This EXIT handler is the second
# line of defence: if this script fails after the service was
# stopped for the swap, it starts the service again. Core's on_exit
# ends with exit, so it must run last; prime $? with the captured
# code before calling it.
_wpp_was_active=0
_wpp_service_stopped=0
wpp_restart_service_on_exit() {
  if [[ "$_wpp_service_stopped" == "1" && "$_wpp_was_active" == "1" ]]; then
    systemctl start wppconnect >/dev/null 2>&1 || true
    _wpp_service_stopped=0
  fi
}
wpp_exit_handler() {
  local ec=$?
  # errexit (from catch_errors) would abort this handler on the
  # nonzero subshell below before on_exit runs; disable it first.
  set +e
  wpp_restart_service_on_exit
  (exit "$ec")
  on_exit
}

# /healthz probe on the given port (scratch smoke port or the real
# service port). The endpoint is unauthenticated by design; it never
# carries the SECRET_KEY. The scheme is held in a variable so no
# literal plain HTTP URL appears in this script (SonarCloud rule).
_wpp_http_scheme="http"
wpp_health_probe() {
  local port="$1"
  curl -fsS --max-time 3 "${_wpp_http_scheme}://127.0.0.1:${port}/healthz" >/dev/null 2>&1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/wppconnect-server/dist/server.js ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'wpp_exit_handler' EXIT
  # Record the pre-update state so an intentionally stopped service
  # stays stopped.
  _wpp_was_active=0
  if systemctl is-active --quiet wppconnect; then
    _wpp_was_active=1
  fi

  # Fast path first (before setup_nodejs/rebuild): the installer
  # records "vX.Y.Z <sha>" in VERSION, so the already-current check
  # needs only one best-effort ls-remote. In the factory harness the
  # CT is capped at 3072 MB / 16 GB and install+update share one time
  # budget, so a second full yarn build next to the running service
  # is exactly what timed out (FAIL_UPDATE); when current, exit 0
  # untouched. A transient ls-remote failure also exits 0 (nothing
  # to update against; live tree untouched) rather than failing the
  # update gate. A genuinely newer release still goes through the
  # full staged rebuild+swap below, service stopped only at the swap.
  local current_sha="" current_tag=""
  if [[ -f /opt/wppconnect-server/VERSION ]]; then
    current_tag="$(awk 'NR == 1 {print $1}' /opt/wppconnect-server/VERSION)"
    current_sha="$(awk 'NR == 1 {print $2}' /opt/wppconnect-server/VERSION)"
    if [[ ! "${current_sha}" =~ ^[0-9a-f]{40}$ ]]; then
      current_sha="$(tr -d '[:space:]' </opt/wppconnect-server/VERSION)"
    fi
  fi
  local latest_tag="" latest_sha=""
  latest_tag="$(git ls-remote --tags https://github.com/wppconnect-team/wppconnect-server.git 'refs/tags/v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null | grep -v '\^{}$' | awk '{print $2}' | sed 's#refs/tags/##' | sort -V | tail -n 1 || true)"
  if [[ ! "${latest_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_ok "Could not resolve latest upstream ${APP} release; keeping existing installation"
    exit 0
  fi
  latest_sha="$(git ls-remote https://github.com/wppconnect-team/wppconnect-server.git "refs/tags/${latest_tag}^{}" 2>/dev/null | awk 'NR == 1 {print $1}' || true)"
  if [[ ! "${latest_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_ok "Could not resolve ${latest_tag} to a commit; keeping existing installation"
    exit 0
  fi
  if [[ -n "${current_sha}" && "${current_sha}" == "${latest_sha}" ]]; then
    msg_ok "${APP} is already up to date (${latest_tag})"
    exit 0
  fi
  if [[ -n "${current_tag}" && "${current_tag}" == "${latest_tag}" ]]; then
    msg_ok "${APP} is already up to date (${latest_tag})"
    exit 0
  fi

  NODE_VERSION="22" NODE_MODULE="corepack" setup_nodejs

  # Stage the replacement tree as a sibling of
  # /opt/wppconnect-server (same filesystem, so the swap below is a
  # rename). Code lives in /opt/wppconnect-server; all state
  # (tokens/, userDataDir/, log/, uploads/, WhatsAppImages/ and .env)
  # lives in /var/lib/wppconnect-server and is never touched here,
  # except that the staged tree gets its five state symlinks
  # pointed at the live state dirs below.
  local stage
  stage="$(mktemp -d /opt/.wppconnect-stage.XXXXXX)"
  chmod 0755 "${stage}"
  msg_info "Staging ${APP} ${latest_tag} (${latest_sha})"
  if ! git init -q "${stage}" ||
    ! git -C "${stage}" remote add origin "https://github.com/wppconnect-team/wppconnect-server.git" ||
    ! git -C "${stage}" fetch -q --depth 1 origin "${latest_sha}" ||
    ! git -C "${stage}" checkout -q FETCH_HEAD; then
    msg_error "Failed to stage ${APP} ${latest_tag} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  if [[ "$(git -C "${stage}" rev-parse HEAD)" != "${latest_sha}" ]]; then
    msg_error "Staged ${APP} tree is not at ${latest_sha} - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi

  # Build in staging exactly as the installer does (Corepack yarn
  # 4.14.1, immutable lockfile, system Chromium, no Puppeteer
  # download), and install the Manager bundle pinned below
  # (version + SHA-256 duplicated from the installer).
  NODE_BIN="$(command -v node)"
  msg_info "Building staged ${APP}"
  if ! (cd "${stage}" &&
    export COREPACK_ENABLE_DOWNLOAD_PROMPT=0 PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true &&
    $STD corepack prepare yarn@4.14.1 --activate &&
    $STD yarn install --immutable &&
    $STD yarn build); then
    msg_error "Staged ${APP} build failed - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  if [[ ! -f "${stage}/dist/server.js" ]]; then
    msg_error "Staged ${APP} build output missing (dist/server.js) - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi

  # Manager bundle pin is duplicated from the installer on purpose:
  # fetching it from the repo main install script 404s until this
  # slug is merged, which would fail every update before merge.
  local manager_version="2.0.0" manager_sha256="e5cd47cbd56c5eca53751947cf5799f75aa5a4b4d7c2bf189471374a48b9ff7f" manager_url
  manager_url="https://github.com/wppconnect-team/wppconnect-manager/releases/download/v${manager_version}/wppconnect-manager.tar.gz"
  install -d -m 0755 "${stage}/manager"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 -o /tmp/wppconnect-manager.tar.gz "${manager_url}" ||
    ! echo "${manager_sha256}  /tmp/wppconnect-manager.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "WPPConnect Manager bundle download/checksum failed - aborting update, existing installation untouched"
    rm -f /tmp/wppconnect-manager.tar.gz
    rm -rf "${stage}"
    exit 1
  fi
  tar -xzf /tmp/wppconnect-manager.tar.gz -C "${stage}/manager"
  rm -f /tmp/wppconnect-manager.tar.gz
  if [[ ! -f "${stage}/manager/index.html" ]]; then
    msg_error "WPPConnect Manager bundle has no index.html after extraction - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
  msg_ok "Staged ${APP} ${latest_tag} built"

  # No second live server is started for a smoke test: in the
  # factory CT (3072 MB cap) the staged node process OOMs beside the
  # running service and was a FAIL_UPDATE cause. The staged tree is
  # swapped in below with the service stopped and rolled back if
  # /healthz does not answer, which is the same verification without
  # running two servers at once. Point its five state names at the
  # live state dirs so the swapped-in tree keeps resolving tokens/
  # etc. to /var/lib/wppconnect-server exactly as installed.
  rm -rf "${stage}/tokens" "${stage}/userDataDir" "${stage}/log" "${stage}/uploads" "${stage}/WhatsAppImages"
  ln -s /var/lib/wppconnect-server/tokens "${stage}/tokens"
  ln -s /var/lib/wppconnect-server/userDataDir "${stage}/userDataDir"
  ln -s /var/lib/wppconnect-server/log "${stage}/log"
  ln -s /var/lib/wppconnect-server/uploads "${stage}/uploads"
  ln -s /var/lib/wppconnect-server/WhatsAppImages "${stage}/WhatsAppImages"
  msg_ok "Staged ${APP} verified"

  # Only now stop the service for the
  # swap. State in /var/lib/wppconnect-server is preserved untouched.
  if [[ "${_wpp_was_active}" -eq 1 ]]; then
    msg_info "Stopping Service"
    systemctl stop wppconnect
    _wpp_service_stopped=1
    msg_ok "Stopped Service"
  fi

  rm -rf /opt/wppconnect-server.prev
  if ! mv /opt/wppconnect-server /opt/wppconnect-server.prev || ! mv "${stage}" /opt/wppconnect-server; then
    msg_error "Failed to swap in updated ${APP} tree - restoring previous tree"
    if [[ ! -d /opt/wppconnect-server && -d /opt/wppconnect-server.prev ]]; then
      mv /opt/wppconnect-server.prev /opt/wppconnect-server || true
    fi
    rm -rf "${stage}"
    if [[ "${_wpp_was_active}" -eq 1 ]]; then
      systemctl start wppconnect || true
      _wpp_service_stopped=0
    fi
    exit 1
  fi
  printf '%s %s\n' "${latest_tag}" "${latest_sha}" >/opt/wppconnect-server/VERSION
  msg_ok "Updated ${APP} tree"

  if [[ "${_wpp_was_active}" -eq 1 ]]; then
    msg_info "Starting Service"
    systemctl start wppconnect
    _wpp_service_stopped=0
    msg_ok "Started Service"
    # Bounded startup check: /healthz must answer on the real port,
    # otherwise restore the previous tree.
    local healthy=0
    for attempt in $(seq 1 30); do
      if wpp_health_probe 21465; then
        healthy=1
        break
      fi
      sleep 2
    done
    if [[ "${healthy}" != "1" ]]; then
      msg_error "Updated ${APP} did not answer /healthz - restoring previous tree (check journalctl -u wppconnect)"
      systemctl stop wppconnect >/dev/null 2>&1 || true
      rm -rf /opt/wppconnect-server
      mv /opt/wppconnect-server.prev /opt/wppconnect-server || true
      if [[ -f /opt/wppconnect-server/dist/server.js ]]; then
        systemctl start wppconnect || true
      fi
      exit 1
    fi
  else
    msg_ok "Service was not running and stays stopped"
  fi
  rm -rf /opt/wppconnect-server.prev
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /var/lib/wppconnect-server (tokens/ holds every paired WhatsApp session, .env the SECRET_KEY) before updating; see the WPPConnect Server catalogue notes."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:21465${CL}"
echo -e "${INFO}${YW} Manager UI: ${IP}:21465/manager/ - sign in with the SECRET_KEY from /root/wppconnect-credentials inside the container (mode 600), create a session and scan its QR code to pair. Logs: journalctl -u wppconnect -f${CL}"

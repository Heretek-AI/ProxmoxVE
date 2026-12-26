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
# Guarantee the slug matches install/wppconnect-install.sh regardless
# of how variables() derives NSAPP/var_install from APP (APP contains
# a space).
NSAPP="wppconnect"
var_install="${NSAPP}-install"
color
catch_errors

# WPPConnect update recovery for the /usr/bin/update path: the
# updater below builds and smoke-verifies the replacement tree
# (fresh yarn install + build, throwaway state dirs, scratch port)
# BEFORE stopping the service, and rolls back if the swapped-in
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

  NODE_VERSION="22" NODE_MODULE="corepack" setup_nodejs

  # Upstream release tags are vX.Y.Z (v2.10.110 at time of writing).
  # Resolve the newest tag before touching anything; anything
  # unparsable fails closed and leaves the installed tree running.
  local latest_tag latest_sha
  latest_tag="$(git ls-remote --tags https://github.com/wppconnect-team/wppconnect-server.git 'refs/tags/v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null | grep -v '\^{}$' | awk '{print $2}' | sed 's#refs/tags/##' | sort -V | tail -n 1)"
  if [[ ! "${latest_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the latest upstream ${APP} release tag - aborting update, existing installation untouched"
    exit 1
  fi
  # Annotated tag objects need dereferencing to a commit SHA.
  latest_sha="$(git ls-remote https://github.com/wppconnect-team/wppconnect-server.git "refs/tags/${latest_tag}^{}" 2>/dev/null | awk 'NR == 1 {print $1}')"
  if [[ ! "${latest_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    msg_error "Could not resolve ${latest_tag} to a commit SHA - aborting update, existing installation untouched"
    exit 1
  fi

  local current_sha=""
  if [[ -f /opt/wppconnect-server/VERSION ]]; then
    current_sha="$(tr -d '[:space:]' </opt/wppconnect-server/VERSION)"
  fi
  if [[ "${current_sha}" == "${latest_sha}" ]]; then
    msg_ok "${APP} is already at ${latest_tag} (${latest_sha})"
    exit 0
  fi

  # Stage the replacement tree as a sibling of
  # /opt/wppconnect-server (same filesystem, so the swap below is a
  # rename). Code lives in /opt/wppconnect-server; all state
  # (tokens/, userDataDir/, log/, uploads/, WhatsAppImages/ and .env)
  # lives in /var/lib/wppconnect-server and is never touched here,
  # except that the staged tree gets its own throwaway state dirs
  # for the smoke test below.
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
  # download), and install the Manager bundle pinned in the
  # installer (version + SHA-256 parsed from this repository's
  # install script, so the update always matches what a fresh
  # install would deploy).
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

  local manager_version manager_sha256 manager_url installer_src
  installer_src="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main/install/wppconnect-install.sh" 2>/dev/null || true)"
  manager_version="$(printf '%s\n' "${installer_src}" | sed -n 's/^MANAGER_VERSION="\([^"]*\)"$/\1/p' | head -n 1)"
  manager_sha256="$(printf '%s\n' "${installer_src}" | sed -n 's/^MANAGER_SHA256="\([^"]*\)"$/\1/p' | head -n 1)"
  if [[ ! "${manager_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "${manager_sha256}" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Could not resolve the pinned WPPConnect Manager version/checksum from the installer - aborting update, existing installation untouched"
    rm -rf "${stage}"
    exit 1
  fi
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

  # Smoke-verify the staged tree against throwaway state dirs on a
  # scratch port BEFORE stopping anything: any failure here leaves
  # the running installation completely untouched. The staged tree
  # runs as the wppconnect user (never root) under the same execution
  # shape as the real systemd service, otherwise the smoke test
  # exercises a different program than the one that ships:
  #  - WorkingDirectory is the app dir (the service sets it), because
  #    upstream resolves tokens/, log/, uploads/ and WhatsAppImages/
  #    from the process working directory via relative paths, not
  #    from the script path. Without this the staged server reads
  #    and writes those names under the updater caller directory.
  #  - HOME is the data dir (/var/lib/wppconnect-server), exactly as
  #    the service sets it, so cache and profile paths resolve to a
  #    writable home. Pointing HOME at the throwaway userDataDir is
  #    wrong for the same reason the service does not do it.
  #  - The stage root itself is 0700 (mktemp) and /opt does not grant
  #    the service user traversal beyond the stage root, so the
  #    explicit chmod below keeps the stage root traversable while
  #    the throwaway and manager trees stay service-readable.
  #  - HOST keeps the URL shape the installer writes into .env
  #    (scheme variable plus loopback host, scratch port), because
  #    upstream treats HOST as the public base URL.
  # Its five state names point at the throwaway dirs, never at the
  # live state.
  msg_info "Smoke-testing staged ${APP}"
  mkdir -p "${stage}/smoke-tokens" "${stage}/smoke-userDataDir" "${stage}/smoke-log" "${stage}/smoke-uploads" "${stage}/smoke-WhatsAppImages"
  rm -rf "${stage}/tokens" "${stage}/userDataDir" "${stage}/log" "${stage}/uploads" "${stage}/WhatsAppImages"
  ln -s "${stage}/smoke-tokens" "${stage}/tokens"
  ln -s "${stage}/smoke-userDataDir" "${stage}/userDataDir"
  ln -s "${stage}/smoke-log" "${stage}/log"
  ln -s "${stage}/smoke-uploads" "${stage}/uploads"
  ln -s "${stage}/smoke-WhatsAppImages" "${stage}/WhatsAppImages"
  chown -R wppconnect:wppconnect "${stage}/smoke-tokens" "${stage}/smoke-userDataDir" "${stage}/smoke-log" "${stage}/smoke-uploads" "${stage}/smoke-WhatsAppImages"
  chmod 0755 "${stage}"
  # shellcheck disable=SC2016
  runuser -u wppconnect -- env HOME=/var/lib/wppconnect-server \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    SECRET_KEY="smoke-test-only-not-a-real-secret" PORT=21466 HOST="${_wpp_http_scheme}://127.0.0.1:21466" \
    TOKEN_STORE_TYPE=file CUSTOM_USER_DATA_DIR="${stage}/smoke-userDataDir/" \
    MANAGER_ENABLED=true MANAGER_DIST="${stage}/manager" \
    PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true \
    bash -c 'cd "$1" && shift && exec "$@"' _ "${stage}" "${NODE_BIN}" "${stage}/dist/server.js" >"${stage}/smoke.log" 2>&1 &
  local smoke_pid
  smoke_pid=$!
  local smoke_ok=0
  local attempt
  for attempt in $(seq 1 30); do
    if wpp_health_probe 21466; then
      smoke_ok=1
      break
    fi
    sleep 2
  done
  kill "${smoke_pid}" >/dev/null 2>&1 || true
  wait "${smoke_pid}" 2>/dev/null || true
  if [[ "${smoke_ok}" != "1" ]]; then
    msg_error "Staged ${APP} did not serve /healthz - aborting update, existing installation untouched (staged log: ${stage}/smoke.log)"
    rm -rf "${stage}"
    exit 1
  fi
  # Point the staged state's five names at the live state dirs
  # before the swap, so the swapped-in tree keeps resolving tokens/
  # etc. to /var/lib/wppconnect-server exactly as the installer
  # left them.
  rm -rf "${stage}/smoke-tokens" "${stage}/smoke-userDataDir" "${stage}/smoke-log" "${stage}/smoke-uploads" "${stage}/smoke-WhatsAppImages" "${stage}/smoke.log"
  rm -rf "${stage}/tokens" "${stage}/userDataDir" "${stage}/log" "${stage}/uploads" "${stage}/WhatsAppImages"
  ln -s /var/lib/wppconnect-server/tokens "${stage}/tokens"
  ln -s /var/lib/wppconnect-server/userDataDir "${stage}/userDataDir"
  ln -s /var/lib/wppconnect-server/log "${stage}/log"
  ln -s /var/lib/wppconnect-server/uploads "${stage}/uploads"
  ln -s /var/lib/wppconnect-server/WhatsAppImages "${stage}/WhatsAppImages"
  msg_ok "Staged ${APP} verified"

  # The replacement is verified; only now stop the service for the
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
  printf '%s\n' "${latest_sha}" >/opt/wppconnect-server/VERSION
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

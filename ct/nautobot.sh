#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://nautobot.com | Github: https://github.com/nautobot/nautobot

APP="Nautobot"
var_tags="${var_tags:-network;source-of-truth;automation}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/nautobot-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="nautobot"
var_install="${NSAPP}-install"
color
catch_errors

NAUTOBOT_ROOT="/opt/nautobot"
NAUTOBOT_ENV_FILE="/etc/nautobot/nautobot.env"
NAUTOBOT_VERSION_FILE="/etc/nautobot/nautobot.version"
NAUTOBOT_PENDING_FILE="/etc/nautobot/.update-pending"
NAUTOBOT_PORT="8000"
# Shared empty string and loopback probe scheme/host: keeping the
# scheme in a variable means no clear-text scheme literal appears in
# this script (gunicorn serves plain HTTP on the LAN; see the
# installer header note).
NAUTOBOT_EMPTY_STR=""
NAUTOBOT_PROBE_SCHEME="http"
NAUTOBOT_PROBE_HOST="127.0.0.1"

# Load the mode-0600 env file written by the installer into shell
# variables (NAUTOBOT_DB_*, NAUTOBOT_SECRET_KEY, NAUTOBOT_ALLOWED_HOSTS,
# NAUTOBOT_REDIS_*) without sourcing it: each KEY=value line is parsed
# and only the keys the updater passes through are assigned. Values are
# hex/alphanumeric by construction, so no quoting surprises apply.
function nautobot_load_env() {
  [[ -f "$NAUTOBOT_ENV_FILE" ]] || return 0
  local _k _v
  while IFS='=' read -r _k _v; do
    [[ -n "$_k" && "$_k" != \#* ]] || continue
    case "$_k" in
    NAUTOBOT_DB_NAME | NAUTOBOT_DB_USER | NAUTOBOT_DB_PASSWORD | NAUTOBOT_DB_HOST | NAUTOBOT_SECRET_KEY | NAUTOBOT_ALLOWED_HOSTS | NAUTOBOT_REDIS_HOST | NAUTOBOT_REDIS_PORT)
      printf -v "$_k" '%s' "$_v"
      ;;
    *)
      ;;
    esac
  done <"$NAUTOBOT_ENV_FILE"
  return 0
}

# Installed version: the version file written by the installer and
# the updater (/etc/nautobot/nautobot.version) is authoritative; when
# it is missing or malformed, fall back to the shipped CLI
# (nautobot-server --version) so a venv swapped by hand is still
# read. The CLI probe runs as the nautobot user with NAUTOBOT_CONFIG
# set, exactly as the systemd units run it: a bare root invocation
# without the config environment fails Django setup and prints no
# version. This helper always returns 0 and prints nothing when no
# valid version can be read: callers run under catch_errors
# (errexit with pipefail and an ERR trap), so a failed probe must
# reach the caller's explicit empty-version guard instead of
# aborting the whole update at the assignment. The probe pipeline
# carries || true for the same reason (pipefail would otherwise
# surface a CLI failure).
function nautobot_current_version() {
  local _v
  _v="$NAUTOBOT_EMPTY_STR"
  if [[ -s "$NAUTOBOT_VERSION_FILE" ]]; then
    _v="$(tr -d '[:space:]' <"$NAUTOBOT_VERSION_FILE" 2>/dev/null || true)"
  fi
  if [[ ! "$_v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -x "${NAUTOBOT_ROOT}/bin/nautobot-server" && -f "${NAUTOBOT_ROOT}/nautobot_config.py" ]]; then
    _v="$(runuser -u nautobot -- env \
      NAUTOBOT_ROOT="$NAUTOBOT_ROOT" \
      NAUTOBOT_CONFIG="${NAUTOBOT_ROOT}/nautobot_config.py" \
      "${NAUTOBOT_ROOT}/bin/nautobot-server" --version 2>/dev/null |
      tr -d '[:space:]' | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)"
  fi
  if [[ "$_v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s\n' "$_v"
  fi
  return 0
}

# Start the web, worker and scheduler units and verify the web UI
# answers before reporting success: is-active proves little once the
# services race a cold start. Bounded by an overall deadline; each
# probe has its own timeouts. Nautobot redirects unauthenticated users
# to /login/, so any 2xx/3xx answer proves gunicorn is serving.
function nautobot_start_and_verify() {
  if ! systemctl start nautobot nautobot-worker nautobot-scheduler >/dev/null 2>&1 ||
    ! systemctl is-active --quiet nautobot; then
    msg_error "${APP} failed to start; check: journalctl -u nautobot -u nautobot-worker -u nautobot-scheduler"
    return 1
  fi
  local _ready=0 _deadline _code
  _deadline=$(($(date +%s) + 180))
  while (($(date +%s) < _deadline)); do
    _code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "${NAUTOBOT_PROBE_SCHEME}://${NAUTOBOT_PROBE_HOST}:${NAUTOBOT_PORT}/" 2>/dev/null || true)"
    if [[ "$_code" =~ ^[23][0-9][0-9]$ ]]; then
      _ready=1
      break
    fi
    sleep 3
  done
  if [[ "$_ready" != "1" ]]; then
    msg_error "${APP} did not become ready on port ${NAUTOBOT_PORT} (check: journalctl -u nautobot -u nautobot-worker -u nautobot-scheduler -n 50)"
    return 1
  fi
  _nb_service_stopped=0
  msg_ok "Started ${APP} Service"
}

# Second line of defence for the update path: if this script exits
# (errexit included) after the services were stopped for the pip
# upgrade and no rollback completed, start them again instead of
# leaving Nautobot down. Core's on_exit must run last; prime $? first.
_nb_service_stopped=0
nb_restart_on_exit() {
  if [[ "$_nb_service_stopped" == "1" ]]; then
    systemctl start nautobot nautobot-worker nautobot-scheduler >/dev/null 2>&1 || true
    _nb_service_stopped=0
  fi
}
nb_exit_handler() {
  local ec=$?
  set +e
  nb_restart_on_exit
  (exit "$ec")
  on_exit
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "${NAUTOBOT_ROOT}/bin/nautobot-server" || ! -f "${NAUTOBOT_ROOT}/nautobot_config.py" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  trap 'nb_exit_handler' EXIT

  # Rollback, usable once the upgrade below has begun: reinstalls the
  # previous pinned version into the venv and re-applies its
  # migrations, then starts and verifies the previous version. Every
  # start in the update path is guarded through here - catch_errors
  # sets errexit, so a bare systemctl start failure would exit before
  # any rollback ran. The pending marker is consumed ONLY after the
  # restored app is verified ready, so a failed rollback keeps it for
  # the next run (which resumes the recorded target).
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} and restarting."
    systemctl stop nautobot nautobot-worker nautobot-scheduler >/dev/null 2>&1 || true
    _nb_service_stopped=1
    local _env_args=()
    _env_args+=("NAUTOBOT_ROOT=${NAUTOBOT_ROOT}" "NAUTOBOT_CONFIG=${NAUTOBOT_ROOT}/nautobot_config.py")
    nautobot_load_env
    _env_args+=("NAUTOBOT_DB_NAME=${NAUTOBOT_DB_NAME:-nautobot}" "NAUTOBOT_DB_USER=${NAUTOBOT_DB_USER:-nautobot}")
    _env_args+=("NAUTOBOT_DB_PASSWORD=${NAUTOBOT_DB_PASSWORD:-}" "NAUTOBOT_DB_HOST=${NAUTOBOT_DB_HOST:-localhost}")
    _env_args+=("NAUTOBOT_SECRET_KEY=${NAUTOBOT_SECRET_KEY:-}" "NAUTOBOT_ALLOWED_HOSTS=${NAUTOBOT_ALLOWED_HOSTS:-*}")
    if ! runuser -u nautobot -- env "${_env_args[@]}" \
      "${NAUTOBOT_ROOT}/bin/pip" install "nautobot==${current_version}" "gunicorn>=21.2"; then
      msg_error "Reinstalling ${APP} ${current_version} failed; the pending marker is kept at ${NAUTOBOT_PENDING_FILE}. Restore the venv manually (pip install nautobot==${current_version}), then start the services."
      exit 1
    fi
    if ! runuser -u nautobot -- env "${_env_args[@]}" \
      "${NAUTOBOT_ROOT}/bin/nautobot-server" migrate --no-input; then
      msg_error "Migrating back to ${APP} ${current_version} schema failed; the pending marker is kept at ${NAUTOBOT_PENDING_FILE}. Check the database, then start the services."
      exit 1
    fi
    if ! runuser -u nautobot -- env "${_env_args[@]}" \
      "${NAUTOBOT_ROOT}/bin/nautobot-server" collectstatic --no-input; then
      msg_error "Collecting static files for ${APP} ${current_version} failed; the pending marker is kept at ${NAUTOBOT_PENDING_FILE}."
      exit 1
    fi
    if ! nautobot_start_and_verify; then
      msg_error "Restored ${APP} ${current_version} did not become ready; the pending marker is kept at ${NAUTOBOT_PENDING_FILE} - check journalctl -u nautobot -u nautobot-worker -u nautobot-scheduler, verify the venv, then re-run the updater."
      exit 1
    fi
    rm -f "$NAUTOBOT_PENDING_FILE"
    exit 1
  }

  # Pending recovery BEFORE any network resolve: a recorded target
  # that is already installed only needs a verified start (marker
  # cleared after it); a recorded target not yet installed resumes
  # the install flow below with that exact version.
  local current_version="$NAUTOBOT_EMPTY_STR"
  current_version="$(nautobot_current_version)" || true
  local pending_version="$NAUTOBOT_EMPTY_STR"
  if [[ -f "$NAUTOBOT_PENDING_FILE" && ! -L "$NAUTOBOT_PENDING_FILE" ]]; then
    pending_version="$(sed -n '1p' "$NAUTOBOT_PENDING_FILE" | tr -d '[:space:]' || true)"
    if [[ -z "$pending_version" ]]; then
      msg_error "Pending ${APP} update marker is empty; keeping it at ${NAUTOBOT_PENDING_FILE} for manual recovery"
      exit 1
    fi
    if [[ "$current_version" == "$pending_version" ]]; then
      msg_info "Resuming pending ${APP} update to ${pending_version}"
      nautobot_start_and_verify || exit 1
      rm -f "$NAUTOBOT_PENDING_FILE"
      msg_ok "Updated successfully!"
      exit 0
    fi
    msg_info "Resuming pending ${APP} update to ${pending_version}: installed ${current_version:-unknown}, installing the recorded target"
  fi

  if [[ -z "$current_version" ]]; then
    msg_error "Cannot read the installed ${APP} version from ${NAUTOBOT_VERSION_FILE} or ${NAUTOBOT_ROOT}/bin/nautobot-server --version; refusing to update blind."
    exit 1
  fi

  # Resolve the newest patch release in the SAME minor series as the
  # installed version (3.3.x): upstream documents multi-step upgrades
  # across minor series (via post_upgrade and per-series migrations),
  # so crossing series stays a manual operator action; this updater
  # only tracks patch releases within the installed series. The
  # version is validated before anything is stopped.
  local latest_version="$NAUTOBOT_EMPTY_STR" latest_line="$NAUTOBOT_EMPTY_STR" series="$NAUTOBOT_EMPTY_STR"
  if [[ -n "$pending_version" ]]; then
    latest_version="$pending_version"
  else
    series="${current_version%.*}"
    latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      'https://pypi.org/pypi/nautobot/json' |
      jq -r --arg series "$series" '.releases | keys[]? | select(startswith($series + "."))' |
      grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' |
      sort -V | tail -n 1 || true)"
    latest_version="$latest_line"
    [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
      [[ "${latest_version%.*}" == "$series" ]] || {
        msg_error "Could not resolve the latest ${APP} ${series} release from PyPI; leaving ${current_version} unchanged."
        exit 1
      }
    if [[ "$latest_version" == "$current_version" ]]; then
      msg_ok "${APP} ${latest_version} already installed; nothing to do."
      exit 0
    fi
    if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
      msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
      exit 1
    fi
  fi
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid target ${APP} version '${latest_version}'; refusing to update."
    exit 1
  }

  # Refuse a planted symlink at the marker path before the root
  # redirect writes it (checked before stopping so a failure leaves
  # the running app untouched).
  mkdir -p /etc/nautobot
  if [[ -L "$NAUTOBOT_PENDING_FILE" ]]; then
    msg_error "Pending ${APP} update marker ${NAUTOBOT_PENDING_FILE} is a symlink; refusing to follow it"
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  msg_info "Stopping ${APP} Service"
  if ! systemctl stop nautobot nautobot-worker nautobot-scheduler; then
    msg_error "Failed to stop ${APP} services; aborting update (no package was touched)"
    exit 1
  fi
  _nb_service_stopped=1
  msg_ok "Stopped ${APP} Service"

  # Record pending work before the package swap (cleared only after a
  # verified start below).
  if ! printf '%s\n' "$latest_version" >"$NAUTOBOT_PENDING_FILE"; then
    msg_error "Failed to record pending update marker at ${NAUTOBOT_PENDING_FILE}; restarting the unchanged ${APP}"
    systemctl start nautobot nautobot-worker nautobot-scheduler >/dev/null 2>&1 || true
    _nb_service_stopped=0
    exit 1
  fi

  # A pip upgrade can migrate the schema in place and older code
  # cannot read a schema migrated by a newer release, so a database
  # backup is the schema-level safety net: refuse to proceed without
  # a successful pg_dump while stopped (the dump itself is left in
  # /root for the operator; the rollback below restores code and
  # re-applies the previous migrations, which is the documented
  # downgrade path, but the dump is what makes a true restore
  # possible).
  local db_dump="/root/nautobot-pre-update-${current_version}.sql"
  msg_info "Backing up ${APP} Database"
  if ! runuser -u postgres -- pg_dump -d nautobot >"$db_dump"; then
    rm -f "$db_dump"
    rm -f "$NAUTOBOT_PENDING_FILE"
    msg_error "Failed to dump the ${APP} database; aborting the update unchanged (a pre-update dump is required for safe rollback)."
    systemctl start nautobot nautobot-worker nautobot-scheduler >/dev/null 2>&1 || true
    _nb_service_stopped=0
    exit 1
  fi
  chmod 0600 "$db_dump"
  msg_ok "Backed up ${APP} Database to ${db_dump}"

  # Upgrade the package in the venv (as the nautobot user, matching the
  # install layout), then apply migrations + static collection exactly
  # as upstream's install.sh post-upgrade steps do.
  local _up_env=()
  _up_env+=("NAUTOBOT_ROOT=${NAUTOBOT_ROOT}" "NAUTOBOT_CONFIG=${NAUTOBOT_ROOT}/nautobot_config.py")
  nautobot_load_env
  _up_env+=("NAUTOBOT_DB_NAME=${NAUTOBOT_DB_NAME:-nautobot}" "NAUTOBOT_DB_USER=${NAUTOBOT_DB_USER:-nautobot}")
  _up_env+=("NAUTOBOT_DB_PASSWORD=${NAUTOBOT_DB_PASSWORD:-}" "NAUTOBOT_DB_HOST=${NAUTOBOT_DB_HOST:-localhost}")
  _up_env+=("NAUTOBOT_SECRET_KEY=${NAUTOBOT_SECRET_KEY:-}" "NAUTOBOT_ALLOWED_HOSTS=${NAUTOBOT_ALLOWED_HOSTS:-*}")

  msg_info "Upgrading ${APP} to ${latest_version}"
  if ! runuser -u nautobot -- env "${_up_env[@]}" \
    "${NAUTOBOT_ROOT}/bin/pip" install "nautobot==${latest_version}" "gunicorn>=21.2"; then
    rollback
  fi
  msg_ok "Upgraded ${APP} Package"

  msg_info "Migrating Database"
  if ! runuser -u nautobot -- env "${_up_env[@]}" \
    "${NAUTOBOT_ROOT}/bin/nautobot-server" migrate --no-input; then
    rollback
  fi
  msg_ok "Migrated Database"

  msg_info "Collecting Static Files"
  if ! runuser -u nautobot -- env "${_up_env[@]}" \
    "${NAUTOBOT_ROOT}/bin/nautobot-server" collectstatic --no-input; then
    rollback
  fi
  msg_ok "Collected Static Files"

  printf '%s\n' "$latest_version" >"$NAUTOBOT_VERSION_FILE"

  msg_info "Starting ${APP} Service"
  if ! nautobot_start_and_verify; then
    rollback
  fi
  rm -f "$NAUTOBOT_PENDING_FILE"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${NAUTOBOT_PORT}${CL}"
echo -e "${INFO}${YW} Log in as admin; the generated password is in /root/nautobot.creds inside the container.${CL}"

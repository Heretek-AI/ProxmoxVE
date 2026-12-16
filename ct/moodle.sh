#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/moodle/moodle

APP="Moodle"
var_tags="${var_tags:-lms;education;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_moodle_wwwroot to the public origin (for example
# https://moodle.example.com) before creating the container when using
# a TLS reverse proxy; empty seeds the loopback origin
# http://127.0.0.1:18128. Optional bind overrides are validated the same
# way in the ct and install scripts; empty keeps loopback 127.0.0.1:18128.
export var_moodle_host="${var_moodle_host:-}"
export var_moodle_port="${var_moodle_port:-}"
export var_moodle_wwwroot="${var_moodle_wwwroot:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/moodle-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="moodle"
var_install="${NSAPP}-install"
color
catch_errors

# Stable runtime env/config outside the versioned tap keg. The env file
# holds the generated PostgreSQL password and is mode 0600; the editable
# config.php (seeded from the tap package sample) persists next to it.
MOODLE_ENV_FILE="/opt/moodle/moodle.env"
MOODLE_HEALTH_PATH="/login/index.php"
MOODLE_DEFAULT_PORT="18128"

# Read one KEY from the runtime env file without printing secrets.
# Callers pass only the fixed key names below.
moodle_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MOODLE_ENV_FILE" 2>/dev/null | tail -n 1
}

moodle_env_host() {
  local host=""
  if [[ -s "$MOODLE_ENV_FILE" ]]; then
    host="$(moodle_env_value MOODLE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

moodle_env_port() {
  local port=""
  if [[ -s "$MOODLE_ENV_FILE" ]]; then
    port="$(moodle_env_value MOODLE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$MOODLE_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MOODLE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
moodle_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded probe of the Moodle login page. The packaged PHP built-in
# server speaks plain HTTP on the configured loopback bind and answers
# GET /login/index.php with HTTP 200 and an HTML login document once
# the database is initialized and the service is serving.
moodle_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"<title>"* ]]
}

moodle_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(moodle_probe_host "$(moodle_env_host)")"
  port="$(moodle_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}${MOODLE_HEALTH_PATH}"
    ;;
  *)
    probe_url="${probe_host}:${port}${MOODLE_HEALTH_PATH}"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if moodle_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (upgrade, restart, or probe failure).
moodle_rollback_and_probe() {
  if tap_pkg_rollback moodle; then
    ln -sf /opt/moodle/current/bin/moodle /usr/local/bin/moodle
    systemctl restart moodle || true
    if moodle_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the login health probe; check journalctl -u moodle"
    fi
  else
    msg_error "Rollback failed; check journalctl -u moodle"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/moodle/current && ! -x /opt/moodle/current/bin/moodle ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$MOODLE_ENV_FILE" ]]; then
    msg_error "Moodle env file ${MOODLE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone package's launcher resolves PHP from PATH; it was
  # installed with PHP 8.4 by the installer. Fail before touching the
  # tap package if the runtime no longer answers with a supported line.
  local php_version=""
  php_version="$(php -r 'echo PHP_VERSION;' 2>/dev/null || true)"
  case "$php_version" in
  8.3.* | 8.4.*) ;;
  *)
    msg_error "Moodle requires PHP 8.3/8.4 on PATH (found: ${php_version:-none}); reinstall ${APP} to provision PHP 8.4."
    exit 1
    ;;
  esac

  # The standalone publish job creates per-package rolling/versioned
  # releases (moodle-latest / moodle-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/moodle-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"5.3.2":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="5.3.2"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/moodle/current 2>/dev/null || true)
  if ! tap_pkg_update moodle "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/moodle/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      moodle_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/moodle/current/bin/moodle /usr/local/bin/moodle
  msg_ok "Updated ${APP} package"

  msg_info "Running Moodle database upgrade (admin/cli/upgrade.php)"
  # Run the schema upgrade against the stopped application with the
  # database still up: catch_errors stops only the app service, never
  # the bundled PostgreSQL unit. Moodle upgrades are forward-only, so a
  # best-effort code rollback cannot undo applied schema changes.
  systemctl stop moodle || true
  if ! MOODLE_ENV_FILE="$MOODLE_ENV_FILE" /usr/local/bin/moodle upgrade --non-interactive; then
    msg_error "Moodle database upgrade failed on the updated package; rolling back code (database schema may remain upgraded)"
    moodle_rollback_and_probe
    exit 1
  fi
  msg_ok "Moodle database upgrade completed"

  msg_info "Purging Moodle caches"
  if ! MOODLE_ENV_FILE="$MOODLE_ENV_FILE" /usr/local/bin/moodle purge-caches; then
    msg_warn "Cache purge reported an error; continuing to restart and probe the updated service"
  fi
  msg_ok "Purged Moodle caches"

  msg_info "Restarting Service"
  if ! systemctl restart moodle; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    moodle_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing PHP extension or an incompatible
  # config). Probe the login page before reporting success; on failure
  # roll back, restart the previous version, and probe that too.
  if moodle_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the login health probe on the updated package; rolling back"
  moodle_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Moodle LMS (plain HTTP on the container address through the packaged PHP built-in server; no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Runtime env and generated database secret: /opt/moodle/moodle.env (mode 0600); editable config: /opt/moodle/config.php (mode 0600); operator credential copy: /root/moodle-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s Administrator username is admin; the generated password is only in /root/moodle-credentials.txt. Sign in and change it immediately.%s\n%s%s PostgreSQL 17 runs in this container (database and user moodle); the generated password lives only in the files above and is never regenerated over an existing env file.%s\n%s%s The service binds loopback 127.0.0.1:%s by default (MOODLE_HOST/MOODLE_PORT/MOODLE_WWWROOT in /opt/moodle/moodle.env). Front it with a TLS reverse proxy on your public hostname for LAN or public use; set MOODLE_WWWROOT to that public origin and restart: systemctl restart moodle. Do not expose the plain-HTTP bind raw to the internet. PHP built-in server is for small single-instance use; institutional scale needs nginx/Apache + PHP-FPM over /opt/moodle/current/libexec/moodle-app/public.%s\n%s%s Moodle scheduled tasks run via moodle-cron.timer (moodle cron every minute); check journalctl -u moodle -u moodle-cron.service if tasks or backups stop.%s\n%s%s Updates run tap_pkg_update with the exact pinned version 5.3.2 (the per-package moodle-latest release ships a releases-shaped manifest, so latest fails closed; the pin is kept in step with homebrew-tap pkg/packages.json), run moodle upgrade --non-interactive, restart, and gate on the /login/index.php probe, rolling back code (database migrations stay forward-only) when upgrade/restart/probe fails. The env file, config and moodledata live outside the versioned tap keg so updates never orphan them. Licensed GPL-3.0-or-later.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback moodle && systemctl restart moodle%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${MOODLE_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${MOODLE_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

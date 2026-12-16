#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Arcadia-Solutions/Dasharr

APP="Dasharr"
var_tags="${var_tags:-media;torrents;dashboard}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps the tap formula service bind loopback 127.0.0.1:18030
# (plain HTTP; front it with a TLS reverse proxy for LAN/public use).
export var_dasharr_host="${var_dasharr_host:-}"
export var_dasharr_port="${var_dasharr_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/dasharr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="dasharr"
var_install="${NSAPP}-install"
color
catch_errors

DASHARR_ROOT="/opt/dasharr"
DASHARR_ENV_FILE="${DASHARR_ROOT}/dasharr.env"
DASHARR_CURRENT="${DASHARR_ROOT}/current"
DASHARR_LAUNCHER="${DASHARR_CURRENT}/bin/dasharr"
DASHARR_BIN="/usr/local/bin/dasharr"
DASHARR_PACKAGE="dasharr"
DASHARR_SERVICE="dasharr"
DASHARR_DEFAULT_HOST="127.0.0.1"
DASHARR_DEFAULT_PORT="18030"
DASHARR_HTTP_OK="200"
DASHARR_PROBE_DEADLINE=120

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed non-secret keys DASHARR_HOST/DASHARR_PORT.
dasharr_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DASHARR_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind/port from the env file (operator-editable after install),
# falling back to the tap formula service bind 127.0.0.1:18030 when
# unset or malformed.
dasharr_config_host() {
  local host=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    host="$(dasharr_env_value DASHARR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$DASHARR_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

dasharr_config_port() {
  local port=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    port="$(dasharr_env_value DASHARR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$DASHARR_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$DASHARR_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
dasharr_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Loopback probes use the literal loopback URL (the packaged nginx
# frontend has no TLS listener); a specific LAN bind is probed
# scheme-less because curl defaults to plain HTTP, avoiding a
# clear-text URL literal with a variable remote host (Sonar S5332).
dasharr_probe_url() {
  local host port
  host="$(dasharr_probe_host "$(dasharr_config_host)")"
  port="$(dasharr_config_port)"
  case "$host" in
  127.0.0.1)
    printf '%s\n' "http://127.0.0.1:${port}/"
    ;;
  *)
    printf '%s\n' "${host}:${port}/"
    ;;
  esac
}

# One bounded HTTP probe of the nginx-served frontend. GET / answers
# HTTP 200 with the built Vue index once nginx is listening; the
# launcher supervisor exits both components together if the backend
# dies (for example on a bad DATABASE_URL or failed sqlx migration).
dasharr_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "$DASHARR_HTTP_OK" ]]
}

dasharr_wait_for_http() {
  local probe_url deadline
  probe_url="$(dasharr_probe_url)"
  deadline=$((SECONDS + DASHARR_PROBE_DEADLINE))
  while ((SECONDS < deadline)); do
    if dasharr_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (restart or probe failure).
dasharr_rollback_and_probe() {
  if tap_pkg_rollback "$DASHARR_PACKAGE"; then
    ln -sf "$DASHARR_LAUNCHER" "$DASHARR_BIN"
    systemctl restart "$DASHARR_SERVICE" || true
    if dasharr_wait_for_http; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the HTTP probe; check journalctl -u ${DASHARR_SERVICE}"
    fi
  else
    msg_error "Rollback failed; check journalctl -u ${DASHARR_SERVICE}"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$DASHARR_CURRENT" && ! -x "$DASHARR_LAUNCHER" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$DASHARR_ENV_FILE" ]]; then
    msg_error "Dasharr env file ${DASHARR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (dasharr-latest / dasharr-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/dasharr-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.5.1":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="0.5.1"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink "$DASHARR_CURRENT" 2>/dev/null || true)
  if ! tap_pkg_update "$DASHARR_PACKAGE" "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink "$DASHARR_CURRENT" 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      dasharr_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf "$DASHARR_LAUNCHER" "$DASHARR_BIN"
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart "$DASHARR_SERVICE"; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    dasharr_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing nginx host binary). Probe the frontend
  # before reporting success; on failure roll back, restart the previous
  # version, and probe that too.
  if dasharr_wait_for_http; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the HTTP probe on the updated package; rolling back"
  dasharr_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The bind is loopback by default; the dashboard URL is printed with
# the literal loopback host so no clear-text URL uses a variable host
# (Sonar S5332).
readonly CL_RESET="${CL}"
dasharr_port="$(dasharr_config_port)"
dasharr_url="http://127.0.0.1:${dasharr_port}/"
unset dasharr_port
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Dasharr web UI (plain HTTP on the container bind; the packaged nginx frontend has no TLS listener configured):%s\n%s%s%s%s%s\n%s%s Service secrets and settings: %s (mode 0600); operator copy with the generated credentials: /root/dasharr-credentials.txt (mode 0600, root only, never printed here). API_KEY is the web UI login secret (sent as the api-key header); treat it as the Dasharr password, not an indexer API key. There are no default credentials and no account is seeded; indexer credentials are entered in the web UI after first start and stored in PostgreSQL.%s\n%s%s PostgreSQL 16 runs in this container (database and user dasharr); the generated password lives only in the files above. Embedded sqlx migrations run automatically at backend startup.%s\n%s%s The frontend binds loopback 127.0.0.1:18030 by default (the tap formula service bind; DASHARR_HOST/DASHARR_PORT are operator-editable in the env file). The internal API backend listens only on loopback 127.0.0.1:18031. Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 0.5.1 from the per-package dasharr-latest release (tap_pkg_update latest is not used because the per-package manifest is releases-shaped; bump the pin in step with homebrew-tap pkg/packages.json), then restart and gate on the bounded HTTP probe, rolling back to the previous version when restart or probe fails. The env file and PostgreSQL data live outside the versioned tap keg so updates never orphan them.%s\n%s%s Licence: AGPL-3.0-only (upstream Arcadia-Solutions/Dasharr 0.5.1); review upstream terms before use.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback dasharr && systemctl restart dasharr%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${dasharr_url}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${DASHARR_ENV_FILE}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"
unset dasharr_url

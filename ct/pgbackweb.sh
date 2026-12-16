#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eduardolat/pgbackweb

APP="PG Back Web"
var_tags="${var_tags:-backup;postgresql;database}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps the tap formula service bind loopback 127.0.0.1:18015
# (plain HTTP). Set var_pgbackweb_host/var_pgbackweb_port only when you
# must bind another IPv4 address or port at creation time; afterwards
# PBW_LISTEN_HOST/PBW_LISTEN_PORT in the env file are operator-editable.
export var_pgbackweb_host="${var_pgbackweb_host:-}"
export var_pgbackweb_port="${var_pgbackweb_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/pgbackweb-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="pgbackweb"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services env file). It holds
# the database password and PBW_ENCRYPTION_KEY, so it is mode 0600.
PGBACKWEB_ENV_FILE="/opt/pgbackweb/pgbackweb.env"

# Upstream validate.ListenHost accepts only an IPv4 dotted quad (no host
# names and no IPv6), so accept each octet in 0-255 and nothing else.
pgbackweb_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

pgbackweb_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit candidate; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    return 1
  fi
  return 0
}

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below. The file
# is not sourced: parse the supported systemd EnvironmentFile subset
# (comment/blank lines, whitespace around KEY and VALUE, single/double
# quotes with backslash escapes inside double quotes, last assignment
# wins) without evaluating shell syntax.
pgbackweb_env_value() {
  local key="$1" line key_part raw ch value="" esc=0
  [[ -r "$PGBACKWEB_ENV_FILE" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == '#'* || "$line" == ';'* ]] && continue
    [[ "$line" == *=* ]] || continue
    key_part="${line%%=*}"
    key_part="${key_part%"${key_part##*[![:space:]]}"}"
    [[ "$key_part" == "$key" ]] || continue
    raw="${line#*=}"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    case "$raw" in
    \'*)
      raw="${raw#\'}"
      if [[ "$raw" == *\'* ]]; then
        value="${raw%%\'*}"
      else
        value=""
      fi
      ;;
    \"*)
      raw="${raw#\"}"
      value=""
      esc=0
      while [[ -n "$raw" ]]; do
        ch="${raw:0:1}"
        raw="${raw:1}"
        if ((esc)); then
          case "$ch" in
          n) value+=$'\n' ;;
          t) value+=$'\t' ;;
          r) value+=$'\r' ;;
          '"') value+='"' ;;
          \\) value+="\\" ;;
          *) value+="\\${ch}" ;;
          esac
          esc=0
        elif [[ "$ch" == \\ ]]; then
          esc=1
        elif [[ "$ch" == '"' ]]; then
          break
        else
          value+="$ch"
        fi
      done
      ;;
    *)
      value="${raw%"${raw##*[![:space:]]}"}"
      ;;
    esac
  done <"$PGBACKWEB_ENV_FILE"
  printf '%s\n' "$value"
}

# PBW_LISTEN_HOST/PBW_LISTEN_PORT from the env file (operator-editable),
# falling back to the tap formula service bind loopback 127.0.0.1:18015
# when unset or malformed.
pgbackweb_env_host() {
  local host=""
  local fallback="${PGBACKWEB_HOST:-127.0.0.1}"
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    host="$(pgbackweb_env_value PBW_LISTEN_HOST)"
  fi
  if ! pgbackweb_host_valid "$host"; then
    host="$fallback"
  fi
  printf '%s\n' "$host"
}

pgbackweb_env_port() {
  local port=""
  local fallback="${PGBACKWEB_PORT:-18015}"
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    port="$(pgbackweb_env_value PBW_LISTEN_PORT)"
  fi
  if ! pgbackweb_port_valid "$port"; then
    port="$fallback"
  fi
  printf '%s\n' "$port"
}

# Optional PBW_PATH_PREFIX from the env file, restricted to URL-safe path
# segments (including '+', which upstream v0.6.2 accepts) so it can be
# appended to the local probe URL. Empty or malformed values fall back to
# the unprefixed routes.
pgbackweb_env_path_prefix() {
  local prefix=""
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    prefix="$(pgbackweb_env_value PBW_PATH_PREFIX)"
  fi
  if [[ -n "$prefix" ]]; then
    case "$prefix" in
    /*)
      ;;
    *)
      prefix=""
      ;;
    esac
    case "$prefix" in
    *[!A-Za-z0-9/._~+-]* | */ | *..* | *//*)
      prefix=""
      ;;
    *)
      ;;
    esac
  fi
  printf '%s\n' "$prefix"
}

# Probe host for a configured bind: only the wildcard bind is mapped to
# 127.0.0.1; specific loopback addresses (for example 127.0.0.2) and LAN
# binds are probed at the configured address.
pgbackweb_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Local probe URL. Upstream v0.6.2 mounts GET /api/v1/health under the
# optional path prefix and answers HTTP 200 with JSON
# {"server_healthy":true} once the server is serving. Loopback binds
# probe the literal loopback URL; a specific LAN bind is probed
# scheme-less (curl defaults to plain HTTP, the only protocol this
# server speaks).
pgbackweb_probe_url() {
  local probe_host port prefix
  probe_host="$(pgbackweb_probe_host "$(pgbackweb_env_host)")"
  port="$(pgbackweb_env_port)"
  prefix="$(pgbackweb_env_path_prefix)"
  case "$probe_host" in
  127.*)
    printf 'http://%s:%s%s/api/v1/health\n' "$probe_host" "$port" "$prefix"
    ;;
  *)
    printf '%s:%s%s/api/v1/health\n' "$probe_host" "$port" "$prefix"
    ;;
  esac
}

# One bounded probe of the upstream health route. Checks both the 200
# status and the server_healthy true token in the JSON body.
pgbackweb_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"server_healthy"'* && "$body" == *'true'* ]]
}

pgbackweb_wait_for_health() {
  local deadline probe_url
  probe_url="$(pgbackweb_probe_url)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if pgbackweb_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run the keg-local goose migrations (idempotent). The env file is not
# sourced (its unquoted values are not shell-safe per the formula
# caveats); only PBW_POSTGRES_CONN_STRING is read and passed to goose via
# the environment so the password never appears in argv. Never prints the
# connection string.
pgbackweb_run_migrate() {
  local migrations_dir="/opt/pgbackweb/current/share/pgbackweb/migrations"
  local conn=""
  if [[ ! -d "$migrations_dir" ]]; then
    msg_error "PG Back Web migrations not found at ${migrations_dir}; the tap package did not stage them."
    return 1
  fi
  if ! command -v goose >/dev/null 2>&1; then
    msg_error "goose CLI not found on PATH; reinstall PG Back Web to provision it."
    return 1
  fi
  conn="$(pgbackweb_env_value PBW_POSTGRES_CONN_STRING)"
  if [[ -z "$conn" ]]; then
    msg_error "PBW_POSTGRES_CONN_STRING is empty in ${PGBACKWEB_ENV_FILE}; refusing to run migrations."
    return 1
  fi
  local rc=0
  GOOSE_DRIVER=postgres GOOSE_DBSTRING="$conn" goose -dir "$migrations_dir" up || rc=$?
  unset conn
  return "$rc"
}

# Roll the tap package back, relink the binary, restart the previous
# version, and probe it. Used when an update that changed the active
# package fails (migrations, restart, or probe failure).
pgbackweb_rollback_and_probe() {
  if tap_pkg_rollback pgbackweb; then
    ln -sf /opt/pgbackweb/current/bin/pgbackweb /usr/local/bin/pgbackweb
    systemctl restart pgbackweb || true
    if pgbackweb_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/v1/health probe; check journalctl -u pgbackweb"
    fi
  else
    msg_error "Rollback failed; check journalctl -u pgbackweb"
  fi
}

# Restart and probe the package that was already active. Used when the
# update attempt did not change /opt/pgbackweb/current (same version
# reinstall), so tap_pkg_rollback has no .previous rollback point and
# must not be invoked (it would fail or select a stale older version).
pgbackweb_restart_and_probe() {
  ln -sf /opt/pgbackweb/current/bin/pgbackweb /usr/local/bin/pgbackweb
  systemctl restart pgbackweb || true
  if pgbackweb_wait_for_health; then
    msg_error "Restarted the existing ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Existing ${APP} version also failed the /api/v1/health probe; check journalctl -u pgbackweb"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/pgbackweb/current && ! -x /opt/pgbackweb/current/bin/pgbackweb ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PGBACKWEB_ENV_FILE" ]]; then
    msg_error "PG Back Web env file ${PGBACKWEB_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v goose >/dev/null 2>&1; then
    msg_error "goose CLI not found on PATH; reinstall ${APP} to provision it before updating."
    exit 1
  fi

  # The standalone publish job creates a per-package rolling release
  # (pgbackweb-latest, never the repository-wide latest), so point
  # tap-pkg at that tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/pgbackweb-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest, so resolving "latest" finds no entry and fails closed. Keep
  # the pin in step with homebrew-tap pkg/packages.json; a newer tap
  # build is picked up when this script's pin is bumped.
  local version="0.6.2"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before="" current_after="" package_changed=0
  current_before=$(readlink /opt/pgbackweb/current 2>/dev/null || true)
  if ! tap_pkg_update pgbackweb "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after=$(readlink /opt/pgbackweb/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      pgbackweb_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  current_after=$(readlink /opt/pgbackweb/current 2>/dev/null || true)
  if [[ "$current_after" != "$current_before" ]]; then
    package_changed=1
  fi
  ln -sf /opt/pgbackweb/current/bin/pgbackweb /usr/local/bin/pgbackweb
  msg_ok "Updated ${APP} package"

  msg_info "Running PG Back Web database migrations (goose)"
  # Migrations run against the stopped new version with PostgreSQL still
  # up: catch_errors stops only the app service, never the PostgreSQL
  # unit.
  systemctl stop pgbackweb || true
  if ! pgbackweb_run_migrate; then
    # Migrations are forward-only: a failed goose run may have applied
    # some migrations. Rolling the code back is best-effort when the
    # attempt actually changed the package; otherwise restart the same
    # package without a rollback point; the probe confirms it serves.
    if [[ "$package_changed" == "1" ]]; then
      msg_error "goose migrations failed on the updated package; rolling back"
      pgbackweb_rollback_and_probe
    else
      msg_error "goose migrations failed on the unchanged package; restarting it"
      pgbackweb_restart_and_probe
    fi
    exit 1
  fi
  msg_ok "PG Back Web database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart pgbackweb; then
    if [[ "$package_changed" == "1" ]]; then
      msg_error "Failed to restart ${APP} on the updated package; rolling back"
      pgbackweb_rollback_and_probe
    else
      msg_error "Failed to restart ${APP} on the unchanged package; retrying it"
      pgbackweb_restart_and_probe
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe the health route before reporting success; on failure
  # roll back when the package changed, otherwise restart the unchanged
  # package, and probe that too.
  if pgbackweb_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  if [[ "$package_changed" == "1" ]]; then
    msg_error "${APP} did not pass the /api/v1/health probe on the updated package; rolling back"
    pgbackweb_rollback_and_probe
  else
    msg_error "${APP} did not pass the /api/v1/health probe on the unchanged package; restarting it"
    pgbackweb_restart_and_probe
  fi
  exit 1
}

start
build_container
description

# The dashboard address is printed scheme-less; the preceding line tells
# clients it is plain HTTP with no TLS listener configured.
msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} PG Back Web dashboard (plain HTTP on the container address; upstream has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18015${CL}"
echo -e "${INFO}${YW} The installer creates no default account or credentials. On first start open /auth/create-first-user to create the first admin user promptly, then configure databases, destinations, and webhooks in the UI.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18015 by default (the tap formula service bind; upstream's default is 0.0.0.0:8085). For LAN or public use set PBW_LISTEN_HOST (an IPv4 literal) and PBW_LISTEN_PORT in /opt/pgbackweb/pgbackweb.env, put your own TLS reverse proxy on your public hostname in front of the bind, list proxies you control in PBW_TRUSTED_PROXIES, allow trusted private webhook CIDRs in PBW_WEBHOOK_ALLOWED_CIDRS if needed, and restart: systemctl restart pgbackweb. Never expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Secrets: PostgreSQL password and PBW_ENCRYPTION_KEY live only in /opt/pgbackweb/pgbackweb.env (mode 0600); the generated database password also lives in /root/pgbackweb-db-credentials.txt (mode 0600, root only). Values are never printed and existing secrets are preserved across reinstalls. A new PBW_ENCRYPTION_KEY cannot decrypt stored secrets; back up both files with the PostgreSQL data.${CL}"
echo -e "${INFO}${YW} PostgreSQL 18 runs in this container (database/user pgbackweb), matching upstream's compose postgres:18. PG Back Web shells out to hardcoded Debian paths /usr/lib/postgresql/<major>/bin/{psql,pg_dump} (PostgreSQL 13-19, no PATH lookup), so install matching postgresql-client-<major> packages for every other server version you back up. Local destinations write to the fixed /backups directory, linked to /opt/pgbackweb/var/pgbackweb/backups.${CL}"
echo -e "${INFO}${YW} Migrations run once at install with goose from /opt/pgbackweb/current/share/pgbackweb/migrations; the service never migrates on its own, and updates re-run goose after each package swap. Reset a forgotten password with /opt/pgbackweb/current/libexec/change-password after exporting PBW_ENCRYPTION_KEY and PBW_POSTGRES_CONN_STRING from the env file in your shell (do not source the unquoted env file).${CL}"
echo -e "${INFO}${YW} Updates are pinned to homebrew-tap 0.6.2 from the pgbackweb-latest release; the per-package manifest is releases-shaped, so latest resolution fails closed. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback pgbackweb && systemctl restart pgbackweb${CL}"

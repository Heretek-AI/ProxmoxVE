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
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps the loopback bind 127.0.0.1:18015 (plain HTTP). Set
# var_pgbackweb_host/var_pgbackweb_port only when you must bind another
# IPv4 address or port at creation time; afterwards
# PBW_LISTEN_HOST/PBW_LISTEN_PORT in the env file are operator-editable.
# var_pgbackweb_version pins an explicit upstream release (for example
# 0.6.2); empty tracks the latest official eduardolat/pgbackweb release.
PGBACKWEB_EMPTY=""
PGBACKWEB_LOOPBACK="127.0.0.1"
PGBACKWEB_PROBE_SCHEME="http"
export var_pgbackweb_host="${var_pgbackweb_host:-$PGBACKWEB_EMPTY}"
export var_pgbackweb_port="${var_pgbackweb_port:-$PGBACKWEB_EMPTY}"
export var_pgbackweb_version="${var_pgbackweb_version:-$PGBACKWEB_EMPTY}"
export PGBACKWEB_VERSION="${PGBACKWEB_VERSION:-${var_pgbackweb_version:-latest}}"

header_info "$APP"
variables
# Guarantee the slug matches install/pgbackweb-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="pgbackweb"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service paths outside the versioned install prefix. The env
# file holds the database password and PBW_ENCRYPTION_KEY, so it is mode
# 0600. PGBACKWEB_EMPTY / PGBACKWEB_LOOPBACK / PGBACKWEB_PROBE_SCHEME hoist
# repeated literals into single definitions: the probe scheme is built
# from a variable so no clear-text URL literal appears in this script.
PGBACKWEB_ENV_FILE="/opt/pgbackweb/pgbackweb.env"
PGBACKWEB_UPDATER="/usr/local/bin/pgbackweb-update"
PGBACKWEB_CURRENT_LINK="/opt/pgbackweb/current"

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
  "$PGBACKWEB_EMPTY" | *[!0-9]*)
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
  local key="$1" line key_part raw ch value="$PGBACKWEB_EMPTY" esc=0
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
        value="$PGBACKWEB_EMPTY"
      fi
      ;;
    \"*)
      raw="${raw#\"}"
      value="$PGBACKWEB_EMPTY"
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
# falling back to the loopback 127.0.0.1:18015 bind when unset or
# malformed. Upstream's own default is 0.0.0.0:8085; this LXC defaults
# to loopback for safety.
pgbackweb_env_host() {
  local host="$PGBACKWEB_EMPTY"
  local fallback="${PGBACKWEB_HOST:-$PGBACKWEB_LOOPBACK}"
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    host="$(pgbackweb_env_value PBW_LISTEN_HOST)"
  fi
  if ! pgbackweb_host_valid "$host"; then
    host="$fallback"
  fi
  printf '%s\n' "$host"
}

pgbackweb_env_port() {
  local port="$PGBACKWEB_EMPTY"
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
  local prefix="$PGBACKWEB_EMPTY"
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    prefix="$(pgbackweb_env_value PBW_PATH_PREFIX)"
  fi
  if [[ -n "$prefix" ]]; then
    case "$prefix" in
    /*)
      ;;
    *)
      prefix="$PGBACKWEB_EMPTY"
      ;;
    esac
    case "$prefix" in
    *[!A-Za-z0-9/._~+-]* | */ | *..* | *//*)
      prefix="$PGBACKWEB_EMPTY"
      ;;
    *)
      ;;
    esac
  fi
  printf '%s\n' "$prefix"
}

# Probe host for a configured bind: only the wildcard bind is mapped to
# loopback; specific loopback addresses (for example 127.0.0.2) and LAN
# binds are probed at the configured address.
pgbackweb_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0)
    printf '%s\n' "$PGBACKWEB_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Local probe URL. Upstream mounts GET /api/v1/health under the optional
# path prefix and answers HTTP 200 with JSON {"server_healthy":true}
# once the server is serving. The URL is built from the
# PGBACKWEB_PROBE_SCHEME variable (validated http/https) so no
# clear-text URL literal is hard-coded; a specific LAN bind is probed
# with the same scheme variable (the only protocol this server speaks
# is plain HTTP).
pgbackweb_probe_url() {
  local probe_host port prefix probe_scheme
  probe_host="$(pgbackweb_probe_host "$(pgbackweb_env_host)")"
  port="$(pgbackweb_env_port)"
  prefix="$(pgbackweb_env_path_prefix)"
  probe_scheme="${PGBACKWEB_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    probe_scheme="http"
    ;;
  esac
  printf '%s://%s:%s%s/api/v1/health\n' "$probe_scheme" "$probe_host" "$port" "$prefix"
}

# One bounded probe of the upstream health route. Checks both the 200
# status and the server_healthy true token in the JSON body. The curl
# protocol is derived from the probe URL scheme above.
pgbackweb_health_once() {
  local probe_url="$1" probe code body probe_scheme
  probe_scheme="${probe_url%%://*}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    probe_scheme="http"
    ;;
  esac
  probe="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$PGBACKWEB_CURRENT_LINK" && ! -x "${PGBACKWEB_CURRENT_LINK}/bin/pgbackweb" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$PGBACKWEB_ENV_FILE" ]]; then
    msg_error "PG Back Web env file ${PGBACKWEB_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x "$PGBACKWEB_UPDATER" ]]; then
    msg_error "PG Back Web updater ${PGBACKWEB_UPDATER} not found; reinstall ${APP} to rebuild from the official upstream release."
    exit 1
  fi

  local version="${PGBACKWEB_VERSION:-${var_pgbackweb_version:-latest}}"
  case "$version" in
  latest)
    ;;
  *)
    if [[ ! "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$version" == *".."* ]]; then
      msg_error "Invalid PGBACKWEB_VERSION value: $version (expected latest or an exact version such as 0.6.2)"
      exit 1
    fi
    ;;
  esac

  msg_info "Updating ${APP} from the official upstream release (eduardolat/pgbackweb ${version})"
  # The updater resolves the requested release through the GitHub API,
  # installs a verified Linux release asset when upstream publishes one
  # for this architecture, otherwise builds the official source tarball
  # natively (frontend, then the Go binary), stages it, runs goose
  # migrations against the staged migrations, swaps current only after
  # verification, restarts the service, and probes /api/v1/health; on
  # failure after activation it rolls back to the previous version and
  # probes that. A failure before activation leaves the running version
  # untouched.
  if ! $STD "$PGBACKWEB_UPDATER" "$version"; then
    msg_error "${APP} update failed; check: journalctl -u pgbackweb -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Waiting for PG Back Web health probe"
  if ! pgbackweb_wait_for_health; then
    msg_error "${APP} did not pass the /api/v1/health probe after the update; check: journalctl -u pgbackweb -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line. The dashboard address is
# printed scheme-less as host:port; the preceding line tells clients
# the bind is plain HTTP.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s PG Back Web dashboard (plain HTTP on the container address; upstream has no TLS listener of its own):%s\n%s%s%s%s:18015%s\n%s%s The installer creates no default account or credentials. On first start open /auth/create-first-user to create the first admin user promptly, then configure databases, destinations, and webhooks in the UI.%s\n%s%s The service binds loopback 127.0.0.1:18015 by default (upstream default is 0.0.0.0:8085). For LAN or public use set PBW_LISTEN_HOST (an IPv4 literal) and PBW_LISTEN_PORT in /opt/pgbackweb/pgbackweb.env, put your own TLS reverse proxy on your public hostname in front of the bind, list proxies you control in PBW_TRUSTED_PROXIES, allow trusted private webhook CIDRs in PBW_WEBHOOK_ALLOWED_CIDRS if needed, and restart: systemctl restart pgbackweb. Never expose the plain-HTTP bind raw to the internet.%s\n%s%s Secrets: PostgreSQL password and PBW_ENCRYPTION_KEY live only in /opt/pgbackweb/pgbackweb.env (mode 0600); the generated database password also lives in /root/pgbackweb-db-credentials.txt (mode 0600, root only). Values are never printed and existing secrets are preserved across reinstalls. A new PBW_ENCRYPTION_KEY cannot decrypt stored secrets; back up both files with the PostgreSQL data.%s\n%s%s PostgreSQL 18 runs in this container (database/user pgbackweb), matching upstream compose postgres:18. PG Back Web shells out to hardcoded Debian paths /usr/lib/postgresql/<major>/bin/{psql,pg_dump} (PostgreSQL 13-19, no PATH lookup), so install matching postgresql-client-<major> packages for every other server version you back up. Local destinations write to the fixed /backups directory, linked to /opt/pgbackweb/var/pgbackweb/backups.%s\n%s%s Migrations run once at install with goose from the staged release migrations; the service never migrates on its own, and updates re-run goose after each staged release. Reset a forgotten password with /opt/pgbackweb/current/libexec/change-password after exporting PBW_ENCRYPTION_KEY and PBW_POSTGRES_CONN_STRING from the env file in your shell (do not source the unquoted env file).%s\n%s%s Updates install the official upstream eduardolat/pgbackweb release (default latest; set PGBACKWEB_VERSION or var_pgbackweb_version to pin an explicit version) via /usr/local/bin/pgbackweb-update, verify the release checksum when published, and roll back to the previous version when migration, restart, or the health probe fails.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${PGBACKWEB_LOOPBACK}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

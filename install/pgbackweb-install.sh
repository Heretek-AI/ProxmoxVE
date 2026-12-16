#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eduardolat/pgbackweb

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# PG Back Web settings. All values can be preset for unattended installs.
#   PGBACKWEB_VERSION       Tap package version (default: 0.6.2, the
#                           version pinned by homebrew-tap pkg/packages.json
#                           and its formula; exact versions only, because the
#                           per-package manifest is releases-shaped and
#                           "latest" resolution fails closed)
#   PGBACKWEB_HOST          Listen address written to the env file as
#                           PBW_LISTEN_HOST (default: var_pgbackweb_host from
#                           the ct script, else 127.0.0.1, the tap formula
#                           service bind). It must be an IPv4 literal:
#                           upstream rejects host names and IPv6. Set
#                           0.0.0.0 or a LAN address only behind a TLS
#                           reverse proxy; the server speaks plain HTTP.
#   PGBACKWEB_PORT          Listen port (default: var_pgbackweb_port from the
#                           ct script, else 18015, the tap registry port;
#                           upstream's default is 8085)
#   TAP_ARCH                Tap package arch (default: linux-x86_64, the only
#                           arch the standalone pipeline publishes for this
#                           package)
#   TAP_RELEASE_BASE        Tap release base override (default: the
#                           per-package pgbackweb-latest rolling release)
# The tap package is the pgbackweb Go binary plus the change-password helper
# and pinned goose SQL migrations under share/pgbackweb/migrations. PostgreSQL
# 18 is external to the package and runs in this container via the core
# setup_postgresql helpers (database and user "pgbackweb"), mirroring
# upstream's compose postgres:18. The installer generates the database
# password once and PBW_ENCRYPTION_KEY once into the mode-0600 per-service env
# file and never regenerates them over an existing env file: a new
# PBW_ENCRYPTION_KEY cannot decrypt stored destination/database credentials,
# and a new database password breaks the matching PostgreSQL role. goose
# (pinned pressly/goose release, checksum verified) applies the keg migrations
# once before the service is enabled and on every update, because the service
# never migrates on its own. Upstream validates PBW_LISTEN_HOST as an IPv4
# literal, and psql/pg_dump are looked up only at the hardcoded Debian paths
# /usr/lib/postgresql/<major>/bin/ (PostgreSQL 13-19); the local backup
# destination is the fixed /backups directory with no relocation env knob, so
# the installer links /backups to a writable stable directory inside the LXC.
PGBACKWEB_VERSION="${PGBACKWEB_VERSION:-0.6.2}"
PGBACKWEB_HOST="${PGBACKWEB_HOST:-${var_pgbackweb_host:-127.0.0.1}}"
PGBACKWEB_PORT="${PGBACKWEB_PORT:-${var_pgbackweb_port:-18015}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file outside the versioned tap keg (the
# standalone analogue of the formula's brew-services env file). It
# holds the database password and PBW_ENCRYPTION_KEY, so it is mode 0600.
PGBACKWEB_ENV_FILE="/opt/pgbackweb/pgbackweb.env"
PGBACKWEB_CREDS_FILE="/root/pgbackweb-db-credentials.txt"
PGBACKWEB_VAR_DIR="/opt/pgbackweb/var/pgbackweb"
PGBACKWEB_BACKUPS_DIR="${PGBACKWEB_VAR_DIR}/backups"
# Local backup destinations write to the fixed /backups directory upstream;
# link it to the writable stable directory inside the container.
PGBACKWEB_BACKUPS_LINK="/backups"
# Pinned goose release used to apply the pinned SQL migrations shipped in the
# tap keg. Both assets come from the official pressly/goose release
# checksums.txt for this version; a mismatched checksum fails closed.
PGBACKWEB_GOOSE_VERSION="3.30.2"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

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

if ! pgbackweb_port_valid "$PGBACKWEB_PORT"; then
  msg_error "Invalid PGBACKWEB_PORT value: $PGBACKWEB_PORT (expected a port number 1-65535)"
  exit 1
fi
if ! pgbackweb_host_valid "$PGBACKWEB_HOST"; then
  msg_error "Invalid PGBACKWEB_HOST value: $PGBACKWEB_HOST (expected an IPv4 listen address such as 127.0.0.1 or 0.0.0.0; upstream rejects host names and IPv6)"
  exit 1
fi
if [[ "$PGBACKWEB_VERSION" == "latest" || ! "$PGBACKWEB_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PGBACKWEB_VERSION" == *".."* ]]; then
  msg_error "Invalid PGBACKWEB_VERSION value: $PGBACKWEB_VERSION (expected an exact version such as 0.6.2; latest resolution fails closed on the releases-shaped manifest)"
  exit 1
fi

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

# PBW_LISTEN_HOST/PBW_LISTEN_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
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

# Run the keg-local goose migrations once (idempotent). The env file is
# not sourced (its unquoted values are not shell-safe per the formula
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

# Create the stable local backup directory and link the fixed /backups path
# to it without clobbering an existing directory or operator-managed symlink.
# Prints the resulting state (created, linked, or preserved) and fails when
# /backups exists as a non-directory, non-symlink entry.
pgbackweb_ensure_backups_link() {
  local dir="${PGBACKWEB_BACKUPS_DIR:-/opt/pgbackweb/var/pgbackweb/backups}"
  local link="${PGBACKWEB_BACKUPS_LINK:-/backups}"
  local target=""
  mkdir -p "$dir" || return 1
  chmod 700 "$dir" || return 1
  if [[ -L "$link" ]]; then
    target="$(readlink "$link" 2>/dev/null || true)"
    if [[ "$target" == "$dir" ]]; then
      printf '%s\n' "linked"
    else
      printf '%s\n' "preserved"
    fi
    return 0
  fi
  if [[ -d "$link" ]]; then
    printf '%s\n' "preserved"
    return 0
  fi
  if [[ -e "$link" ]]; then
    return 1
  fi
  ln -s "$dir" "$link" || return 1
  printf '%s\n' "created"
}

# Map the tap arch to the pinned goose release asset name.
pgbackweb_goose_asset_name() {
  case "$1" in
  linux-x86_64)
    printf '%s\n' "goose_linux_x86_64"
    ;;
  linux-aarch64)
    printf '%s\n' "goose_linux_arm64"
    ;;
  *)
    return 1
    ;;
  esac
}

# Expected sha256 from pressly/goose v3.30.2 checksums.txt for each asset.
pgbackweb_goose_expected_sha256() {
  case "$1" in
  linux-x86_64)
    printf '%s\n' "82d5818c1f33a28396822ce6bbaa18d05ee1c4591ed4b2257a2395743f2d12b5"
    ;;
  linux-aarch64)
    printf '%s\n' "405956e6af9cfc4d585423eadccdce74c337b51d632986c83bbeeb763d235730"
    ;;
  *)
    return 1
    ;;
  esac
}

# Install the pinned goose migration CLI. Skips the download only when an
# installed /usr/local/bin/goose already matches the pinned checksum.
pgbackweb_install_goose() {
  local dest="/usr/local/bin/goose"
  local asset="" expected="" tmp="" url="" actual=""
  if ! asset="$(pgbackweb_goose_asset_name "$TAP_ARCH")"; then
    msg_error "Unsupported TAP_ARCH value for goose: $TAP_ARCH"
    return 1
  fi
  expected="$(pgbackweb_goose_expected_sha256 "$TAP_ARCH")"
  if [[ -x "$dest" ]] && printf '%s  %s\n' "$expected" "$dest" | sha256sum -c --status 2>/dev/null; then
    return 0
  fi
  tmp="$(mktemp)" || return 1
  url="https://github.com/pressly/goose/releases/download/v${PGBACKWEB_GOOSE_VERSION}/${asset}"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 120 -o "$tmp" "$url"; then
    rm -f "$tmp"
    msg_error "Failed to download goose ${PGBACKWEB_GOOSE_VERSION} from ${url}"
    return 1
  fi
  actual="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    rm -f "$tmp"
    msg_error "goose checksum mismatch (expected ${expected}, got ${actual}); refusing to install"
    return 1
  fi
  if ! install -m 0755 "$tmp" "$dest"; then
    rm -f "$tmp"
    msg_error "Failed to install goose to ${dest}; the existing file may be missing or incomplete; reprovision goose before retrying"
    return 1
  fi
  rm -f "$tmp"
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  unzip \
  wget \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 18"
PG_VERSION="18" setup_postgresql
if [[ ! -x /usr/lib/postgresql/18/bin/psql || ! -x /usr/lib/postgresql/18/bin/pg_dump ]]; then
  msg_error "PostgreSQL client binaries are missing under /usr/lib/postgresql/18/bin; PG Back Web looks up psql/pg_dump only at those hardcoded Debian paths."
  exit 1
fi
# The Debian/PGDG postgresql-18 package ships the contrib extensions the
# pgbackweb migrations create; fail closed if any required extension is
# missing instead of letting goose fail halfway through first install.
for pgbackweb_ext in uuid-ossp pgcrypto hstore; do
  if [[ ! -s "/usr/share/postgresql/18/extension/${pgbackweb_ext}.control" ]]; then
    msg_error "PostgreSQL 18 extension ${pgbackweb_ext} is missing; pgbackweb migrations require it."
    exit 1
  fi
done
unset pgbackweb_ext
msg_ok "Installed PostgreSQL 18"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"; then
  msg_error "Failed to fetch tap-pkg helper from ${COMMUNITY_SCRIPTS_URL}"
  exit 1
fi
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates a per-package rolling release
# (pgbackweb-latest, never the repository-wide latest) that carries the
# pinned 0.6.2 artifact. Point the helper there unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/pgbackweb-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing PG Back Web from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts array,
# but the per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.6.2":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install pgbackweb "$PGBACKWEB_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of pgbackweb failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=pgbackweb); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/pgbackweb/current/bin/pgbackweb ]]; then
  msg_error "Tap package activated but /opt/pgbackweb/current/bin/pgbackweb is missing or not executable."
  exit 1
fi
if [[ ! -x /opt/pgbackweb/current/libexec/change-password ]]; then
  msg_error "Tap package activated but /opt/pgbackweb/current/libexec/change-password is missing or not executable."
  exit 1
fi
if [[ ! -d /opt/pgbackweb/current/share/pgbackweb/migrations ]]; then
  msg_error "Tap package activated but /opt/pgbackweb/current/share/pgbackweb/migrations is missing."
  exit 1
fi
ln -sf /opt/pgbackweb/current/bin/pgbackweb /usr/local/bin/pgbackweb
msg_ok "Installed PG Back Web from the tap"

msg_info "Installing goose ${PGBACKWEB_GOOSE_VERSION}"
if ! pgbackweb_install_goose; then
  msg_error "Failed to provision goose ${PGBACKWEB_GOOSE_VERSION}; PG Back Web migrations cannot run without it."
  exit 1
fi
msg_ok "Installed goose ${PGBACKWEB_GOOSE_VERSION} (sha256 verified)"

msg_info "Seeding PG Back Web service environment and PostgreSQL database"
if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
  if [[ -z "$(pgbackweb_env_value PBW_ENCRYPTION_KEY)" || -z "$(pgbackweb_env_value PBW_POSTGRES_CONN_STRING)" ]]; then
    # Never regenerate over an existing env file: a new PBW_ENCRYPTION_KEY
    # cannot decrypt stored destination/database credentials and a new
    # database password breaks the matching PostgreSQL role. Fail closed
    # instead of silently rotating secrets.
    msg_error "Existing ${PGBACKWEB_ENV_FILE} is missing PBW_ENCRYPTION_KEY or PBW_POSTGRES_CONN_STRING; restore it or move it aside (secrets are never regenerated automatically)."
    exit 1
  fi
  msg_info "Existing ${PGBACKWEB_ENV_FILE} preserved; secrets not regenerated"
else
  pgbackweb_db_password="$(openssl rand -hex 32)"
  pgbackweb_encryption_key="$(openssl rand -hex 32)"
  mkdir -p "$(dirname "$PGBACKWEB_ENV_FILE")"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$PGBACKWEB_CREDS_FILE"
  )
  PG_DB_NAME="pgbackweb" PG_DB_USER="pgbackweb" PG_DB_PASS="$pgbackweb_db_password" PG_DB_CREDS_FILE="$PGBACKWEB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$PGBACKWEB_CREDS_FILE"
  pgbackweb_conn="postgresql://pgbackweb:${pgbackweb_db_password}@127.0.0.1:5432/pgbackweb?sslmode=disable"
  (
    umask 077
    {
      printf '# PG Back Web service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart pgbackweb\n'
      printf '# Do not source this file in a shell: its unquoted values are not\n'
      printf '# shell-safe (formula caveat). Export specific values instead.\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# PBW_ENCRYPTION_KEY cannot decrypt stored destination/database\n'
      printf '# credentials, and a new database password breaks the PostgreSQL role.\n'
      printf 'PBW_ENCRYPTION_KEY=%s\n' "$pgbackweb_encryption_key"
      printf 'PBW_POSTGRES_CONN_STRING=%s\n' "$pgbackweb_conn"
      printf 'PBW_LISTEN_HOST=%s\n' "$PGBACKWEB_HOST"
      printf 'PBW_LISTEN_PORT=%s\n' "$PGBACKWEB_PORT"
      printf '# Optional values (uncomment and edit one KEY=value per line, then\n'
      printf '# restart the service). PBW_PATH_PREFIX must start with / and not\n'
      printf '# end with /. PBW_TRUSTED_PROXIES and PBW_WEBHOOK_ALLOWED_CIDRS are\n'
      printf '# comma-separated IPs/CIDRs; v0.6.2 rejects private webhook\n'
      printf '# destinations by default and ignores forwarded client addresses\n'
      printf '# unless the trusted proxy is listed.\n'
      printf '# TZ=UTC\n'
      printf '# PBW_PATH_PREFIX=\n'
      printf '# PBW_TRUSTED_PROXIES=\n'
      printf '# PBW_WEBHOOK_ALLOWED_CIDRS=\n'
    } >"$PGBACKWEB_ENV_FILE"
  )
  unset pgbackweb_db_password pgbackweb_encryption_key pgbackweb_conn
  msg_ok "Generated PG Back Web secrets into ${PGBACKWEB_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$PGBACKWEB_ENV_FILE"

msg_info "Creating PG Back Web state and local backup directories"
mkdir -p "$PGBACKWEB_VAR_DIR"
chmod 700 "$PGBACKWEB_VAR_DIR"
backups_link_state="$(pgbackweb_ensure_backups_link)" || {
  msg_error "${PGBACKWEB_BACKUPS_LINK} exists and is not a directory or symlink; cannot map the fixed local backup destination."
  exit 1
}
case "$backups_link_state" in
created)
  msg_ok "Linked ${PGBACKWEB_BACKUPS_LINK} to ${PGBACKWEB_BACKUPS_DIR}"
  ;;
linked)
  msg_ok "${PGBACKWEB_BACKUPS_LINK} already links to ${PGBACKWEB_BACKUPS_DIR}"
  ;;
preserved)
  msg_info "Existing ${PGBACKWEB_BACKUPS_LINK} preserved (operator-managed local backup target)"
  ;;
*)
  msg_error "Unexpected local backup link state: ${backups_link_state}"
  exit 1
  ;;
esac
unset backups_link_state

msg_info "Running PG Back Web database migrations (goose)"
if ! pgbackweb_run_migrate; then
  msg_error "goose migrations failed; the service was not enabled. Fix the database/env cause and re-run the installer (migrations are idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "PG Back Web database migrations applied"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/pgbackweb.service
[Unit]
Description=PG Back Web PostgreSQL backup web interface
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${PGBACKWEB_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/pgbackweb
WorkingDirectory=${PGBACKWEB_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q pgbackweb
systemctl restart pgbackweb
msg_ok "Created Service"

msg_info "Waiting for PG Back Web health probe"
if ! pgbackweb_wait_for_health; then
  msg_error "PG Back Web did not pass the /api/v1/health probe within 120 seconds on $(pgbackweb_env_host):$(pgbackweb_env_port). Check: journalctl -u pgbackweb"
  exit 1
fi
msg_ok "PG Back Web health probe passed"

case "$(pgbackweb_env_host)" in
127.*)
  msg_info "Note: PG Back Web binds loopback ($(pgbackweb_env_host):$(pgbackweb_env_port)) in plain HTTP. For LAN or public use set PBW_LISTEN_HOST (IPv4 literal) and PBW_LISTEN_PORT in ${PGBACKWEB_ENV_FILE}, put a TLS reverse proxy in front (upstream has no TLS listener), list proxies you control in PBW_TRUSTED_PROXIES for real client IPs, and restart: systemctl restart pgbackweb."
  ;;
*)
  msg_info "Warning: PG Back Web binds $(pgbackweb_env_host):$(pgbackweb_env_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network, and list trusted proxies in PBW_TRUSTED_PROXIES for real client IPs."
  ;;
esac
msg_info "Note: there are no default credentials and no admin account is seeded. Open /auth/create-first-user on first start to create the first admin user promptly. Reset a forgotten password with /opt/pgbackweb/current/libexec/change-password after exporting PBW_ENCRYPTION_KEY and PBW_POSTGRES_CONN_STRING from ${PGBACKWEB_ENV_FILE} in your shell (do not source the unquoted env file)."
msg_info "Note: PostgreSQL 18 runs in this container (database and user 'pgbackweb'); the generated password lives only in ${PGBACKWEB_ENV_FILE} and ${PGBACKWEB_CREDS_FILE} (both mode 0600, root only) and is never printed. PG Back Web shells out to psql/pg_dump at the hardcoded Debian paths /usr/lib/postgresql/<major>/bin/ (PostgreSQL 13-19, no PATH lookup): postgresql-client-18 is present for this server, and to back up another server major install the matching postgresql-client-<major> package."
msg_info "Note: local backup destinations write to the fixed /backups directory (linked to ${PGBACKWEB_BACKUPS_DIR}); remote restores shell out to wget and unzip, both installed. Upgrades are pinned to 0.6.2 from the pgbackweb-latest release (releases-shaped manifest, so latest resolution fails closed) and re-run goose migrations from /opt/pgbackweb/current/share/pgbackweb/migrations."

motd_ssh
customize
cleanup_lxc

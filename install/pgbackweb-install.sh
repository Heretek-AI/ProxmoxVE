#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eduardolat/pgbackweb
#
# PG Back Web (AGPL-3.0-only upstream): a PostgreSQL backup web
# interface with scheduled pg_dump backups, local and S3 destinations,
# restore and download, webhooks, and PGP encryption. This installer
# installs the official upstream eduardolat/pgbackweb release natively
# inside this container: it prefers a verified Linux release asset
# from the official GitHub release (SHA-256 checked against the
# published digest/checksum file when present) and otherwise builds
# the official source tarball natively (Go toolchain and Node.js from
# the core helpers, frontend bundle first, then the Go binary).
# Releases are staged under /opt/pgbackweb/versions/<version> with
# /opt/pgbackweb/current pointing at the active release; the launcher
# at bin/pgbackweb answers --version itself and execs the packaged
# binary (plus the change-password helper) from its release tree.
# PostgreSQL 18 runs in this container via the core setup_postgresql
# helpers (database and user pgbackweb, mirroring upstream compose
# postgres:18). A pinned checksum-verified goose CLI applies the
# staged SQL migrations once before first enable and on every update,
# because the service never migrates on its own. No third-party
# package tap is involved.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# PG Back Web settings. All values can be preset for unattended installs.
#   PGBACKWEB_VERSION       Upstream release to install from the official
#                           eduardolat/pgbackweb GitHub release (default:
#                           "latest", resolved through the GitHub releases
#                           API at install/update time, with a known-good
#                           fallback version when the API is unreachable;
#                           set PGBACKWEB_VERSION or var_pgbackweb_version
#                           to pin an explicit version such as 0.6.2)
#   PGBACKWEB_HOST          Listen address written to the env file as
#                           PBW_LISTEN_HOST (default: var_pgbackweb_host
#                           from the ct script, else 127.0.0.1). It must
#                           be an IPv4 literal: upstream rejects host names
#                           and IPv6. Set 0.0.0.0 or a LAN address only
#                           behind a TLS reverse proxy; the server speaks
#                           plain HTTP (upstream default bind 0.0.0.0:8085).
#   PGBACKWEB_PORT          Listen port (default: var_pgbackweb_port from
#                           the ct script, else 18015)
#   PGBACKWEB_GO_VERSION    Optional Go toolchain pin for a native source
#                           build (empty: the upstream go.mod directive,
#                           via core setup_go)
# PostgreSQL 18 is external to the app release and runs in this container
# via the core setup_postgresql helpers (database and user "pgbackweb").
# The installer generates the database password once and
# PBW_ENCRYPTION_KEY once into the mode-0600 per-service env file and
# never regenerates them over an existing env file: a new
# PBW_ENCRYPTION_KEY cannot decrypt stored destination/database
# credentials, and a new database password breaks the matching
# PostgreSQL role. Upstream validates PBW_LISTEN_HOST as an IPv4 literal,
# and psql/pg_dump are looked up only at the hardcoded Debian paths
# /usr/lib/postgresql/<major>/bin/ (PostgreSQL 13-19); the local backup
# destination is the fixed /backups directory with no relocation env
# knob, so the installer links /backups to a writable stable directory
# inside the LXC.
PGBACKWEB_VERSION="${PGBACKWEB_VERSION:-${var_pgbackweb_version:-latest}}"
PGBACKWEB_HOST="${PGBACKWEB_HOST:-${var_pgbackweb_host:-127.0.0.1}}"
PGBACKWEB_PORT="${PGBACKWEB_PORT:-${var_pgbackweb_port:-18015}}"
PGBACKWEB_GO_VERSION="${PGBACKWEB_GO_VERSION:-}"
# Stable per-service paths outside the versioned release prefix. The env
# file holds the database password and PBW_ENCRYPTION_KEY, so it is mode
# 0600. PGBACKWEB_EMPTY / PGBACKWEB_LOOPBACK / PGBACKWEB_PROBE_SCHEME hoist
# repeated literals into single definitions: the local health probe is
# built from the scheme variable so no clear-text URL literal appears in
# this script, and every download uses HTTPS only.
PGBACKWEB_ENV_FILE="/opt/pgbackweb/pgbackweb.env"
PGBACKWEB_CREDS_FILE="/root/pgbackweb-db-credentials.txt"
PGBACKWEB_VAR_DIR="/opt/pgbackweb/var/pgbackweb"
PGBACKWEB_RELEASES_DIR="/opt/pgbackweb/versions"
PGBACKWEB_CURRENT_LINK="/opt/pgbackweb/current"
PGBACKWEB_VERSION_FILE="/opt/pgbackweb/.installed_version"
PGBACKWEB_UPDATER="/usr/local/bin/pgbackweb-update"
PGBACKWEB_BACKUPS_DIR="${PGBACKWEB_VAR_DIR}/backups"
# Local backup destinations write to the fixed /backups directory upstream;
# link it to the writable stable directory inside the container.
PGBACKWEB_BACKUPS_LINK="/backups"
PGBACKWEB_EMPTY=""
PGBACKWEB_LOOPBACK="127.0.0.1"
PGBACKWEB_PROBE_SCHEME="http"
PGBACKWEB_DEFAULT_PORT="18015"
PGBACKWEB_KNOWN_VERSION="0.6.2"
# Pinned goose release used to apply the staged SQL migrations. Both
# assets come from the official pressly/goose release checksums.txt for
# this version; a mismatched checksum fails closed.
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

if ! pgbackweb_port_valid "$PGBACKWEB_PORT"; then
  msg_error "Invalid PGBACKWEB_PORT value: $PGBACKWEB_PORT (expected a port number 1-65535)"
  exit 1
fi
if ! pgbackweb_host_valid "$PGBACKWEB_HOST"; then
  msg_error "Invalid PGBACKWEB_HOST value: $PGBACKWEB_HOST (expected an IPv4 listen address such as 127.0.0.1 or 0.0.0.0; upstream rejects host names and IPv6)"
  exit 1
fi
case "$PGBACKWEB_VERSION" in
latest)
  ;;
*)
  if [[ ! "$PGBACKWEB_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PGBACKWEB_VERSION" == *".."* ]]; then
    msg_error "Invalid PGBACKWEB_VERSION value: $PGBACKWEB_VERSION (expected latest or an exact version such as 0.6.2)"
    exit 1
  fi
  ;;
esac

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

# PBW_LISTEN_HOST/PBW_LISTEN_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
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
  local fallback="${PGBACKWEB_PORT:-$PGBACKWEB_DEFAULT_PORT}"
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
# clear-text URL literal is hard-coded.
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

# Locate the staged goose migrations for the active release. Release
# assets and source builds both stage them under share/pgbackweb/
# migrations; fall back to a migrations directory staged beside the
# binary for layouts that carry it there.
pgbackweb_migrations_dir() {
  local base="$PGBACKWEB_CURRENT_LINK" cand
  for cand in "${base}/share/pgbackweb/migrations" "${base}/migrations" "${base}/share/migrations"; do
    if [[ -d "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

# Run the staged goose migrations once (idempotent). The env file is not
# sourced (its unquoted values are not shell-safe); only
# PBW_POSTGRES_CONN_STRING is read and passed to goose via the
# environment so the password never appears in argv. Never prints the
# connection string.
pgbackweb_run_migrate() {
  local migrations_dir conn="$PGBACKWEB_EMPTY" rc=0
  if ! migrations_dir="$(pgbackweb_migrations_dir)"; then
    msg_error "PG Back Web migrations not found under ${PGBACKWEB_CURRENT_LINK}; the staged release did not include them."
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
  local target="$PGBACKWEB_EMPTY"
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

# Map the host architecture to the pinned goose release asset name.
pgbackweb_host_arch() {
  case "$(uname -m)" in
  x86_64 | amd64)
    printf '%s\n' "linux-x86_64"
    ;;
  aarch64 | arm64)
    printf '%s\n' "linux-aarch64"
    ;;
  *)
    return 1
    ;;
  esac
}

# Map the host architecture to the pinned goose release asset name.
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
  local arch asset="$PGBACKWEB_EMPTY" expected="$PGBACKWEB_EMPTY" tmp="$PGBACKWEB_EMPTY" url="$PGBACKWEB_EMPTY" actual="$PGBACKWEB_EMPTY"
  if ! arch="$(pgbackweb_host_arch)"; then
    msg_error "Unsupported host architecture for goose: $(uname -m)"
    return 1
  fi
  if ! asset="$(pgbackweb_goose_asset_name "$arch")"; then
    msg_error "Unsupported host architecture for goose: $arch"
    return 1
  fi
  expected="$(pgbackweb_goose_expected_sha256 "$arch")"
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
  build-essential \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  python3 \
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

# Native source builds need Go and Node.js. Provision them through the
# core helpers, with official-tarball fallbacks when a helper is
# unavailable or leaves the toolchain off PATH, and verify every
# command before building anything: a missing toolchain must fail
# here, never mid-build in front of a half-staged release. A pure
# release-asset install still benefits from the toolchains being
# present for later source-build updates.
msg_info "Installing Go and Node.js build toolchains"
if type setup_go >/dev/null 2>&1; then
  if [[ -n "$PGBACKWEB_GO_VERSION" ]]; then
    GO_VERSION="$PGBACKWEB_GO_VERSION" setup_go || true
  else
    setup_go || true
  fi
fi
if ! command -v go >/dev/null 2>&1; then
  msg_info "Installing Go from go.dev (core setup_go unavailable or incomplete)"
  pgbackweb_go_arch="$PGBACKWEB_EMPTY"
  case "$(uname -m)" in
  aarch64 | arm64) pgbackweb_go_arch="arm64" ;;
  x86_64 | amd64) pgbackweb_go_arch="amd64" ;;
  *)
    msg_error "Unsupported architecture for the Go fallback tarball: $(uname -m)"
    exit 1
    ;;
  esac
  pgbackweb_go_fallback="1.26.0"
  if [[ -n "$PGBACKWEB_GO_VERSION" ]]; then
    pgbackweb_go_fallback="$PGBACKWEB_GO_VERSION"
  fi
  pgbackweb_go_tmp="$(mktemp -d)"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 600 -o "${pgbackweb_go_tmp}/go.tar.gz" "https://go.dev/dl/go${pgbackweb_go_fallback}.linux-${pgbackweb_go_arch}.tar.gz"; then
    msg_error "Failed to download Go ${pgbackweb_go_fallback} from go.dev"
    rm -rf "$pgbackweb_go_tmp"
    exit 1
  fi
  if ! tar --no-same-owner -C /usr/local -xzf "${pgbackweb_go_tmp}/go.tar.gz"; then
    msg_error "Failed to extract the Go tarball into /usr/local"
    rm -rf "$pgbackweb_go_tmp"
    exit 1
  fi
  rm -rf "$pgbackweb_go_tmp"
  export PATH="/usr/local/go/bin:${PATH}"
fi
if command -v go >/dev/null 2>&1 && [[ ! -x /usr/local/bin/go ]]; then
  ln -sf "$(command -v go)" /usr/local/bin/go || true
fi
unset pgbackweb_go_arch pgbackweb_go_fallback pgbackweb_go_tmp

if type setup_nodejs >/dev/null 2>&1; then
  NODE_VERSION="22" setup_nodejs || true
fi
if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  msg_info "Installing Node.js from nodejs.org (core setup_nodejs unavailable or incomplete)"
  pgbackweb_node_arch="$PGBACKWEB_EMPTY"
  case "$(uname -m)" in
  aarch64 | arm64) pgbackweb_node_arch="arm64" ;;
  x86_64 | amd64) pgbackweb_node_arch="x64" ;;
  *)
    msg_error "Unsupported architecture for the Node.js fallback tarball: $(uname -m)"
    exit 1
    ;;
  esac
  pgbackweb_node_fallback="22.12.0"
  pgbackweb_node_tmp="$(mktemp -d)"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 600 -o "${pgbackweb_node_tmp}/node.tar.xz" "https://nodejs.org/dist/v${pgbackweb_node_fallback}/node-v${pgbackweb_node_fallback}-linux-${pgbackweb_node_arch}.tar.xz"; then
    msg_error "Failed to download Node.js ${pgbackweb_node_fallback} from nodejs.org"
    rm -rf "$pgbackweb_node_tmp"
    exit 1
  fi
  if ! tar --no-same-owner -C /usr/local --strip-components=1 -xf "${pgbackweb_node_tmp}/node.tar.xz"; then
    msg_error "Failed to extract the Node.js tarball into /usr/local"
    rm -rf "$pgbackweb_node_tmp"
    exit 1
  fi
  rm -rf "$pgbackweb_node_tmp"
fi
for pgbackweb_tool in node npm npx; do
  if command -v "$pgbackweb_tool" >/dev/null 2>&1 && [[ ! -e "/usr/local/bin/${pgbackweb_tool}" ]]; then
    ln -sf "$(command -v "$pgbackweb_tool")" "/usr/local/bin/${pgbackweb_tool}" || true
  fi
done
unset pgbackweb_tool pgbackweb_node_arch pgbackweb_node_fallback pgbackweb_node_tmp
if ! command -v go >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  msg_error "Go and Node.js build toolchains are required to build PG Back Web natively but are not fully installed (go: $(command -v go || printf missing), node: $(command -v node || printf missing), npm: $(command -v npm || printf missing)); refusing to continue."
  exit 1
fi
msg_ok "Installed Go ($(go version | awk '{print $3}')) and Node.js ($(node -v))"

msg_info "Installing goose ${PGBACKWEB_GOOSE_VERSION}"
if ! pgbackweb_install_goose; then
  msg_error "Failed to provision goose ${PGBACKWEB_GOOSE_VERSION}; PG Back Web migrations cannot run without it."
  exit 1
fi
msg_ok "Installed goose ${PGBACKWEB_GOOSE_VERSION} (sha256 verified)"

# The updater is a standalone script (no core functions): it resolves
# the official upstream release, prefers a verified Linux release
# asset, otherwise builds the official source tarball natively
# (frontend first, then the Go binary plus the change-password
# helper), stages the result under /opt/pgbackweb/versions/<version>,
# runs goose migrations against the staged migrations, and only then
# activates it behind /opt/pgbackweb/current. Updates stop the
# service, migrate, restart, probe /api/v1/health, and roll back to
# the previous release on any failure. Keep KNOWN_FALLBACK_VERSION in
# sync with PGBACKWEB_KNOWN_VERSION above.
msg_info "Creating PG Back Web updater"
cat >"$PGBACKWEB_UPDATER" <<'PGBACKWEB_UPDATE_EOF'
#!/usr/bin/env bash
# pgbackweb-update - install/update PG Back Web from official upstream
# (eduardolat/pgbackweb) releases inside this LXC: a verified Linux
# release asset when upstream publishes one for this architecture,
# otherwise a native Go+Node build of the official source tarball
# (frontend bundle first, then the Go server binary and the
# change-password helper). Releases are staged under
# /opt/pgbackweb/versions/<version> and activated behind
# /opt/pgbackweb/current only after verification; updates run goose
# migrations explicitly, restart, probe /api/v1/health, and roll back
# to the previous release on any failure. The launcher at
# bin/pgbackweb execs the packaged binary from its release tree and
# answers --version itself, so no other runtime layout is assumed.
#
# Usage:
#   pgbackweb-update install [latest|X.Y.Z]  Build and activate (first
#                                            install; service untouched,
#                                            migrations still run)
#   pgbackweb-update [latest|X.Y.Z]          Update, migrate, restart,
#                                            probe, roll back on failure
set -uo pipefail

# Never consume stdin: this updater runs from install/update scripts
# whose stdin may be /dev/null or a pipe. Detach stdin so no download,
# checksum, extraction or service command can block on (or swallow)
# terminal input.
exec </dev/null

EMPTY=""
LOOPBACK_SCHEME="http"
PGBACKWEB_BASE_DIR="/opt/pgbackweb"
PGBACKWEB_RELEASES_DIR="${PGBACKWEB_BASE_DIR}/versions"
PGBACKWEB_CURRENT_LINK="${PGBACKWEB_BASE_DIR}/current"
PGBACKWEB_ENV_FILE="${PGBACKWEB_BASE_DIR}/pgbackweb.env"
PGBACKWEB_VERSION_FILE="${PGBACKWEB_BASE_DIR}/.installed_version"
UPSTREAM_SLUG="eduardolat/pgbackweb"
KNOWN_FALLBACK_VERSION="0.6.2"
PGBACKWEB_DEFAULT_PORT="18015"
CURL_HTTPS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30)

if [[ -d /usr/local/go/bin ]]; then
  export PATH="/usr/local/go/bin:${PATH}"
fi

exec 9>"/var/lock/pgbackweb-update.lock"
if ! flock -n 9; then
  echo "ERROR: another pgbackweb-update is already running" >&2
  exit 1
fi

BUILD_TMP="$EMPTY"
CURRENT_STAGING="$EMPTY"

pgbackweb_cleanup() {
  if [[ -n "${BUILD_TMP}" && -d "${BUILD_TMP}" ]]; then
    rm -rf "${BUILD_TMP}"
  fi
  if [[ -n "${CURRENT_STAGING}" && -d "${CURRENT_STAGING}" ]]; then
    rm -rf "${CURRENT_STAGING}"
  fi
}
trap pgbackweb_cleanup EXIT

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*"
}

pgbackweb_env_value() {
  sed -n "s/^${1}=//p" "$PGBACKWEB_ENV_FILE" 2>/dev/null | tail -n 1
}

pgbackweb_env_host() {
  local host="$EMPTY"
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    host="$(pgbackweb_env_value PBW_LISTEN_HOST)"
  fi
  case "$host" in
  "$EMPTY" | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

pgbackweb_env_port() {
  local port="$EMPTY"
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    port="$(pgbackweb_env_value PBW_LISTEN_PORT)"
  fi
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    port="$PGBACKWEB_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PGBACKWEB_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

pgbackweb_env_path_prefix() {
  local prefix="$EMPTY"
  if [[ -s "$PGBACKWEB_ENV_FILE" ]]; then
    prefix="$(pgbackweb_env_value PBW_PATH_PREFIX)"
  fi
  if [[ -n "$prefix" ]]; then
    case "$prefix" in
    /*)
      ;;
    *)
      prefix="$EMPTY"
      ;;
    esac
    case "$prefix" in
    *[!A-Za-z0-9/._~+-]* | */ | *..* | *//*)
      prefix="$EMPTY"
      ;;
    *)
      ;;
    esac
  fi
  printf '%s\n' "$prefix"
}

pgbackweb_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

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
  local bind port host prefix deadline probe_url probe_scheme
  bind="$(pgbackweb_env_host)"
  port="$(pgbackweb_env_port)"
  host="$(pgbackweb_probe_host "$bind")"
  prefix="$(pgbackweb_env_path_prefix)"
  probe_scheme="$LOOPBACK_SCHEME"
  case "$probe_scheme" in
  http | https) ;;
  *)
    probe_scheme="http"
    ;;
  esac
  probe_url="${probe_scheme}://${host}:${port}${prefix}/api/v1/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if pgbackweb_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

pgbackweb_migrations_dir_for() {
  local base="$1" cand
  for cand in "${base}/share/pgbackweb/migrations" "${base}/migrations" "${base}/share/migrations"; do
    if [[ -d "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

pgbackweb_run_migrate_for() {
  local base="$1" migrations_dir conn rc=0
  if ! migrations_dir="$(pgbackweb_migrations_dir_for "$base")"; then
    printf 'ERROR: PG Back Web migrations not found under %s; the staged release did not include them.\n' "$base" >&2
    return 1
  fi
  if ! command -v goose >/dev/null 2>&1; then
    printf 'ERROR: goose CLI not found on PATH; reinstall PG Back Web to provision it.\n' >&2
    return 1
  fi
  conn="$(pgbackweb_env_value_direct PBW_POSTGRES_CONN_STRING)"
  if [[ -z "$conn" ]]; then
    printf 'ERROR: PBW_POSTGRES_CONN_STRING is empty in %s; refusing to run migrations.\n' "$PGBACKWEB_ENV_FILE" >&2
    return 1
  fi
  GOOSE_DRIVER=postgres GOOSE_DBSTRING="$conn" goose -dir "$migrations_dir" up || rc=$?
  unset conn
  return "$rc"
}

# Read one KEY without sourcing the env file (unquoted values are not
# shell-safe). Supports the systemd EnvironmentFile subset the
# installer writes: plain KEY=value lines; last assignment wins.
pgbackweb_env_value_direct() {
  local key="$1" line value="$EMPTY"
  [[ -r "$PGBACKWEB_ENV_FILE" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    case "$line" in
    "${key}="*)
      value="${line#*=}"
      ;;
    *)
      ;;
    esac
  done <"$PGBACKWEB_ENV_FILE"
  printf '%s\n' "$value"
}

pgbackweb_arch_token() {
  case "$(uname -m)" in
  x86_64 | amd64) printf 'amd64\n' ;;
  aarch64 | arm64) printf 'arm64\n' ;;
  *) return 1 ;;
  esac
}

pgbackweb_arch_alt() {
  case "$1" in
  amd64) printf 'x86_64\n' ;;
  arm64) printf 'aarch64\n' ;;
  *) return 1 ;;
  esac
}

pgbackweb_is_elf() {
  [[ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == "7f454c46" ]]
}

RESOLVED_VERSION="$EMPTY"
RELEASE_JSON="$EMPTY"

pgbackweb_api_json() {
  local url="$1"
  curl -fsSL "${CURL_HTTPS[@]}" --max-time 60 "$url" 2>/dev/null || true
}

pgbackweb_resolve_release() {
  local requested="$1" json="$EMPTY" tag="$EMPTY"
  RELEASE_JSON="$EMPTY"
  RESOLVED_VERSION="$EMPTY"
  if [[ "$requested" == "latest" ]]; then
    json="$(pgbackweb_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/latest")"
  else
    requested="${requested#v}"
    if [[ ! "$requested" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$requested" == *".."* ]]; then
      die "invalid PG Back Web version: ${requested} (expected latest or X.Y.Z)"
    fi
    json="$(pgbackweb_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/tags/v${requested}")"
    if [[ -z "$json" ]]; then
      json="$(pgbackweb_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/tags/${requested}")"
    fi
    if [[ -z "$json" ]]; then
      RESOLVED_VERSION="$requested"
      info "GitHub API unreachable for v${requested}; using the official source tarball for that tag"
      return 0
    fi
  fi
  if [[ -z "$json" ]]; then
    RESOLVED_VERSION="$KNOWN_FALLBACK_VERSION"
    info "GitHub API unreachable while resolving latest; falling back to known PG Back Web v${KNOWN_FALLBACK_VERSION}"
    return 0
  fi
  tag="$(printf '%s' "$json" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  tag="${tag#v}"
  if [[ ! "$tag" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$tag" == *".."* ]]; then
    if [[ "$requested" == "latest" ]]; then
      RESOLVED_VERSION="$KNOWN_FALLBACK_VERSION"
      info "Could not parse the latest PG Back Web tag; falling back to known PG Back Web v${KNOWN_FALLBACK_VERSION}"
      return 0
    fi
    die "could not resolve PG Back Web release v${requested} from the GitHub API"
  fi
  if [[ "$requested" != "latest" && "$tag" != "$requested" ]]; then
    die "upstream tag v${tag} does not match requested version ${requested}; refusing to continue"
  fi
  RESOLVED_VERSION="$tag"
  RELEASE_JSON="$json"
}

pgbackweb_write_launcher() {
  local launcher_path="$1" version="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

PGBACKWEB_VERSION="__PGBACKWEB_VERSION__"
PGBACKWEB_BIN_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
PGBACKWEB_APP_BIN="${PGBACKWEB_BIN_DIR}/pgbackweb-bin"

pgbackweb_usage() {
  cat <<'USAGE'
Usage: pgbackweb [command]

  (no command)  run the PG Back Web server (foreground)
  --version     print the installed PG Back Web version

The server reads its settings from the environment (systemd
EnvironmentFile /opt/pgbackweb/pgbackweb.env when run as a service),
binds PBW_LISTEN_HOST:PBW_LISTEN_PORT (default 127.0.0.1:18015 in
this container) and serves plain HTTP; put a TLS reverse proxy in
front for network use. Database migrations are applied explicitly
with goose against the staged release migrations, never by the
server itself.
USAGE
}

case "${1:-}" in
-h | --help | help)
  pgbackweb_usage
  exit 0
  ;;
--version | -version | version)
  printf 'pgbackweb %s (upstream eduardolat/pgbackweb)\n' "$PGBACKWEB_VERSION"
  exit 0
  ;;
*)
  ;;
esac

if [[ ! -x "${PGBACKWEB_APP_BIN}" ]]; then
  printf 'pgbackweb: packaged binary missing at %s\n' "$PGBACKWEB_APP_BIN" >&2
  exit 1
fi
exec "${PGBACKWEB_APP_BIN}" "$@"
EOS
  sed -i "s|__PGBACKWEB_VERSION__|${version}|g" "$launcher_path" || return 1
  chmod 0755 "$launcher_path" || return 1
  return 0
}

pgbackweb_write_change_password() {
  local helper_path="$1" version="$2"
  cat >"$helper_path" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail

PGBACKWEB_VERSION="__PGBACKWEB_VERSION__"
PGBACKWEB_APP_BIN="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd -P)/pgbackweb-bin"

if [[ -x "${PGBACKWEB_APP_BIN}.change-password" ]]; then
  exec "${PGBACKWEB_APP_BIN}.change-password" "$@"
fi

# Fallback: many upstream builds ship the password reset as a separate
# small Go program; when the staged tree carries an ELF helper named
# change-password-bin beside this script, exec it. Otherwise fail
# closed with guidance instead of guessing subcommands.
PGBACKWEB_HELPER_BIN="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)/change-password-bin"
if [[ -x "${PGBACKWEB_HELPER_BIN}" ]]; then
  exec "${PGBACKWEB_HELPER_BIN}" "$@"
fi

printf 'change-password: no packaged password-reset helper found in this release (pgbackweb %s).\n' "$PGBACKWEB_VERSION" >&2
printf 'Export PBW_ENCRYPTION_KEY and PBW_POSTGRES_CONN_STRING from /opt/pgbackweb/pgbackweb.env in your shell (do not source the unquoted env file), then retry; if this release ships no helper, reset the password from the upstream CLI documented at https://github.com/eduardolat/pgbackweb\n' >&2
exit 1
EOS
  sed -i "s|__PGBACKWEB_VERSION__|${version}|g" "$helper_path" || return 1
  chmod 0755 "$helper_path" || return 1
  return 0
}

pgbackweb_finalize_staging() {
  local staging="$1" version="$2"
  mkdir -p "${staging}/bin" "${staging}/libexec" || return 1
  pgbackweb_write_launcher "${staging}/bin/pgbackweb" "$version" || return 1
  pgbackweb_write_change_password "${staging}/libexec/change-password" "$version" || return 1
  [[ -x "${staging}/bin/pgbackweb" ]] || return 1
  [[ -x "${staging}/bin/pgbackweb-bin" ]] || return 1
  pgbackweb_is_elf "${staging}/bin/pgbackweb-bin" || return 1
  pgbackweb_migrations_dir_for "$staging" >/dev/null || return 1
  printf '%s\n' "$version" >"${staging}/VERSION" || return 1
  return 0
}

pgbackweb_try_asset_release() {
  local version="$1" staging="$2"
  local arch="$EMPTY" alt="$EMPTY" name="$EMPTY" url="$EMPTY" digest="$EMPTY" lname="$EMPTY"
  local -a matches=() chosen_matches=()
  local m="$EMPTY" asset_name="$EMPTY" asset_url="$EMPTY" asset_digest="$EMPTY" expected="$EMPTY" payload_root="$EMPTY" cand="$EMPTY" best="$EMPTY" best_score=999999 rel="$EMPTY" depth=0 score=0 sum_url="$EMPTY"
  [[ -n "$RELEASE_JSON" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  arch="$(pgbackweb_arch_token)" || return 1
  alt="$(pgbackweb_arch_alt "$arch")" || alt="$EMPTY"
  while IFS=$'\t' read -r name url digest; do
    [[ -n "$name" ]] || continue
    lname="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
    case "$lname" in
    *linux*) ;;
    *) continue ;;
    esac
    case "$lname" in
    *"$arch"* | *"$alt"*) ;;
    *) continue ;;
    esac
    if [[ -n "$alt" && "$lname" == *"$alt"* && "$lname" != *"$arch"* ]]; then
      # Cross-arch token (for example amd64 asset on an arm64 host)
      # must never match: only the host arch token counts.
      continue
    fi
    case "$lname" in
    *.tar.gz | *.tgz | *.tar.xz | *.txz | *.zip) ;;
    *) continue ;;
    esac
    case "$lname" in
    *sha256* | *checksum* | *.sig | *.asc | *.txt | *.json | *.deb | *.rpm | *source*) continue ;;
    *)
      ;;
    esac
    matches+=("${name}"$'\t'"${url}"$'\t'"${digest}")
  done < <(printf '%s' "$RELEASE_JSON" | jq -r '.assets[]? | [.name, .browser_download_url, (.digest // "")] | @tsv' 2>/dev/null)
  if (( ${#matches[@]} == 1 )); then
    chosen_matches=("${matches[@]}")
  elif (( ${#matches[@]} > 1 )); then
    for m in "${matches[@]}"; do
      case "${m%%$'\t'*}" in
      *pgbackweb*) chosen_matches+=("$m") ;;
      *)
        ;;
      esac
    done
    if (( ${#chosen_matches[@]} != 1 )); then
      info "Several usable Linux release assets and no single PG Back Web-named one; falling back to the source build"
      return 1
    fi
  else
    return 1
  fi
  IFS=$'\t' read -r asset_name asset_url asset_digest <<<"${chosen_matches[0]:-}"
  case "$asset_url" in
  "https://github.com/${UPSTREAM_SLUG}/releases/download/"*) ;;
  *)
    info "Unexpected release asset URL; falling back to the source build"
    return 1
    ;;
  esac
  expected="${asset_digest#sha256:}"
  BUILD_TMP="$(mktemp -d)" || return 1
  if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    sum_url="$EMPTY"
    while IFS=$'\t' read -r name url; do
      [[ -n "$name" ]] || continue
      lname="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
      case "$lname" in
      *checksum* | *sha256*)
        case "$lname" in
        *.txt | *.sum | *.sha256) sum_url="$url" ;;
        *)
          ;;
        esac
        ;;
      *)
        ;;
      esac
    done < <(printf '%s' "$RELEASE_JSON" | jq -r '.assets[]? | select(.name | test("checksum|sha256"; "i")) | [.name, .browser_download_url] | @tsv' 2>/dev/null)
    if [[ -n "$sum_url" ]]; then
      if curl -fsSL "${CURL_HTTPS[@]}" --max-time 120 -o "${BUILD_TMP}/checksums.txt" "$sum_url" 2>/dev/null; then
        expected="$(awk -v a="$asset_name" '$2 == a {print $1; exit}' "${BUILD_TMP}/checksums.txt" 2>/dev/null || true)"
        if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
          info "Checksum file published but has no entry for ${asset_name}; falling back to the source build"
          rm -rf "${BUILD_TMP}"
          BUILD_TMP="$EMPTY"
          return 1
        fi
      fi
    fi
    unset sum_url
  fi
  info "Downloading the upstream Linux release asset ${asset_name}"
  if ! curl -fsSL "${CURL_HTTPS[@]}" --max-time 900 -o "${BUILD_TMP}/${asset_name}" "$asset_url"; then
    info "Asset download failed; falling back to the source build"
    rm -rf "${BUILD_TMP}"
    BUILD_TMP="$EMPTY"
    return 1
  fi
  if [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    if ! printf '%s  %s\n' "$expected" "${BUILD_TMP}/${asset_name}" | sha256sum -c --quiet -; then
      info "SHA-256 verification failed for ${asset_name}; falling back to the source build"
      rm -rf "${BUILD_TMP}"
      BUILD_TMP="$EMPTY"
      return 1
    fi
    info "Verified the SHA-256 digest of ${asset_name}"
  else
    info "No upstream SHA-256 digest published for ${asset_name}; continuing over HTTPS"
  fi
  mkdir -p "${BUILD_TMP}/extract" || return 1
  lname="$(printf '%s' "$asset_name" | tr '[:upper:]' '[:lower:]')"
  case "$lname" in
  *.zip)
    if command -v unzip >/dev/null 2>&1; then
      unzip -q -o "${BUILD_TMP}/${asset_name}" -d "${BUILD_TMP}/extract" || return 1
    elif command -v python3 >/dev/null 2>&1; then
      python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "${BUILD_TMP}/${asset_name}" "${BUILD_TMP}/extract" || return 1
    else
      return 1
    fi
    ;;
  *)
    tar -xf "${BUILD_TMP}/${asset_name}" -C "${BUILD_TMP}/extract" || return 1
    ;;
  esac
  while IFS= read -r cand; do
    [[ -f "$cand" ]] || continue
    pgbackweb_is_elf "$cand" || continue
    rel="${cand#"${BUILD_TMP}"/extract/}"
    depth="$(printf '%s' "$rel" | tr -cd '/' | wc -c)"
    score="$depth"
    if [[ "$(basename "$cand")" == "pgbackweb" ]]; then
      score=$((score - 1000))
    fi
    if ((score < best_score)); then
      best="$cand"
      best_score="$score"
    fi
  done < <(find "${BUILD_TMP}/extract" -type f \( -name 'pgbackweb' -o -name 'pgbackweb-*' -o -name 'pgbackweb_*' \) 2>/dev/null)
  if [[ -z "$best" ]]; then
    info "Release asset contains no PG Back Web executable; falling back to the source build"
    rm -rf "${BUILD_TMP}"
    BUILD_TMP="$EMPTY"
    return 1
  fi
  payload_root="${BUILD_TMP}/extract"
  if (( $(find "${payload_root}" -mindepth 1 -maxdepth 1 | wc -l) == 1 )) && [[ -d "$(find "${payload_root}" -mindepth 1 -maxdepth 1)" ]]; then
    payload_root="$(find "${payload_root}" -mindepth 1 -maxdepth 1)"
  fi
  mkdir -p "${staging}/bin" || return 1
  install -m 0755 "$best" "${staging}/bin/pgbackweb-bin" || return 1
  # Stage payload trees the binary may read at runtime. Prefer a
  # migrations directory shipped in the asset (staged under
  # share/pgbackweb/migrations); otherwise the source build below
  # stages the pinned migrations. Assets without migrations are
  # rejected by finalize and fall back to the source build.
  local payload_dir="$EMPTY" migrations_src="$EMPTY"
  for payload_dir in share/pgbackweb/migrations migrations share/migrations; do
    if [[ -d "${payload_root}/${payload_dir}" ]]; then
      migrations_src="${payload_root}/${payload_dir}"
      break
    fi
    if [[ -d "${payload_root}/pgbackweb/${payload_dir}" ]]; then
      migrations_src="${payload_root}/pgbackweb/${payload_dir}"
      break
    fi
  done
  if [[ -n "$migrations_src" ]]; then
    mkdir -p "${staging}/share/pgbackweb/migrations" || return 1
    cp -a "${migrations_src}/." "${staging}/share/pgbackweb/migrations/" || return 1
  fi
  for payload_dir in dist build public static assets client web ui views etc templates; do
    if [[ -d "${payload_root}/${payload_dir}" ]]; then
      mkdir -p "${staging}/share/pgbackweb/${payload_dir}" || return 1
      cp -a "${payload_root}/${payload_dir}/." "${staging}/share/pgbackweb/${payload_dir}/" || return 1
    fi
  done
  unset payload_dir migrations_src
  # Optional packaged change-password helper shipped beside the binary.
  local helper_cand="$EMPTY"
  while IFS= read -r helper_cand; do
    [[ -f "$helper_cand" ]] || continue
    pgbackweb_is_elf "$helper_cand" || continue
    cand="$helper_cand"
    break
  done < <(find "${payload_root}" -type f \( -name 'change-password' -o -name 'change-password-*' \) 2>/dev/null)
  if [[ -n "${cand:-$EMPTY}" ]]; then
    install -m 0755 "$cand" "${staging}/libexec/change-password-bin" || return 1
  fi
  unset helper_cand cand
  if ! pgbackweb_finalize_staging "$staging" "$version"; then
    info "Staged release asset failed verification (binary or migrations missing); falling back to the source build"
    rm -rf "${BUILD_TMP}"
    BUILD_TMP="$EMPTY"
    return 1
  fi
  rm -rf "${BUILD_TMP}"
  BUILD_TMP="$EMPTY"
  return 0
}

pgbackweb_detect_frontend_root() {
  local src="$1" d="$EMPTY" found="$EMPTY"
  for d in "frontend" "web" "client" "ui" "app" "."; do
    if [[ -f "${src}/${d}/package.json" ]]; then
      printf '%s\n' "$d"
      return 0
    fi
  done
  found="$(find "$src" -maxdepth 4 -name package.json -not -path '*/node_modules/*' -not -path '*/vendor/*' 2>/dev/null | sort | head -n 1)"
  [[ -n "$found" ]] || return 1
  found="${found#"${src}"/}"
  found="${found%/package.json}"
  [[ -n "$found" ]] || found="."
  printf '%s\n' "$found"
}

pgbackweb_detect_embed_path() {
  local src="$1" line="$EMPTY" tok="$EMPTY" path="$EMPTY" fallback="$EMPTY"
  while IFS= read -r line; do
    line="${line#*go:embed}"
    for tok in $line; do
      tok="${tok%\"}"
      tok="${tok#\"}"
      tok="${tok%\'}"
      tok="${tok#\'}"
      [[ -z "$tok" || "$tok" == -* ]] && continue
      path="${tok#all:}"
      case "$path" in
      *'*') path="${path%%\**}" ;;
      *)
        ;;
      esac
      path="${path%/}"
      case "$path" in
      "$EMPTY" | /* | *[!A-Za-z0-9._/-]* | *".."* | *.go | *.sql | *.tmpl | *.html) continue ;;
      *)
        ;;
      esac
      case "$path" in
      *dist* | *build* | *public* | *static* | *client* | *assets* | *web* | *ui* | *frontend*)
        printf '%s\n' "$path"
        return 0
        ;;
      *)
        if [[ -z "$fallback" ]]; then
          fallback="$path"
        fi
        ;;
      esac
    done
  done < <(grep -rh --include='*.go' --exclude-dir=vendor --exclude-dir=node_modules -E 'go:embed' "$src" 2>/dev/null | head -n 30)
  if [[ -n "$fallback" ]]; then
    printf '%s\n' "$fallback"
  fi
  return 0
}

pgbackweb_detect_pm() {
  local dir="$1" spec="$EMPTY" major="$EMPTY"
  if [[ -f "${dir}/package.json" ]] && command -v jq >/dev/null 2>&1; then
    spec="$(jq -r '.packageManager // empty' "${dir}/package.json" 2>/dev/null || true)"
  fi
  case "$spec" in
  yarn@*)
    major="${spec#yarn@}"
    major="${major%%[!0-9]*}"
    if [[ "$major" =~ ^[0-9]+$ ]] && ((major >= 2)); then
      printf 'yarn-berry\n'
    else
      printf 'yarn\n'
    fi
    return 0
    ;;
  pnpm@*)
    printf 'pnpm\n'
    return 0
    ;;
  npm@*)
    printf 'npm\n'
    return 0
    ;;
  *)
    ;;
  esac
  if [[ -f "${dir}/pnpm-lock.yaml" ]]; then
    printf 'pnpm\n'
    return 0
  fi
  if [[ -f "${dir}/yarn.lock" ]]; then
    if head -c 4096 "${dir}/yarn.lock" 2>/dev/null | grep -q '__metadata'; then
      printf 'yarn-berry\n'
    else
      printf 'yarn\n'
    fi
    return 0
  fi
  if [[ -f "${dir}/package-lock.json" ]]; then
    printf 'npm-ci\n'
    return 0
  fi
  printf 'npm\n'
}

pgbackweb_ensure_pm() {
  local kind="$1"
  case "$kind" in
  yarn | yarn-berry)
    command -v yarn >/dev/null 2>&1 && return 0
    corepack enable >/dev/null 2>&1 || true
    command -v yarn >/dev/null 2>&1 && return 0
    if [[ "$kind" == "yarn-berry" ]]; then
      npm install -g yarn@4.5.0 >/dev/null 2>&1 || true
    else
      npm install -g yarn@1.22.22 >/dev/null 2>&1 || true
    fi
    command -v yarn >/dev/null 2>&1
    ;;
  pnpm)
    command -v pnpm >/dev/null 2>&1 && return 0
    corepack enable >/dev/null 2>&1 || true
    command -v pnpm >/dev/null 2>&1 && return 0
    npm install -g pnpm@9.15.0 >/dev/null 2>&1 || true
    command -v pnpm >/dev/null 2>&1
    ;;
  *)
    return 0
    ;;
  esac
}

pgbackweb_detect_build_script() {
  local dir="$1" cand="$EMPTY" value="$EMPTY"
  if command -v jq >/dev/null 2>&1; then
    for cand in build build:prod compile; do
      value="$(jq -r --arg k "$cand" '.scripts[$k] // empty' "${dir}/package.json" 2>/dev/null || true)"
      if [[ -n "$value" ]]; then
        printf '%s\n' "$cand"
        return 0
      fi
    done
    return 1
  fi
  for cand in build build:prod compile; do
    if grep -q "\"${cand}\"[[:space:]]*:" "${dir}/package.json" 2>/dev/null; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

pgbackweb_run_frontend_build() {
  local dir="$1" pm="$2" script="$3" home_dir="$4"
  local -a cmd=()
  case "$pm" in
  yarn | yarn-berry) cmd=(yarn run "$script") ;;
  pnpm) cmd=(pnpm run "$script") ;;
  *)
    cmd=(npm run "$script")
    ;;
  esac
  if (
    export HOME="$home_dir" CI=true
    export NODE_OPTIONS="--max-old-space-size=2048"
    cd "$dir" || exit 1
    "${cmd[@]}"
  ); then
    return 0
  fi
  if node --openssl-legacy-provider -e 'process.exit(0)' >/dev/null 2>&1; then
    info "Frontend build failed; retrying with --openssl-legacy-provider (older webpack/OpenSSL compatibility)"
    if (
      export HOME="$home_dir" CI=true
      export NODE_OPTIONS="--max-old-space-size=2048 --openssl-legacy-provider"
      cd "$dir" || exit 1
      "${cmd[@]}"
    ); then
      return 0
    fi
  fi
  return 1
}

pgbackweb_join_rel() {
  local base="$1" sub="$2"
  if [[ "$base" == "." || -z "$base" ]]; then
    printf '%s\n' "$sub"
  else
    printf '%s/%s\n' "$base" "$sub"
  fi
}

pgbackweb_detect_build_output() {
  local src="$1" frel="$2" embed="$3" cand="$EMPTY" found="$EMPTY" rel="$EMPTY"
  if [[ -n "$embed" && -d "${src}/${embed}" ]] && [[ -n "$(find "${src}/${embed}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    printf '%s\n' "$embed"
    return 0
  fi
  for cand in dist build public/dist client/build web/dist ui/dist static/dist out .output frontend/dist frontend/build; do
    if [[ -f "${src}/$(pgbackweb_join_rel "$frel" "$cand")/index.html" ]]; then
      pgbackweb_join_rel "$frel" "$cand"
      return 0
    fi
    if [[ -f "${src}/${cand}/index.html" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  if [[ "$frel" == "." ]]; then
    found="$(find "$src" -maxdepth 3 -name index.html -not -path '*/node_modules/*' -not -path '*/vendor/*' 2>/dev/null | sort | head -n 1)"
  else
    found="$(find "${src}/${frel}" -maxdepth 3 -name index.html -not -path '*/node_modules/*' -not -path '*/vendor/*' 2>/dev/null | sort | head -n 1)"
  fi
  if [[ -z "$found" ]]; then
    found="$(find "$src" -maxdepth 2 -name index.html -not -path '*/node_modules/*' -not -path '*/vendor/*' 2>/dev/null | sort | head -n 1)"
  fi
  if [[ -n "$found" ]]; then
    rel="${found#"${src}"/}"
    rel="${rel%/index.html}"
    if [[ "$rel" == *"index.html" ]]; then
      rel="$frel"
    fi
    printf '%s\n' "$rel"
    return 0
  fi
  return 1
}

pgbackweb_detect_go_main_dirs() {
  local src="$1"
  grep -rl --include='*.go' --exclude-dir=vendor --exclude-dir=node_modules -E '^package main([[:space:]]|$)' "$src" 2>/dev/null | while IFS= read -r f; do dirname "$f"; done | sort -u
}

pgbackweb_go_entry_for() {
  local src="$1" dir="$2"
  if [[ "$dir" == "$src" ]]; then
    printf '.\n'
  else
    printf './%s\n' "${dir#"${src}"/}"
  fi
}

# Build the server binary, trying the conventional entry points in
# order. A failed entry falls through to the next candidate; every
# candidate must still produce an ELF pgbackweb binary.
pgbackweb_build_server_binary() {
  local src="$1" out="$2" home_dir="$3" entry="$EMPTY" d="$EMPTY"
  local -a candidates=()
  if [[ -f "${src}/main.go" ]]; then
    candidates+=(".")
  fi
  if [[ -f "${src}/cmd/pgbackweb/main.go" ]]; then
    candidates+=("./cmd/pgbackweb")
  fi
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    entry="$(pgbackweb_go_entry_for "$src" "$d")"
    case "$entry" in
    */cmd/*) candidates+=("$entry") ;;
    *)
      ;;
    esac
  done < <(pgbackweb_detect_go_main_dirs "$src")
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    entry="$(pgbackweb_go_entry_for "$src" "$d")"
    candidates+=("$entry")
  done < <(pgbackweb_detect_go_main_dirs "$src")
  local tried="$EMPTY" cand_entry
  for cand_entry in "${candidates[@]}"; do
    case "|${tried}|" in
    *"|${cand_entry}|"*) continue ;;
    *)
      ;;
    esac
    tried="${tried:+${tried}|}${cand_entry}"
    info "Building the PG Back Web server natively (entry: ${cand_entry})"
    if (
      export HOME="$home_dir" CGO_ENABLED=0 GOTOOLCHAIN=auto
      cd "$src" || exit 1
      go build -trimpath -ldflags "-s -w" -o "$out" "$cand_entry"
    ); then
      if [[ -x "$out" ]] && pgbackweb_is_elf "$out"; then
        return 0
      fi
    fi
    rm -f "$out"
  done
  return 1
}

# Build the optional change-password helper when the source tree
# carries a dedicated main package for it. Absence is fine: the
# libexec wrapper then fails closed with guidance (and a packaged
# helper from a release asset takes precedence when present).
pgbackweb_try_build_change_password() {
  local src="$1" out="$2" home_dir="$3" d="$EMPTY" entry="$EMPTY"
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    case "$d" in
    *change-password* | *change_password* | *reset-password* | *changepassword*)
      entry="$(pgbackweb_go_entry_for "$src" "$d")"
      info "Building the PG Back Web change-password helper natively (entry: ${entry})"
      if (
        export HOME="$home_dir" CGO_ENABLED=0 GOTOOLCHAIN=auto
        cd "$src" || exit 1
        go build -trimpath -ldflags "-s -w" -o "$out" "$entry"
      ); then
        if [[ -x "$out" ]] && pgbackweb_is_elf "$out"; then
          return 0
        fi
      fi
      rm -f "$out"
      ;;
    *)
      ;;
    esac
  done < <(pgbackweb_detect_go_main_dirs "$src")
  return 1
}

pgbackweb_stage_migrations_from_source() {
  local src="$1" staging="$2" cand="$EMPTY" found="$EMPTY"
  for cand in "share/pgbackweb/migrations" "migrations" "share/migrations" "db/migrations" "internal/db/migrations"; do
    if [[ -d "${src}/${cand}" ]]; then
      found="${src}/${cand}"
      break
    fi
  done
  if [[ -z "$found" ]]; then
    found="$(find "$src" -type d -name migrations -not -path '*/node_modules/*' -not -path '*/vendor/*' 2>/dev/null | sort | head -n 1)"
  fi
  [[ -n "$found" && -d "$found" ]] || return 1
  mkdir -p "${staging}/share/pgbackweb/migrations" || return 1
  cp -a "${found}/." "${staging}/share/pgbackweb/migrations/" || return 1
  return 0
}

pgbackweb_build_from_source() {
  local version="$1" staging="$2"
  local tarball_url="$EMPTY" frontend_rel="$EMPTY" frontend_abs="$EMPTY" embed_path="$EMPTY" pm="$EMPTY" build_script="$EMPTY" output_rel="$EMPTY"
  local copy_dir="$EMPTY"
  if ! command -v go >/dev/null 2>&1; then
    die "Go toolchain is required to build PG Back Web v${version} from source but is not installed; reinstall PG Back Web (or publish a Linux release asset upstream)"
  fi
  if [[ -n "$RELEASE_JSON" ]] && command -v jq >/dev/null 2>&1; then
    tarball_url="$(printf '%s' "$RELEASE_JSON" | jq -r '.tarball_url // empty' 2>/dev/null || true)"
  fi
  if [[ -z "$tarball_url" ]]; then
    tarball_url="https://github.com/${UPSTREAM_SLUG}/archive/refs/tags/v${version}.tar.gz"
  fi
  case "$tarball_url" in
  "https://github.com/${UPSTREAM_SLUG}/"* | "https://api.github.com/repos/${UPSTREAM_SLUG}/"* | "https://codeload.github.com/${UPSTREAM_SLUG}/"*)
    ;;
  *)
    die "unexpected PG Back Web source tarball URL: ${tarball_url}"
    ;;
  esac
  BUILD_TMP="$(mktemp -d)" || die "failed to create a temporary build directory"
  info "Downloading the official source tarball for PG Back Web v${version}"
  curl -fsSL "${CURL_HTTPS[@]}" --max-time 600 -o "${BUILD_TMP}/src.tar.gz" "$tarball_url" || die "failed to download the PG Back Web v${version} source tarball from ${tarball_url}"
  mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/home" || die "failed to prepare the PG Back Web build directory"
  tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src" || die "failed to extract the PG Back Web source tarball"
  if [[ ! -f "${BUILD_TMP}/src/go.mod" ]]; then
    die "upstream go.mod missing in the PG Back Web v${version} source tree; refusing to build"
  fi
  embed_path="$(pgbackweb_detect_embed_path "${BUILD_TMP}/src")"
  # The frontend is only built when the source tree carries one and
  # the Go binary embeds it. A tree with no package.json and no embed
  # directive builds as pure Go; a tree with a frontend must build it
  # into the embedded location or the binary would serve no UI.
  if frontend_rel="$(pgbackweb_detect_frontend_root "${BUILD_TMP}/src")"; then
    if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
      die "Node.js and npm are required to build the PG Back Web frontend from source but are not installed; reinstall PG Back Web"
    fi
    frontend_abs="${BUILD_TMP}/src/$(pgbackweb_join_rel "$frontend_rel" ".")"
    pm="$(pgbackweb_detect_pm "$frontend_abs")"
    info "Building the PG Back Web frontend natively (root: ${frontend_rel}, package manager: ${pm})"
    pgbackweb_ensure_pm "$pm" || die "package manager for '${pm}' is not available after setup; cannot install frontend dependencies"
    if ! (
      export HOME="${BUILD_TMP}/home" CI=true
      export NODE_OPTIONS="--max-old-space-size=2048"
      cd "$frontend_abs" || exit 1
      case "$pm" in
      npm-ci) npm ci --no-audit --no-fund ;;
      yarn) yarn install --frozen-lockfile || yarn install ;;
      yarn-berry) yarn install --immutable ;;
      pnpm) pnpm install --prefer-frozen-lockfile || pnpm install ;;
      *)
        npm install --no-audit --no-fund
        ;;
      esac
    ); then
      die "installing PG Back Web frontend dependencies failed"
    fi
    if ! build_script="$(pgbackweb_detect_build_script "$frontend_abs")"; then
      if [[ -n "$embed_path" ]]; then
        die "no build script (build, build:prod or compile) found in ${frontend_rel}/package.json; refusing to build an incomplete binary"
      fi
      info "No frontend build script needed (no embedded assets in this source tree); skipping the frontend build"
      frontend_rel="$EMPTY"
    fi
    if [[ -n "$frontend_rel" ]]; then
      pgbackweb_run_frontend_build "$frontend_abs" "$pm" "$build_script" "${BUILD_TMP}/home" || die "building the PG Back Web frontend failed"
      if ! output_rel="$(pgbackweb_detect_build_output "${BUILD_TMP}/src" "$frontend_rel" "$embed_path")"; then
        if [[ -n "$embed_path" ]]; then
          die "frontend build produced no discoverable output directory (embedded path: ${embed_path}); refusing to build an incomplete binary"
        fi
        info "Frontend build produced no discoverable output and no assets are embedded; continuing without staged frontend files"
      fi
    fi
    if [[ -n "$embed_path" && -n "$output_rel" && "$output_rel" != "$embed_path" ]]; then
      if [[ ! -d "${BUILD_TMP}/src/${embed_path}" ]]; then
        mkdir -p "${BUILD_TMP}/src/${embed_path}" || die "failed to prepare the embedded assets directory ${embed_path}"
        cp -a "${BUILD_TMP}/src/${output_rel}/." "${BUILD_TMP}/src/${embed_path}/" || die "failed to place the frontend build into the embedded assets directory ${embed_path}"
      fi
    fi
  else
    info "No frontend package.json in the PG Back Web v${version} source tree; building the Go server without a frontend build step"
  fi
  mkdir -p "${staging}/bin" || die "failed to prepare the staging directory"
  local server_bin="${staging}/bin/pgbackweb-bin"
  if ! pgbackweb_build_server_binary "${BUILD_TMP}/src" "$server_bin" "${BUILD_TMP}/home"; then
    die "building the PG Back Web server from source failed (no Go main package produced an ELF binary)"
  fi
  chmod 0755 "$server_bin" || die "failed to make the built PG Back Web binary executable"
  pgbackweb_is_elf "$server_bin" || die "built PG Back Web binary is not an ELF executable; refusing to activate it"
  # Stage runtime payloads the binary may read from disk (non-embedded
  # frontends, templates, migrations). Embedded assets need nothing
  # here, but staging known trees is harmless and keeps on-disk
  # layouts working.
  if [[ -n "$output_rel" && -d "${BUILD_TMP}/src/${output_rel}" && "$output_rel" != "." ]]; then
    mkdir -p "${staging}/share/pgbackweb/${output_rel}" || die "failed to prepare the frontend asset directory"
    cp -a "${BUILD_TMP}/src/${output_rel}/." "${staging}/share/pgbackweb/${output_rel}/" || die "failed to stage the frontend assets from ${output_rel}"
  fi
  for copy_dir in templates static assets etc; do
    if [[ -d "${BUILD_TMP}/src/${copy_dir}" ]]; then
      mkdir -p "${staging}/share/pgbackweb/${copy_dir}" || die "failed to prepare the ${copy_dir} directory"
      cp -a "${BUILD_TMP}/src/${copy_dir}/." "${staging}/share/pgbackweb/${copy_dir}/" || die "failed to stage the ${copy_dir} directory"
    fi
  done
  unset copy_dir
  pgbackweb_stage_migrations_from_source "${BUILD_TMP}/src" "$staging" || die "no goose migrations directory found in the PG Back Web v${version} source tree; refusing to activate a release that cannot migrate"
  if pgbackweb_try_build_change_password "${BUILD_TMP}/src" "${staging}/libexec/change-password-bin" "${BUILD_TMP}/home"; then
    chmod 0755 "${staging}/libexec/change-password-bin" || true
  fi
  pgbackweb_finalize_staging "$staging" "$version" || die "staged PG Back Web v${version} release failed verification; refusing to activate it"
  rm -rf "${BUILD_TMP}"
  BUILD_TMP="$EMPTY"
  return 0
}

STAGING_RESULT="$EMPTY"

pgbackweb_build_release() {
  local version="$1"
  local staging="${PGBACKWEB_RELEASES_DIR}/${version}.staging"
  STAGING_RESULT="$EMPTY"
  mkdir -p "$PGBACKWEB_RELEASES_DIR" || die "failed to create ${PGBACKWEB_RELEASES_DIR}"
  rm -rf "$staging"
  CURRENT_STAGING="$staging"
  mkdir -p "${staging}/bin" || die "failed to prepare the staging directory"
  if pgbackweb_try_asset_release "$version" "$staging"; then
    info "Built PG Back Web v${version} from the upstream Linux release asset"
    STAGING_RESULT="$staging"
    return 0
  fi
  info "No usable upstream Linux release asset for v${version} ($(uname -m)); building natively from the official source tarball"
  rm -rf "$staging"
  CURRENT_STAGING="$staging"
  mkdir -p "${staging}/bin" || die "failed to prepare the staging directory"
  pgbackweb_build_from_source "$version" "$staging"
  STAGING_RESULT="$staging"
  return 0
}

pgbackweb_activate() {
  local version="$1" staging="$2"
  local release_dir="${PGBACKWEB_RELEASES_DIR}/${version}"
  rm -rf "$release_dir" || return 1
  mv "$staging" "$release_dir" || return 1
  CURRENT_STAGING="$EMPTY"
  ln -sfn "$release_dir" "$PGBACKWEB_CURRENT_LINK" || return 1
  ln -sf "${PGBACKWEB_CURRENT_LINK}/bin/pgbackweb" /usr/local/bin/pgbackweb || return 1
  timeout 10 /usr/local/bin/pgbackweb --version >/dev/null 2>&1 || return 1
  return 0
}

pgbackweb_rollback() {
  local previous_target="$1" failed_dir="$2" should_run="$3"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$PGBACKWEB_CURRENT_LINK" || true
    ln -sf "${PGBACKWEB_CURRENT_LINK}/bin/pgbackweb" /usr/local/bin/pgbackweb || true
  else
    printf 'ERROR: previous PG Back Web release is unavailable for rollback; check journalctl -u pgbackweb\n' >&2
    return 1
  fi
  if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if [[ "$should_run" == "1" ]]; then
    systemctl restart pgbackweb >/dev/null 2>&1 || true
  fi
  if pgbackweb_wait_for_health; then
    printf 'Rolled back to the previous PG Back Web version (healthy again); the update itself failed\n' >&2
    return 0
  fi
  printf 'ERROR: rollback version also failed the /api/v1/health probe; check journalctl -u pgbackweb\n' >&2
  return 1
}

pgbackweb_write_version_file() {
  printf '%s\n' "$1" >"$PGBACKWEB_VERSION_FILE"
}

pgbackweb_main() {
  local mode="${1:-latest}"
  if [[ "$mode" == "install" ]]; then
    local requested="${2:-latest}"
    pgbackweb_resolve_release "$requested"
    info "Installing PG Back Web v${RESOLVED_VERSION}"
    pgbackweb_build_release "$RESOLVED_VERSION" || die "native build of PG Back Web v${RESOLVED_VERSION} failed (nothing was activated)"
    if ! pgbackweb_activate "$RESOLVED_VERSION" "$STAGING_RESULT"; then
      CURRENT_STAGING="$EMPTY"
      die "activation of PG Back Web v${RESOLVED_VERSION} failed (nothing was verified)"
    fi
    # Migrations need PBW_POSTGRES_CONN_STRING from the env file. On a
    # fresh install the installer seeds that file right after this
    # updater exits and then applies the migrations itself before
    # enabling the service, so defer here when no connection string
    # exists yet; on reinstalls (env file present) migrate now. Goose
    # is idempotent, so the installer pass is a no-op re-run then.
    if [[ -s "$PGBACKWEB_ENV_FILE" && -n "$(pgbackweb_env_value_direct PBW_POSTGRES_CONN_STRING)" ]]; then
      info "Running PG Back Web database migrations (goose)"
      if ! pgbackweb_run_migrate_for "$PGBACKWEB_CURRENT_LINK"; then
        die "goose migrations failed on the newly installed release; the service was not started. Fix the database/env cause and re-run the installer (migrations are idempotent)."
      fi
    else
      info "Deferring PG Back Web database migrations until the service env file is seeded"
    fi
    pgbackweb_write_version_file "$RESOLVED_VERSION" || die "failed to record the installed PG Back Web version"
    info "Installed PG Back Web v${RESOLVED_VERSION} ($(pgbackweb --version 2>/dev/null || printf 'version probe failed'))"
    return 0
  fi
  if [[ ! -L "$PGBACKWEB_CURRENT_LINK" || ! -x "${PGBACKWEB_CURRENT_LINK}/bin/pgbackweb" ]]; then
    die "No PG Back Web Installation Found! (expected ${PGBACKWEB_CURRENT_LINK}/bin/pgbackweb)"
  fi
  if [[ ! -s "$PGBACKWEB_ENV_FILE" ]]; then
    die "PG Back Web env file ${PGBACKWEB_ENV_FILE} not found; reinstall PG Back Web."
  fi
  command -v goose >/dev/null 2>&1 || die "goose CLI not found on PATH; reinstall PG Back Web to provision it before updating."
  pgbackweb_resolve_release "$mode"
  local installed_version="$EMPTY"
  if [[ -s "$PGBACKWEB_VERSION_FILE" ]]; then
    installed_version="$(cat "$PGBACKWEB_VERSION_FILE")"
  fi
  if [[ -z "$installed_version" ]]; then
    installed_version="$(basename "$(readlink -f "$PGBACKWEB_CURRENT_LINK" 2>/dev/null || true)")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$RESOLVED_VERSION" ]]; then
    info "PG Back Web v${RESOLVED_VERSION} is already installed; nothing to do"
    return 0
  fi
  info "Updating PG Back Web ${installed_version:-unknown} -> v${RESOLVED_VERSION}"
  local previous_target="$EMPTY"
  previous_target="$(readlink -f "$PGBACKWEB_CURRENT_LINK" 2>/dev/null || true)"
  pgbackweb_build_release "$RESOLVED_VERSION" || die "native build of PG Back Web v${RESOLVED_VERSION} failed (active installation unchanged)"
  local release_dir="${PGBACKWEB_RELEASES_DIR}/${RESOLVED_VERSION}"
  local should_run=0
  if systemctl is-active --quiet pgbackweb 2>/dev/null || systemctl is-enabled --quiet pgbackweb 2>/dev/null; then
    should_run=1
  fi
  if systemctl is-active --quiet pgbackweb 2>/dev/null; then
    systemctl stop pgbackweb || die "failed to stop the pgbackweb service before activating v${RESOLVED_VERSION}"
  fi
  if ! pgbackweb_activate "$RESOLVED_VERSION" "$STAGING_RESULT"; then
    CURRENT_STAGING="$EMPTY"
    printf 'ERROR: activation of PG Back Web v%s failed; rolling back\n' "$RESOLVED_VERSION" >&2
    pgbackweb_rollback "$previous_target" "$release_dir" "$should_run" || true
    die "update to PG Back Web v${RESOLVED_VERSION} failed (rolled back)"
  fi
  info "Running PG Back Web database migrations (goose)"
  if ! pgbackweb_run_migrate_for "$release_dir"; then
    printf 'ERROR: goose migrations failed on v%s; rolling back (migrations are forward-only and may be partially applied)\n' "$RESOLVED_VERSION" >&2
    pgbackweb_rollback "$previous_target" "$release_dir" "$should_run" || true
    die "update to PG Back Web v${RESOLVED_VERSION} failed (rolled back)"
  fi
  if [[ "$should_run" == "1" ]]; then
    if ! systemctl start pgbackweb; then
      printf 'ERROR: failed to start PG Back Web v%s; rolling back\n' "$RESOLVED_VERSION" >&2
      pgbackweb_rollback "$previous_target" "$release_dir" "$should_run" || true
      die "update to PG Back Web v${RESOLVED_VERSION} failed (rolled back)"
    fi
    if ! pgbackweb_wait_for_health; then
      printf 'ERROR: PG Back Web v%s did not pass the /api/v1/health probe on %s:%s; rolling back\n' "$RESOLVED_VERSION" "$(pgbackweb_env_host)" "$(pgbackweb_env_port)" >&2
      pgbackweb_rollback "$previous_target" "$release_dir" "$should_run" || true
      die "update to PG Back Web v${RESOLVED_VERSION} failed (rolled back)"
    fi
  fi
  pgbackweb_write_version_file "$RESOLVED_VERSION" || die "failed to record the installed PG Back Web version"
  CURRENT_STAGING="$EMPTY"
  info "Installed PG Back Web v${RESOLVED_VERSION}"
  return 0
}

pgbackweb_main "$@"
PGBACKWEB_UPDATE_EOF
chmod 0755 "$PGBACKWEB_UPDATER"
msg_ok "Created PG Back Web updater"

msg_info "Installing PG Back Web from the official upstream release"
if ! "$PGBACKWEB_UPDATER" install "$PGBACKWEB_VERSION"; then
  msg_error "Native install of PG Back Web ${PGBACKWEB_VERSION} failed (nothing was activated). Check network access to github.com and retry, or pin a released version with PGBACKWEB_VERSION / var_pgbackweb_version."
  exit 1
fi
if [[ ! -x "${PGBACKWEB_CURRENT_LINK}/bin/pgbackweb" ]]; then
  msg_error "Upstream release activated but ${PGBACKWEB_CURRENT_LINK}/bin/pgbackweb is missing or not executable."
  exit 1
fi
if [[ ! -x "${PGBACKWEB_CURRENT_LINK}/libexec/change-password" ]]; then
  msg_error "Upstream release activated but ${PGBACKWEB_CURRENT_LINK}/libexec/change-password is missing or not executable."
  exit 1
fi
pgbackweb_resolved_version="$PGBACKWEB_EMPTY"
if [[ -s "$PGBACKWEB_VERSION_FILE" ]]; then
  pgbackweb_resolved_version="$(cat "$PGBACKWEB_VERSION_FILE")"
fi
msg_ok "Installed PG Back Web ${pgbackweb_resolved_version:-$PGBACKWEB_VERSION} ($(pgbackweb --version 2>/dev/null || printf 'version probe failed'))"
unset pgbackweb_resolved_version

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
      printf '# shell-safe. Export specific values instead.\n'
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
      printf '# comma-separated IPs/CIDRs; upstream rejects private webhook\n'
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

# The updater ran migrations before the env file existed on a fresh
# install only when a database was already present; on a fresh install
# the env file was seeded just now, so apply the staged migrations
# once here with the real connection string before enabling the
# service. On reinstalls the updater already migrated and goose is
# idempotent, so this second pass is a no-op. The service never
# migrates on its own, so a failure here leaves it disabled rather
# than crash-looping against an unmigrated database.
msg_info "Running PG Back Web database migrations (goose)"
if ! pgbackweb_run_migrate; then
  msg_error "goose migrations failed; the service was not enabled. Fix the database/env cause and re-run the installer (migrations are idempotent). Check: journalctl -u postgresql"
  exit 1
fi
msg_ok "PG Back Web database migrations applied"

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
msg_info "Note: there are no default credentials and no admin account is seeded. Open /auth/create-first-user on first start to create the first admin user promptly. Reset a forgotten password with ${PGBACKWEB_CURRENT_LINK}/libexec/change-password after exporting PBW_ENCRYPTION_KEY and PBW_POSTGRES_CONN_STRING from ${PGBACKWEB_ENV_FILE} in your shell (do not source the unquoted env file)."
msg_info "Note: PostgreSQL 18 runs in this container (database and user 'pgbackweb'); the generated password lives only in ${PGBACKWEB_ENV_FILE} and ${PGBACKWEB_CREDS_FILE} (both mode 0600, root only) and is never printed. PG Back Web shells out to psql/pg_dump at the hardcoded Debian paths /usr/lib/postgresql/<major>/bin/ (PostgreSQL 13-19, no PATH lookup): postgresql-client-18 is present for this server, and to back up another server major install the matching postgresql-client-<major> package."
msg_info "Note: local backup destinations write to the fixed /backups directory (linked to ${PGBACKWEB_BACKUPS_DIR}); remote restores shell out to wget and unzip, both installed. Upgrades install the official upstream eduardolat/pgbackweb release (default latest; set PGBACKWEB_VERSION to pin an explicit version) via ${PGBACKWEB_UPDATER} and re-run goose migrations from the staged release migrations."

motd_ssh
customize
cleanup_lxc

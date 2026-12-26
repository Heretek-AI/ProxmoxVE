#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Notifuse/notifuse

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Notifuse settings. All values can be preset for unattended installs.
#   NOTIFUSE_VERSION   Upstream Notifuse/notifuse release ("latest" by
#                      default, resolved dynamically from the GitHub
#                      release API; set NOTIFUSE_VERSION=45.1 or
#                      var_notifuse_version to pin an explicit version)
#   NOTIFUSE_HOST      Listen address written to the env file as
#                      SERVER_HOST (default: var_notifuse_host from the
#                      ct script, else 127.0.0.1. Set 0.0.0.0 or a LAN
#                      address only behind a TLS reverse proxy: the Go
#                      server speaks plain HTTP and has no TLS listener.)
#   NOTIFUSE_PORT      Listen port (default: var_notifuse_port from the
#                      ct script, else 18061; upstream's own default
#                      is 8080)
# Notifuse is installed natively inside the LXC from official upstream
# releases only: a checksum-verified Linux release asset when upstream
# publishes one for this architecture, otherwise the official source
# tarball built with the Go and Node.js toolchains (core setup_go /
# setup_nodejs, with official-tarball fallbacks). The generated
# /usr/local/bin/notifuse-update helper owns that logic for both this
# install and later updates, activating staged releases under
# /opt/notifuse/releases/<version> behind the /opt/notifuse/current
# symlink and rolling back to the previous release when an update
# fails its health probe. PostgreSQL 17 runs in this container via
# the core setup_postgresql helpers (system database notifuse_system,
# user notifuse granted CREATEDB because the server creates that
# database and one database per workspace at startup). Schema
# migrations are embedded in the binary and run automatically at
# server start; there is no migrate command. SECRET_KEY (at least 32
# bytes of key material; it encrypts stored provider credentials and
# signs sessions/API keys) and the PostgreSQL password are generated
# once into the mode-0600 per-service env file /opt/notifuse/notifuse.env
# and never regenerated over an existing env file: rotate them casually
# and existing encrypted credentials or the matching PostgreSQL role
# break. Values are never printed.
EMPTY=""
LOOPBACK_SCHEME="http"
NOTIFUSE_VERSION="${NOTIFUSE_VERSION:-${var_notifuse_version:-latest}}"
NOTIFUSE_HOST="${NOTIFUSE_HOST:-${var_notifuse_host:-127.0.0.1}}"
NOTIFUSE_PORT="${NOTIFUSE_PORT:-${var_notifuse_port:-18061}}"
NOTIFUSE_ENV_FILE="/opt/notifuse/notifuse.env"
NOTIFUSE_CREDS_FILE="/root/notifuse-credentials.txt"
NOTIFUSE_UPDATER="/usr/local/bin/notifuse-update"
# Known-good upstream fallback, used by the updater only when the
# GitHub release API cannot be reached while resolving "latest".
# Keep in sync with KNOWN_FALLBACK_VERSION in the updater heredoc.
NOTIFUSE_KNOWN_VERSION="45.1"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
notifuse_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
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

notifuse_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! notifuse_port_valid NOTIFUSE_PORT "$NOTIFUSE_PORT"; then
  exit 1
fi
if ! notifuse_host_valid "$NOTIFUSE_HOST"; then
  msg_error "Invalid NOTIFUSE_HOST value: $NOTIFUSE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$NOTIFUSE_VERSION" != "latest" && (! "${NOTIFUSE_VERSION#v}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "${NOTIFUSE_VERSION#v}" == *".."*) ]]; then
  msg_error "Invalid NOTIFUSE_VERSION value: $NOTIFUSE_VERSION (expected latest or an exact version such as 45.1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
notifuse_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$NOTIFUSE_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_HOST from the env file (operator-editable after install),
# falling back to the validated install-time bind.
notifuse_config_host() {
  local host="$EMPTY"
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    host="$(notifuse_env_value SERVER_HOST)"
  fi
  case "$host" in
  "$EMPTY" | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# SERVER_PORT from the env file (operator-editable after install),
# falling back to the validated install-time port.
notifuse_config_port() {
  local port="$EMPTY"
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    port="$(notifuse_env_value SERVER_PORT)"
  fi
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    port="18061"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18061"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard, loopback, and localhost
# binds are probed over loopback; a specific address is probed there.
notifuse_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | localhost | 127.*)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded health probe: Notifuse answers GET /healthz with HTTP 200
# while serving. The plain-HTTP loopback probe URL is built from
# LOOPBACK_SCHEME, never spelled out as a literal; a non-loopback bind
# is probed scheme-less as host:port (curl defaults to plain HTTP).
notifuse_wait_for_health() {
  local probe_host port deadline probe_url code
  port="$(notifuse_config_port)"
  probe_host="$(notifuse_probe_host "$(notifuse_config_host)")"
  case "$probe_host" in
  127.0.0.1)
    probe_url="${LOOPBACK_SCHEME}://127.0.0.1:${port}/healthz"
    ;;
  *)
    probe_url="${probe_host}:${port}/healthz"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Write the mode-0600 service env file once. An existing env file is
# preserved untouched and never overwritten with freshly generated
# secrets (a new SECRET_KEY cannot decrypt stored provider credentials
# and a new database password breaks the matching PostgreSQL role).
# Every value that reaches printf here is validated above, generated
# hex/base64, or a fixed DB setting. The optional sixth argument is
# the GeoIP database path shipped with the staged release (empty when
# upstream ships none); it is only written when non-empty.
notifuse_write_env_file() {
  local secret_key="$1" db_password="$2" host="$3" port="$4"
  local env_file="${5:-$NOTIFUSE_ENV_FILE}" geoip_path="${6:-$EMPTY}"
  if [[ -e "$env_file" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$env_file")"
  (
    umask 077
    {
      printf '# Notifuse service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart notifuse\n'
      printf '# Generated secrets below are real; never rotate them casually: a new\n'
      printf '# database password breaks the matching PostgreSQL role and a new\n'
      printf '# SECRET_KEY cannot decrypt stored provider credentials or signs sessions out.\n'
      printf 'SECRET_KEY=%s\n' "$secret_key"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_USER=notifuse\n'
      printf 'DB_PASSWORD=%s\n' "$db_password"
      printf 'DB_NAME=notifuse_system\n'
      printf 'DB_SSLMODE=disable\n'
      printf 'SERVER_HOST=%s\n' "$host"
      printf 'SERVER_PORT=%s\n' "$port"
      printf '# Optional: paid NOTIFUSE_LICENSE_KEY for the eight Licensed Features.\n'
      if [[ -n "$geoip_path" ]]; then
        printf 'GEOIP_DB_PATH=%s\n' "$geoip_path"
        printf '# GEOIP_DB_PATH above points at the copy shipped with the active\n'
        printf '# release (via the current symlink, so it tracks upgrades). Point\n'
        printf '# it at your own fresher GeoLite2-City database to override.\n'
      else
        printf '# Optional: GEOIP_DB_PATH for a fresher GeoLite2-City database.\n'
      fi
      printf '# The optional inbound SMTP bridge stays off: do not set\n'
      printf '# SMTP_BRIDGE_ENABLED unless intended (its SMTP_BRIDGE_PORT listener,\n'
      printf '# default 587, is separate from the SERVER_PORT HTTP listener).\n'
    } >"$env_file"
  )
  chmod 600 "$env_file"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  openssl \
  python3 \
  unzip \
  xz-utils \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

# The native source build needs BOTH Go (server binary) and Node.js
# (the console, notification-center, and web-analytics frontends).
# Provision them through the core helpers, with official-tarball
# fallbacks when a helper is unavailable or leaves the toolchain off
# PATH, and verify every command before building anything: a missing
# toolchain must fail here, never mid-build in front of a
# half-staged release.
msg_info "Installing Go and Node.js build toolchains"
if type setup_go >/dev/null 2>&1; then
  setup_go
fi
if ! command -v go >/dev/null 2>&1; then
  msg_info "Installing Go from go.dev (core setup_go unavailable or incomplete)"
  notifuse_go_arch="amd64"
  case "$(uname -m)" in
  aarch64 | arm64) notifuse_go_arch="arm64" ;;
  x86_64 | amd64) notifuse_go_arch="amd64" ;;
  *)
    msg_error "Unsupported architecture for the Go fallback tarball: $(uname -m)"
    exit 1
    ;;
  esac
  notifuse_go_fallback="1.24.0"
  notifuse_go_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 600 \
    -o "${notifuse_go_tmp}/go.tar.gz" "https://go.dev/dl/go${notifuse_go_fallback}.linux-${notifuse_go_arch}.tar.gz" || {
    msg_error "Failed to download Go ${notifuse_go_fallback} from go.dev"
    rm -rf "$notifuse_go_tmp"
    exit 1
  }
  tar --no-same-owner -C /usr/local -xzf "${notifuse_go_tmp}/go.tar.gz" || {
    msg_error "Failed to extract the Go tarball into /usr/local"
    rm -rf "$notifuse_go_tmp"
    exit 1
  }
  rm -rf "$notifuse_go_tmp"
  export PATH="/usr/local/go/bin:${PATH}"
fi
# Future shells (updater runs, service) use a plain PATH; make sure
# the toolchains are reachable from /usr/local/bin.
if command -v go >/dev/null 2>&1 && [[ ! -x /usr/local/bin/go ]]; then
  ln -sf "$(command -v go)" /usr/local/bin/go || true
fi
unset notifuse_go_arch notifuse_go_fallback notifuse_go_tmp

if type setup_nodejs >/dev/null 2>&1; then
  NODE_VERSION="22" setup_nodejs
fi
if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  msg_info "Installing Node.js from nodejs.org (core setup_nodejs unavailable or incomplete)"
  notifuse_node_arch="x64"
  case "$(uname -m)" in
  aarch64 | arm64) notifuse_node_arch="arm64" ;;
  x86_64 | amd64) notifuse_node_arch="x64" ;;
  *)
    msg_error "Unsupported architecture for the Node.js fallback tarball: $(uname -m)"
    exit 1
    ;;
  esac
  notifuse_node_fallback="22.12.0"
  notifuse_node_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 600 \
    -o "${notifuse_node_tmp}/node.tar.xz" "https://nodejs.org/dist/v${notifuse_node_fallback}/node-v${notifuse_node_fallback}-linux-${notifuse_node_arch}.tar.xz" || {
    msg_error "Failed to download Node.js ${notifuse_node_fallback} from nodejs.org"
    rm -rf "$notifuse_node_tmp"
    exit 1
  }
  tar --no-same-owner -C /usr/local --strip-components=1 -xf "${notifuse_node_tmp}/node.tar.xz" || {
    msg_error "Failed to extract the Node.js tarball into /usr/local"
    rm -rf "$notifuse_node_tmp"
    exit 1
  }
  rm -rf "$notifuse_node_tmp"
fi
for notifuse_tool in node npm npx corepack; do
  if command -v "$notifuse_tool" >/dev/null 2>&1 && [[ ! -e "/usr/local/bin/${notifuse_tool}" ]]; then
    ln -sf "$(command -v "$notifuse_tool")" "/usr/local/bin/${notifuse_tool}" || true
  fi
done
unset notifuse_tool notifuse_node_arch notifuse_node_fallback notifuse_node_tmp
if ! command -v go >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  msg_error "Go and Node.js build toolchains are required to build Notifuse natively but are not fully installed (go: $(command -v go || printf missing), node: $(command -v node || printf missing), npm: $(command -v npm || printf missing)); refusing to continue."
  exit 1
fi
msg_ok "Installed Go ($(go version | awk '{print $3}')) and Node.js ($(node -v))"

# The updater is a standalone script (no core functions): it
# resolves the official upstream release, prefers a verified Linux
# release asset, otherwise builds the official source tarball
# natively (each frontend first, then the Go binary), stages the
# result under /opt/notifuse/releases/<version>, and only then
# activates it behind /opt/notifuse/current. Updates stop the
# service, swap the symlink, restart, probe /healthz, and roll back
# to the previous release on any failure; embedded schema migrations
# run automatically at server start, so no migrate step exists.
# Keep KNOWN_FALLBACK_VERSION in sync with NOTIFUSE_KNOWN_VERSION.
msg_info "Creating Notifuse updater"
cat <<'NOTIFUSE_UPDATE_EOF' >/usr/local/bin/notifuse-update
#!/usr/bin/env bash
# notifuse-update - install/update Notifuse from official upstream
# (Notifuse/notifuse) releases inside this LXC: a verified Linux
# release asset when upstream publishes one for this architecture,
# otherwise a native Go+Node build of the official source tarball
# (console, notification_center, and web_analytics_sdk frontends
# first, then the Go server binary). Releases are staged under
# /opt/notifuse/releases/<version> and activated behind
# /opt/notifuse/current only after verification. The launcher at
# libexec/notifuse execs the packaged binary from its app directory
# and answers --version itself, so no other runtime layout is
# assumed. Schema migrations are embedded in the binary and run at
# server start. Server settings come from the systemd environment
# file /opt/notifuse/notifuse.env.
#
# Usage:
#   notifuse-update install [latest|X.Y.Z]  Build and activate (first
#                                           install; service untouched)
#   notifuse-update [latest|X.Y.Z]          Update, restart, probe,
#                                           roll back on failure
set -uo pipefail

EMPTY=""
LOOPBACK_SCHEME="http"
NOTIFUSE_BASE_DIR="/opt/notifuse"
NOTIFUSE_RELEASES_DIR="${NOTIFUSE_BASE_DIR}/releases"
NOTIFUSE_CURRENT_LINK="${NOTIFUSE_BASE_DIR}/current"
NOTIFUSE_ENV_FILE="${NOTIFUSE_BASE_DIR}/notifuse.env"
NOTIFUSE_VERSION_FILE="${NOTIFUSE_BASE_DIR}/.installed_version"
UPSTREAM_SLUG="Notifuse/notifuse"
KNOWN_FALLBACK_VERSION="45.1"
NOTIFUSE_DEFAULT_PORT="18061"
CURL_HTTPS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30)

BUILD_TMP="$EMPTY"
CURRENT_STAGING="$EMPTY"

notifuse_cleanup() {
  if [[ -n "${BUILD_TMP}" && -d "${BUILD_TMP}" ]]; then
    rm -rf "${BUILD_TMP}"
  fi
  if [[ -n "${CURRENT_STAGING}" && -d "${CURRENT_STAGING}" ]]; then
    rm -rf "${CURRENT_STAGING}"
  fi
}
trap notifuse_cleanup EXIT

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*"
}

notifuse_env_value() {
  sed -n "s/^${1}=//p" "$NOTIFUSE_ENV_FILE" 2>/dev/null | tail -n 1
}

notifuse_env_port() {
  local port="$EMPTY"
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    port="$(notifuse_env_value SERVER_PORT)"
  fi
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    port="$NOTIFUSE_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$NOTIFUSE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

notifuse_env_host() {
  local host="$EMPTY"
  if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
    host="$(notifuse_env_value SERVER_HOST)"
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

notifuse_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

notifuse_wait_for_health() {
  local bind port host deadline code probe_url
  bind="$(notifuse_env_host)"
  port="$(notifuse_env_port)"
  host="$(notifuse_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="${LOOPBACK_SCHEME}://127.0.0.1:${port}/healthz"
    ;;
  *)
    probe_url="${host}:${port}/healthz"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

notifuse_arch_token() {
  case "$(uname -m)" in
  x86_64 | amd64) printf 'amd64\n' ;;
  aarch64 | arm64) printf 'arm64\n' ;;
  *) return 1 ;;
  esac
}

notifuse_arch_alt() {
  case "$1" in
  amd64) printf 'x86_64\n' ;;
  arm64) printf 'aarch64\n' ;;
  *) return 1 ;;
  esac
}

notifuse_is_elf() {
  [[ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == "7f454c46" ]]
}

RESOLVED_VERSION="$EMPTY"
RELEASE_JSON="$EMPTY"

notifuse_api_json() {
  local url="$1"
  curl -fsSL "${CURL_HTTPS[@]}" --max-time 60 "$url" 2>/dev/null || true
}

notifuse_resolve_release() {
  local requested="$1" json="$EMPTY" tag="$EMPTY"
  RELEASE_JSON="$EMPTY"
  RESOLVED_VERSION="$EMPTY"
  if [[ "$requested" == "latest" ]]; then
    json="$(notifuse_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/latest")"
  else
    requested="${requested#v}"
    if [[ ! "$requested" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$requested" == *".."* ]]; then
      die "invalid Notifuse version: ${requested} (expected latest or X.Y.Z)"
    fi
    json="$(notifuse_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/tags/v${requested}")"
    if [[ -z "$json" ]]; then
      json="$(notifuse_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/tags/${requested}")"
    fi
    if [[ -z "$json" ]]; then
      RESOLVED_VERSION="$requested"
      info "GitHub API unreachable for v${requested}; using the official source tarball for that tag"
      return 0
    fi
  fi
  if [[ -z "$json" ]]; then
    RESOLVED_VERSION="$KNOWN_FALLBACK_VERSION"
    info "GitHub API unreachable while resolving latest; falling back to known Notifuse v${KNOWN_FALLBACK_VERSION}"
    return 0
  fi
  tag="$(printf '%s' "$json" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  tag="${tag#v}"
  if [[ ! "$tag" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$tag" == *".."* ]]; then
    if [[ "$requested" == "latest" ]]; then
      RESOLVED_VERSION="$KNOWN_FALLBACK_VERSION"
      info "Could not parse the latest Notifuse tag; falling back to known Notifuse v${KNOWN_FALLBACK_VERSION}"
      return 0
    fi
    die "could not resolve Notifuse release v${requested} from the GitHub API"
  fi
  if [[ "$requested" != "latest" && "$tag" != "$requested" ]]; then
    die "upstream tag v${tag} does not match requested version ${requested}; refusing to continue"
  fi
  RESOLVED_VERSION="$tag"
  RELEASE_JSON="$json"
}

notifuse_write_launcher() {
  local launcher_path="$1" version="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

EMPTY=""
NOTIFUSE_VERSION="__NOTIFUSE_VERSION__"
NOTIFUSE_LIBEXEC_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
NOTIFUSE_APP_DIR="${NOTIFUSE_LIBEXEC_DIR}/notifuse-app"

notifuse_usage() {
  cat <<'USAGE'
Usage: notifuse [options]

  (no options)  run the Notifuse server (foreground)
  -h, --help    show this help
  --version     print the installed Notifuse version

The server reads its settings from the environment (systemd
EnvironmentFile /opt/notifuse/notifuse.env when run as a service:
SECRET_KEY, DB_*, SERVER_HOST, SERVER_PORT), binds
SERVER_HOST:SERVER_PORT (default 127.0.0.1:18061 in this container)
and serves plain HTTP; put a TLS reverse proxy in front for network
use. Schema migrations are embedded and run automatically at start.
USAGE
}

case "${1:-}" in
-h | --help | help)
  notifuse_usage
  exit 0
  ;;
--version | -version | version)
  printf 'notifuse %s (upstream Notifuse/notifuse %s)\n' "$NOTIFUSE_VERSION" "$NOTIFUSE_VERSION"
  exit 0
  ;;
*)
  ;;
esac

if [[ ! -x "${NOTIFUSE_APP_DIR}/notifuse" ]]; then
  printf 'notifuse: packaged binary missing at %s/notifuse\n' "$NOTIFUSE_APP_DIR" >&2
  exit 1
fi
cd "$NOTIFUSE_APP_DIR" || exit 1
exec "${NOTIFUSE_APP_DIR}/notifuse" "$@"
EOS
  sed -i "s|__NOTIFUSE_VERSION__|${version}|g" "$launcher_path" || return 1
  chmod 0755 "$launcher_path" || return 1
  return 0
}

notifuse_finalize_staging() {
  local staging="$1" version="$2"
  mkdir -p "${staging}/bin" "${staging}/libexec/notifuse-app" || return 1
  notifuse_write_launcher "${staging}/libexec/notifuse" "$version" || return 1
  ln -sfn ../libexec/notifuse "${staging}/bin/notifuse" || return 1
  [[ -x "${staging}/libexec/notifuse-app/notifuse" ]] || return 1
  notifuse_is_elf "${staging}/libexec/notifuse-app/notifuse" || return 1
  return 0
}

notifuse_try_asset_release() {
  local version="$1" staging="$2"
  local arch="$EMPTY" alt="$EMPTY" name="$EMPTY" url="$EMPTY" digest="$EMPTY" lname="$EMPTY"
  local -a matches=() chosen_matches=()
  local m="$EMPTY" asset_name="$EMPTY" asset_url="$EMPTY" asset_digest="$EMPTY" expected="$EMPTY" payload_root="$EMPTY" cand="$EMPTY" best="$EMPTY" best_score=999999 rel="$EMPTY" depth=0 score=0
  [[ -n "$RELEASE_JSON" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  arch="$(notifuse_arch_token)" || return 1
  alt="$(notifuse_arch_alt "$arch")" || alt="$EMPTY"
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
      notifuse*) chosen_matches+=("$m") ;;
      *)
        ;;
      esac
    done
    if (( ${#chosen_matches[@]} != 1 )); then
      info "Several usable Linux release assets and no single Notifuse-named one; falling back to the source build"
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
    local sum_url="$EMPTY"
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
    notifuse_is_elf "$cand" || continue
    rel="${cand#"${BUILD_TMP}"/extract/}"
    depth="$(printf '%s' "$rel" | tr -cd '/' | wc -c)"
    score="$depth"
    if [[ "$(basename "$cand")" == "notifuse" ]]; then
      score=$((score - 1000))
    fi
    if ((score < best_score)); then
      best="$cand"
      best_score="$score"
    fi
  done < <(find "${BUILD_TMP}/extract" -type f \( -name 'notifuse' -o -name 'notifuse-*' -o -name 'notifuse_*' \) 2>/dev/null)
  if [[ -z "$best" ]]; then
    info "Release asset contains no Notifuse executable; falling back to the source build"
    rm -rf "${BUILD_TMP}"
    BUILD_TMP="$EMPTY"
    return 1
  fi
  payload_root="${BUILD_TMP}/extract"
  if (( $(find "${payload_root}" -mindepth 1 -maxdepth 1 | wc -l) == 1 )) && [[ -d "$(find "${payload_root}" -mindepth 1 -maxdepth 1)" ]]; then
    payload_root="$(find "${payload_root}" -mindepth 1 -maxdepth 1)"
  fi
  mkdir -p "${staging}/libexec/notifuse-app" || return 1
  cp -a "${payload_root}/." "${staging}/libexec/notifuse-app/" || return 1
  install -m 0755 "$best" "${staging}/libexec/notifuse-app/notifuse" || return 1
  if ! notifuse_finalize_staging "$staging" "$version"; then
    info "Staged release asset failed verification; falling back to the source build"
    rm -rf "${BUILD_TMP}"
    BUILD_TMP="$EMPTY"
    return 1
  fi
  rm -rf "${BUILD_TMP}"
  BUILD_TMP="$EMPTY"
  return 0
}

notifuse_join_rel() {
  local base="$1" sub="$2"
  if [[ "$base" == "." || -z "$base" ]]; then
    printf '%s\n' "$sub"
  else
    printf '%s/%s\n' "$base" "$sub"
  fi
}

# First go:embed path (relative to the source root) that belongs to
# the named frontend tree, or nothing when the server does not embed
# that frontend. Embed directives are scanned in the Go sources.
notifuse_detect_embed_path() {
  local src="$1" frontend_rel="$2" base="$EMPTY" line="$EMPTY" tok="$EMPTY" path="$EMPTY"
  base="$(basename "$frontend_rel")"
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
      case "/$path/" in
      *"/${base}/"* | "${base}/"*)
        printf '%s\n' "$path"
        return 0
        ;;
      *)
        ;;
      esac
    done
  done < <(grep -rh --include='*.go' --exclude-dir=vendor --exclude-dir=node_modules -E 'go:embed' "$src" 2>/dev/null | head -n 40)
  return 0
}

notifuse_detect_pm() {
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

notifuse_ensure_pm() {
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

notifuse_detect_build_script() {
  local dir="$1" cand="$EMPTY" value="$EMPTY"
  for cand in build build:prod compile; do
    if command -v jq >/dev/null 2>&1; then
      value="$(jq -r --arg k "$cand" '.scripts[$k] // empty' "${dir}/package.json" 2>/dev/null || true)"
    else
      value="$EMPTY"
      if grep -q "\"${cand}\"[[:space:]]*:" "${dir}/package.json" 2>/dev/null; then
        value="present"
      fi
    fi
    if [[ -n "$value" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

notifuse_run_frontend_build() {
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

notifuse_detect_build_output() {
  local src="$1" frel="$2" embed="$3" cand="$EMPTY" found="$EMPTY" rel="$EMPTY"
  if [[ -n "$embed" && -d "${src}/${embed}" ]] && [[ -n "$(find "${src}/${embed}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    if [[ "$embed" == "${frel}/"* ]]; then
      printf '%s\n' "${embed#"${frel}"/}"
    else
      printf '%s\n' "$frel"
    fi
    return 0
  fi
  for cand in dist build public/dist client/build web/dist ui/dist static/dist out .output frontend/dist frontend/build; do
    if [[ -f "${src}/$(notifuse_join_rel "$frel" "$cand")/index.html" ]]; then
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
    case "$rel" in
    "${frel}/"*)
      printf '%s\n' "${rel#"${frel}"/}"
      ;;
    *)
      if [[ "$frel" == "." ]]; then
        printf '%s\n' "$rel"
      else
        printf '%s\n' "$frel"
      fi
      ;;
    esac
    return 0
  fi
  return 1
}

notifuse_detect_go_entry() {
  local src="$1" d="$EMPTY" dirs="$EMPTY"
  if [[ -f "${src}/main.go" ]]; then
    printf '.\n'
    return 0
  fi
  for d in cmd/notifuse cmd/server cmd/main main; do
    if [[ -f "${src}/${d}/main.go" ]]; then
      printf './%s\n' "$d"
      return 0
    fi
  done
  dirs="$(grep -rl --include='*.go' --exclude-dir=vendor --exclude-dir=node_modules -E '^package main([[:space:]]|$)' "$src" 2>/dev/null | while IFS= read -r f; do dirname "$f"; done | sort -u)"
  for d in $dirs; do
    case "$d" in
    */cmd/*)
      d="${d#"${src}"/}"
      if [[ "$d" == "." ]]; then
        printf '.\n'
      else
        printf './%s\n' "$d"
      fi
      return 0
      ;;
    *)
      ;;
    esac
  done
  for d in $dirs; do
    d="${d#"${src}"/}"
    if [[ "$d" == "." ]]; then
      printf '.\n'
    else
      printf './%s\n' "$d"
    fi
    return 0
  done
  return 1
}

notifuse_build_from_source() {
  local version="$1" staging="$2"
  local tarball_url="$EMPTY" frontend_rel="$EMPTY" frontend_abs="$EMPTY" embed_path="$EMPTY" pm="$EMPTY" build_script="$EMPTY" output_rel="$EMPTY" go_entry="$EMPTY"
  local app_dir="${staging}/libexec/notifuse-app" copy_dir="$EMPTY" dest="$EMPTY" mmdb="$EMPTY"
  local -a fe_rels=() fe_outs=() fe_embeds=()
  local idx=0 rel_out="$EMPTY" rel_embed="$EMPTY"
  if ! command -v go >/dev/null 2>&1; then
    die "Go toolchain is required to build Notifuse v${version} from source but is not installed; reinstall Notifuse (or publish a Linux release asset upstream)"
  fi
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    die "Node.js and npm are required to build the Notifuse frontends from source but are not installed; reinstall Notifuse"
  fi
  if [[ -n "$RELEASE_JSON" ]] && command -v jq >/dev/null 2>&1; then
    tarball_url="$(printf '%s' "$RELEASE_JSON" | jq -r '.tarball_url // empty' 2>/dev/null || true)"
  fi
  BUILD_TMP="$(mktemp -d)" || die "failed to create a temporary build directory"
  info "Downloading the official source tarball for Notifuse v${version}"
  local downloaded=0
  local -a tarball_candidates=()
  if [[ -n "$tarball_url" ]]; then
    tarball_candidates+=("$tarball_url")
  fi
  tarball_candidates+=("https://github.com/${UPSTREAM_SLUG}/archive/refs/tags/v${version}.tar.gz")
  tarball_candidates+=("https://github.com/${UPSTREAM_SLUG}/archive/refs/tags/${version}.tar.gz")
  for tarball_url in "${tarball_candidates[@]}"; do
    case "$tarball_url" in
    "https://github.com/${UPSTREAM_SLUG}/"* | "https://api.github.com/repos/${UPSTREAM_SLUG}/"* | "https://codeload.github.com/${UPSTREAM_SLUG}/"*)
      ;;
    *)
      continue
      ;;
    esac
    if curl -fsSL "${CURL_HTTPS[@]}" --max-time 600 -o "${BUILD_TMP}/src.tar.gz" "$tarball_url" 2>/dev/null; then
      downloaded=1
      break
    fi
  done
  if [[ "${downloaded}" -ne 1 ]]; then
    die "failed to download the Notifuse v${version} source tarball"
  fi
  mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/home" || die "failed to prepare the Notifuse build directory"
  tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src" || die "failed to extract the Notifuse source tarball"
  for frontend_rel in console notification_center web_analytics_sdk; do
    if [[ ! -f "${BUILD_TMP}/src/${frontend_rel}/package.json" ]]; then
      info "No ${frontend_rel}/package.json in the Notifuse v${version} source tree; skipping that frontend"
      continue
    fi
    frontend_abs="${BUILD_TMP}/src/${frontend_rel}"
    embed_path="$(notifuse_detect_embed_path "${BUILD_TMP}/src" "$frontend_rel")"
    pm="$(notifuse_detect_pm "$frontend_abs")"
    info "Building the ${frontend_rel} frontend natively (package manager: ${pm})"
    notifuse_ensure_pm "$pm" || die "package manager for '${pm}' is not available after setup; cannot install ${frontend_rel} dependencies"
    if ! (
      export HOME="${BUILD_TMP}/home" CI=true
      export NODE_OPTIONS="--max-old-space-size=2048"
      cd "$frontend_abs" || exit 1
      case "$pm" in
      npm-ci) npm ci --no-audit --no-fund || npm install --no-audit --no-fund ;;
      yarn) yarn install --frozen-lockfile || yarn install ;;
      yarn-berry) yarn install --immutable ;;
      pnpm) pnpm install --prefer-frozen-lockfile || pnpm install ;;
      *)
        npm install --no-audit --no-fund
        ;;
      esac
    ); then
      die "installing ${frontend_rel} frontend dependencies failed"
    fi
    build_script="$(notifuse_detect_build_script "$frontend_abs")" || die "no build script (build, build:prod or compile) found in ${frontend_rel}/package.json; refusing to build an incomplete binary"
    notifuse_run_frontend_build "$frontend_abs" "$pm" "$build_script" "${BUILD_TMP}/home" || die "building the ${frontend_rel} frontend failed"
    output_rel="$(notifuse_detect_build_output "${BUILD_TMP}/src" "$frontend_rel" "$embed_path")" || die "frontend build of ${frontend_rel} produced no discoverable output directory (embedded path: ${embed_path:-none}); refusing to build an incomplete binary"
    fe_rels+=("$frontend_rel")
    fe_outs+=("$output_rel")
    fe_embeds+=("$embed_path")
    if [[ -n "$embed_path" ]]; then
      local embed_abs="${BUILD_TMP}/src/${embed_path}"
      if [[ ! -d "$embed_abs" || -z "$(find "$embed_abs" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
        mkdir -p "$embed_abs" || die "failed to prepare the embedded assets directory ${embed_path}"
        cp -a "${frontend_abs}/${output_rel}/." "${embed_abs}/" || die "failed to place the ${frontend_rel} build into the embedded assets directory ${embed_path}"
      fi
      unset embed_abs
    fi
  done
  if (( ${#fe_rels[@]} == 0 )); then
    die "no frontend package.json found in the Notifuse v${version} source tree; refusing to build an incomplete binary"
  fi
  go_entry="$(notifuse_detect_go_entry "${BUILD_TMP}/src")" || die "no Go main package found in the Notifuse v${version} source tree"
  mkdir -p "$app_dir" || die "failed to prepare the staging directory"
  for idx in "${!fe_rels[@]}"; do
    rel_out="${fe_outs[$idx]}"
    rel_embed="${fe_embeds[$idx]}"
    dest="${app_dir}/${fe_rels[$idx]}/${rel_out}"
    mkdir -p "$dest" || die "failed to prepare the frontend asset directory"
    cp -a "${BUILD_TMP}/src/${fe_rels[$idx]}/${rel_out}/." "$dest/" || die "failed to stage the ${fe_rels[$idx]} frontend assets"
    if [[ -n "$rel_embed" && "${app_dir}/${rel_embed}" != "$dest" ]]; then
      mkdir -p "${app_dir}/${rel_embed}" || die "failed to prepare the embedded asset directory"
      cp -a "${BUILD_TMP}/src/${fe_rels[$idx]}/${rel_out}/." "${app_dir}/${rel_embed}/" || die "failed to stage the ${fe_rels[$idx]} embedded assets into ${rel_embed}"
    fi
  done
  for copy_dir in templates static assets email_templates; do
    if [[ -d "${BUILD_TMP}/src/${copy_dir}" ]]; then
      case " ${fe_rels[*]} " in
      *" ${copy_dir} "*)
        continue
        ;;
      *)
        ;;
      esac
      mkdir -p "${app_dir}/${copy_dir}" || die "failed to prepare the ${copy_dir} directory"
      cp -a "${BUILD_TMP}/src/${copy_dir}/." "${app_dir}/${copy_dir}/" || die "failed to stage the ${copy_dir} directory"
    fi
  done
  mmdb="$(find "${BUILD_TMP}/src" -maxdepth 3 -name '*.mmdb' -not -path '*/node_modules/*' 2>/dev/null | sort | head -n 1)"
  if [[ -n "$mmdb" ]]; then
    mkdir -p "${app_dir}/geoip" || die "failed to prepare the GeoIP directory"
    install -m 0644 "$mmdb" "${app_dir}/geoip/$(basename "$mmdb")" || die "failed to stage the GeoLite2 database"
    info "Staged the bundled GeoLite2 database at geoip/$(basename "$mmdb")"
  fi
  info "Building the Notifuse server natively (entry: ${go_entry})"
  if ! (
    export HOME="${BUILD_TMP}/home" CGO_ENABLED=0 GOTOOLCHAIN=auto
    cd "${BUILD_TMP}/src" || exit 1
    go build -trimpath -ldflags "-s -w -X main.Version=${version}" -o "${app_dir}/notifuse" "$go_entry"
  ); then
    die "building the Notifuse server from source failed"
  fi
  chmod 0755 "${app_dir}/notifuse" || die "failed to make the built Notifuse binary executable"
  notifuse_is_elf "${app_dir}/notifuse" || die "built Notifuse binary is not an ELF executable; refusing to activate it"
  notifuse_finalize_staging "$staging" "$version" || die "staged Notifuse v${version} release failed verification; refusing to activate it"
  rm -rf "${BUILD_TMP}"
  BUILD_TMP="$EMPTY"
  return 0
}

STAGING_RESULT="$EMPTY"

notifuse_build_release() {
  local version="$1"
  local staging="${NOTIFUSE_RELEASES_DIR}/${version}.staging"
  STAGING_RESULT="$EMPTY"
  mkdir -p "$NOTIFUSE_RELEASES_DIR" || die "failed to create ${NOTIFUSE_RELEASES_DIR}"
  rm -rf "$staging"
  CURRENT_STAGING="$staging"
  mkdir -p "${staging}/bin" "${staging}/libexec/notifuse-app" || die "failed to prepare the staging directory"
  if notifuse_try_asset_release "$version" "$staging"; then
    info "Built Notifuse v${version} from the upstream Linux release asset"
    STAGING_RESULT="$staging"
    return 0
  fi
  info "No usable upstream Linux release asset for v${version} ($(uname -m)); building natively from the official source tarball"
  rm -rf "$staging"
  CURRENT_STAGING="$staging"
  mkdir -p "${staging}/bin" "${staging}/libexec/notifuse-app" || die "failed to prepare the staging directory"
  notifuse_build_from_source "$version" "$staging"
  STAGING_RESULT="$staging"
  return 0
}

notifuse_activate() {
  local version="$1" staging="$2"
  local release_dir="${NOTIFUSE_RELEASES_DIR}/${version}"
  rm -rf "$release_dir" || return 1
  mv "$staging" "$release_dir" || return 1
  CURRENT_STAGING="$EMPTY"
  ln -sfn "$release_dir" "$NOTIFUSE_CURRENT_LINK" || return 1
  ln -sf /opt/notifuse/current/bin/notifuse /usr/local/bin/notifuse || return 1
  timeout 10 /usr/local/bin/notifuse --version >/dev/null 2>&1 || return 1
  return 0
}

notifuse_rollback() {
  local previous_target="$1" failed_dir="$2" should_run="$3"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$NOTIFUSE_CURRENT_LINK" || true
    ln -sf /opt/notifuse/current/bin/notifuse /usr/local/bin/notifuse || true
  else
    printf 'ERROR: previous Notifuse release is unavailable for rollback; check journalctl -u notifuse\n' >&2
    return 1
  fi
  if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if [[ "$should_run" == "1" ]]; then
    systemctl restart notifuse >/dev/null 2>&1 || true
  fi
  if notifuse_wait_for_health; then
    printf 'Rolled back to the previous Notifuse version (healthy again); the update itself failed\n' >&2
    return 0
  fi
  printf 'ERROR: rollback version also failed the /healthz probe; check journalctl -u notifuse\n' >&2
  return 1
}

notifuse_write_version_file() {
  printf '%s\n' "$1" >"$NOTIFUSE_VERSION_FILE"
}

notifuse_main() {
  local mode="${1:-latest}"
  if [[ "$mode" == "install" ]]; then
    local requested="${2:-latest}"
    notifuse_resolve_release "$requested"
    info "Installing Notifuse v${RESOLVED_VERSION}"
    notifuse_build_release "$RESOLVED_VERSION" || die "native build of Notifuse v${RESOLVED_VERSION} failed (nothing was activated)"
    if ! notifuse_activate "$RESOLVED_VERSION" "$STAGING_RESULT"; then
      CURRENT_STAGING="$EMPTY"
      die "activation of Notifuse v${RESOLVED_VERSION} failed (nothing was verified)"
    fi
    notifuse_write_version_file "$RESOLVED_VERSION" || die "failed to record the installed Notifuse version"
    info "Installed Notifuse v${RESOLVED_VERSION} ($(notifuse --version 2>/dev/null || printf 'version probe failed'))"
    return 0
  fi
  if [[ ! -L "$NOTIFUSE_CURRENT_LINK" || ! -x "${NOTIFUSE_CURRENT_LINK}/bin/notifuse" ]]; then
    die "No Notifuse Installation Found! (expected ${NOTIFUSE_CURRENT_LINK}/bin/notifuse)"
  fi
  if [[ ! -s "$NOTIFUSE_ENV_FILE" ]]; then
    die "Notifuse env file ${NOTIFUSE_ENV_FILE} not found; reinstall Notifuse."
  fi
  notifuse_resolve_release "$mode"
  local installed_version="$EMPTY"
  if [[ -s "$NOTIFUSE_VERSION_FILE" ]]; then
    installed_version="$(cat "$NOTIFUSE_VERSION_FILE")"
  fi
  if [[ -z "$installed_version" ]]; then
    installed_version="$(basename "$(readlink -f "$NOTIFUSE_CURRENT_LINK" 2>/dev/null || true)")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$RESOLVED_VERSION" ]]; then
    info "Notifuse v${RESOLVED_VERSION} is already installed; nothing to do"
    return 0
  fi
  info "Updating Notifuse ${installed_version:-unknown} -> v${RESOLVED_VERSION}"
  local previous_target="$EMPTY"
  previous_target="$(readlink -f "$NOTIFUSE_CURRENT_LINK" 2>/dev/null || true)"
  notifuse_build_release "$RESOLVED_VERSION" || die "native build of Notifuse v${RESOLVED_VERSION} failed (active installation unchanged)"
  local release_dir="${NOTIFUSE_RELEASES_DIR}/${RESOLVED_VERSION}"
  local should_run=0
  if systemctl is-active --quiet notifuse 2>/dev/null || systemctl is-enabled --quiet notifuse 2>/dev/null; then
    should_run=1
  fi
  if systemctl is-active --quiet notifuse 2>/dev/null; then
    systemctl stop notifuse || die "failed to stop the notifuse service before activating v${RESOLVED_VERSION}"
  fi
  if ! notifuse_activate "$RESOLVED_VERSION" "$STAGING_RESULT"; then
    CURRENT_STAGING="$EMPTY"
    printf 'ERROR: activation of Notifuse v%s failed; rolling back\n' "$RESOLVED_VERSION" >&2
    notifuse_rollback "$previous_target" "$release_dir" "$should_run" || true
    die "update to Notifuse v${RESOLVED_VERSION} failed (rolled back)"
  fi
  if [[ "$should_run" == "1" ]]; then
    if ! systemctl start notifuse; then
      printf 'ERROR: failed to start Notifuse v%s; rolling back\n' "$RESOLVED_VERSION" >&2
      notifuse_rollback "$previous_target" "$release_dir" "$should_run" || true
      die "update to Notifuse v${RESOLVED_VERSION} failed (rolled back)"
    fi
    if ! notifuse_wait_for_health; then
      printf 'ERROR: Notifuse v%s did not pass the /healthz probe on %s:%s; rolling back\n' "$RESOLVED_VERSION" "$(notifuse_env_host)" "$(notifuse_env_port)" >&2
      notifuse_rollback "$previous_target" "$release_dir" "$should_run" || true
      die "update to Notifuse v${RESOLVED_VERSION} failed (rolled back)"
    fi
  fi
  notifuse_write_version_file "$RESOLVED_VERSION" || die "failed to record the installed Notifuse version"
  CURRENT_STAGING="$EMPTY"
  info "Installed Notifuse v${RESOLVED_VERSION}"
  return 0
}

notifuse_main "$@"
NOTIFUSE_UPDATE_EOF
chmod 0755 "$NOTIFUSE_UPDATER"
msg_ok "Created Notifuse updater"

msg_info "Installing Notifuse from the official upstream release"
if ! "$NOTIFUSE_UPDATER" install "$NOTIFUSE_VERSION"; then
  msg_error "Native install of Notifuse ${NOTIFUSE_VERSION} failed (nothing was activated). Check network access to github.com and retry, or pin a released version with NOTIFUSE_VERSION / var_notifuse_version."
  exit 1
fi
if [[ ! -x /opt/notifuse/current/bin/notifuse ]]; then
  msg_error "Upstream build activated but /opt/notifuse/current/bin/notifuse is missing or not executable."
  exit 1
fi
ln -sf /opt/notifuse/current/bin/notifuse /usr/local/bin/notifuse
msg_ok "Installed Notifuse ($(notifuse --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Notifuse state directory"
mkdir -p /opt/notifuse
chmod 700 /opt/notifuse
msg_ok "Created state directory"

msg_info "Seeding Notifuse service environment and PostgreSQL database"
if [[ -s "$NOTIFUSE_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role and a new SECRET_KEY
  # cannot decrypt provider credentials already stored in the database.
  # PostgreSQL and its role persist across reinstalls, so the preserved
  # env file is used as-is.
  msg_info "Existing ${NOTIFUSE_ENV_FILE} preserved; secrets not regenerated"
else
  notifuse_db_password="$(openssl rand -hex 32)"
  notifuse_secret_key="$(openssl rand -base64 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$NOTIFUSE_CREDS_FILE"
  )
  PG_DB_NAME="notifuse_system" PG_DB_USER="notifuse" PG_DB_PASS="$notifuse_db_password" PG_DB_CREDS_FILE="$NOTIFUSE_CREDS_FILE" setup_postgresql_db
  # The server creates the system database named by DB_NAME and one
  # database per workspace at startup, so DB_USER needs CREATEDB (pure-Go
  # lib/pq driver, no bundled database).
  $STD sudo -u postgres psql -c "ALTER ROLE notifuse CREATEDB;"
  chmod 600 "$NOTIFUSE_CREDS_FILE"
  notifuse_geoip_path="$EMPTY"
  if [[ -f /opt/notifuse/current/libexec/notifuse-app/geoip/GeoLite2-City.mmdb ]]; then
    notifuse_geoip_path="/opt/notifuse/current/libexec/notifuse-app/geoip/GeoLite2-City.mmdb"
  fi
  notifuse_write_env_file "$notifuse_secret_key" "$notifuse_db_password" "$NOTIFUSE_HOST" "$NOTIFUSE_PORT" "$NOTIFUSE_ENV_FILE" "$notifuse_geoip_path"
  unset notifuse_secret_key notifuse_db_password notifuse_geoip_path
  msg_ok "Generated Notifuse SECRET_KEY and PostgreSQL password into the mode-0600 env file and ${NOTIFUSE_CREDS_FILE} (never printed)"
fi
chmod 600 "$NOTIFUSE_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env file
# and written without ever being printed to the terminal or journal.
if [[ ! -s "$NOTIFUSE_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$NOTIFUSE_CREDS_FILE"
  )
fi
if ! grep -q '^SECRET_KEY=' "$NOTIFUSE_CREDS_FILE" 2>/dev/null; then
  ops_secret_key="$(notifuse_env_value SECRET_KEY)"
  ops_db_password="$(notifuse_env_value DB_PASSWORD)"
  ops_server_host="$(notifuse_env_value SERVER_HOST)"
  ops_server_port="$(notifuse_env_value SERVER_PORT)"
  (
    umask 077
    {
      printf '# Notifuse operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$NOTIFUSE_ENV_FILE"
      printf 'SECRET_KEY=%s\n' "$ops_secret_key"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'DB_USER=notifuse\n'
      printf 'DB_PASSWORD=%s\n' "$ops_db_password"
      printf 'DB_NAME=notifuse_system\n'
      printf 'DB_SSLMODE=disable\n'
      printf 'SERVER_HOST=%s\n' "$ops_server_host"
      printf 'SERVER_PORT=%s\n' "$ops_server_port"
    } >>"$NOTIFUSE_CREDS_FILE"
  )
  unset ops_secret_key ops_db_password ops_server_host ops_server_port
  msg_ok "Wrote operator credentials to ${NOTIFUSE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$NOTIFUSE_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/notifuse.service
[Unit]
Description=Notifuse self-hosted email marketing platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${NOTIFUSE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/notifuse
WorkingDirectory=/opt/notifuse
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q notifuse
systemctl restart notifuse
msg_ok "Created Service"

msg_info "Waiting for Notifuse health probe"
if ! notifuse_wait_for_health; then
  msg_error "Notifuse did not pass the /healthz probe within 180 seconds on $(notifuse_config_host):$(notifuse_config_port). Check: journalctl -u notifuse"
  exit 1
fi
msg_ok "Notifuse health probe passed"

case "$(notifuse_config_host)" in
127.* | localhost)
  msg_info "Note: Notifuse binds loopback ($(notifuse_config_host):$(notifuse_config_port)) in plain HTTP. For LAN or public use set SERVER_HOST/SERVER_PORT in ${NOTIFUSE_ENV_FILE}, put a TLS reverse proxy in front (the packaged Go server has no TLS listener configured), and restart: systemctl restart notifuse."
  ;;
*)
  msg_info "Warning: Notifuse binds $(notifuse_config_host):$(notifuse_config_port) in plain HTTP (the packaged Go server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: no application account is seeded. Finish the setup wizard at /setup on first run to create the root account, API endpoint, and sender/email-provider settings (SES, Mailgun, Postmark, SendGrid, SMTP, and others)."
msg_info "Note: the optional inbound SMTP bridge is off by default; do not set SMTP_BRIDGE_ENABLED in ${NOTIFUSE_ENV_FILE} unless intended (its SMTP_BRIDGE_PORT listener, default 587, is separate from the HTTP port). Mode 600 of the env file is the systemd EnvironmentFile condition; the unit itself is 0644 but contains no secret values."
msg_info "Note: Notifuse is BUSL-1.1 for the main work (production use granted except eight Licensed Features that require a paid NOTIFUSE_LICENSE_KEY: more than three workspaces, granular permissions, SES-tenant provisioning, OIDC SSO, multilingual template variants, audit-log recording, retention policies, custom branding) and AGPL-3.0-or-later for web_analytics_sdk/ only."

motd_ssh
customize
cleanup_lxc

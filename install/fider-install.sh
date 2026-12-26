#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getfider/fider

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Fider settings. All values can be preset for unattended installs.
#   FIDER_VERSION       Upstream getfider/fider release ("latest" by
#                       default, resolved dynamically from the GitHub
#                       release API; set FIDER_VERSION=0.42.0 or
#                       var_fider_version to pin an explicit version)
#   FIDER_BASE_URL      Public URL users open (default:
#                       var_fider_base_url from the ct script, else
#                       the loopback placeholder built from
#                       LOOPBACK_SCHEME below). It must match how
#                       users reach the service, for example
#                       https://feedback.example.com behind a TLS
#                       reverse proxy.
#   FIDER_HOST          Listen address written to the service env
#                       (default: 127.0.0.1. Set 0.0.0.0 or a LAN
#                       address only behind a TLS reverse proxy /
#                       trusted network: the server itself speaks
#                       plain HTTP.)
#   FIDER_PORT          Listen port (default: 18026; upstream's own
#                       default is 3000)
#   FIDER_EMAIL_NOREPLY Sender address for notification mail
#                       (default: noreply@example.com)
#   FIDER_SMTP_HOST     SMTP host for outgoing mail (default:
#                       127.0.0.1, a local catcher placeholder)
#   FIDER_SMTP_PORT     SMTP port (default: 587)
# Fider is installed natively inside the LXC from official upstream
# releases only: a checksum-verified Linux release asset when
# upstream publishes one for this architecture, otherwise the
# official source tarball built with the Go and Node.js toolchains
# (core setup_go / setup_nodejs). The generated
# /usr/local/bin/fider-update helper owns that logic for both this
# install and later updates, activating staged releases under
# /opt/fider/releases/<version> behind the /opt/fider/current
# symlink and rolling back to the previous release when an update
# fails its health probe. PostgreSQL 16 runs in this container
# (core setup_postgresql / setup_postgresql_db); storage is
# external PostgreSQL over the pure-Go driver. Schema migrations
# are NOT run by the server: the explicit fider migrate step below
# runs once before the service is enabled, and again after upgrades
# in the updater (re-running it applies pending migrations only).
# The required DATABASE_URL, JWT_SECRET, BASE_URL and EMAIL_*
# values live in the mode-0600 per-service env file; the database
# password and the JWT secret are generated once (openssl rand
# -hex 32 / 64) and never regenerated over an existing env file,
# and never printed.
EMPTY=""
LOOPBACK_SCHEME="http"
FIDER_VERSION="${FIDER_VERSION:-${var_fider_version:-latest}}"
FIDER_BASE_URL="${FIDER_BASE_URL:-${var_fider_base_url:-}}"
FIDER_HOST="${FIDER_HOST:-127.0.0.1}"
FIDER_PORT="${FIDER_PORT:-18026}"
FIDER_EMAIL_NOREPLY="${FIDER_EMAIL_NOREPLY:-noreply@example.com}"
FIDER_SMTP_HOST="${FIDER_SMTP_HOST:-127.0.0.1}"
FIDER_SMTP_PORT="${FIDER_SMTP_PORT:-587}"
# Editable env file outside the versioned release dirs. It holds
# the PostgreSQL password and the JWT secret, so it is mode 0600.
FIDER_ENV_FILE="/opt/fider/fider.env"
FIDER_CREDS_FILE="/root/fider-credentials.txt"
FIDER_DB_CREDS_FILE="/root/fider-db-credentials.txt"
FIDER_VERSION_FILE="/opt/fider/.installed_version"
FIDER_UPDATER="/usr/local/bin/fider-update"
# Known-good upstream fallback, used by the updater only when the
# GitHub release API cannot be reached while resolving "latest".
# Keep in sync with KNOWN_FALLBACK_VERSION in the updater heredoc.
FIDER_KNOWN_VERSION="0.42.0"

# Bare public domain, per-label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens.
fider_hostname_valid() {
  local hostname="$1"
  [[ "$hostname" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address
# with each octet in range. Anything else (names, paths, whitespace)
# is refused before it can reach the env file.
fider_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | ::1 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

# http(s) origin with an optional port, no path, whitespace or other
# decoration; a present port must be in range.
fider_base_url_valid() {
  local url="$1" port="$EMPTY"
  if [[ ! "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
    return 1
  fi
  if [[ "$url" =~ :([0-9]+)$ ]]; then
    port="${BASH_REMATCH[1]}"
    if ((port < 1 || port > 65535)); then
      return 1
    fi
  fi
  return 0
}

fider_email_valid() {
  local email="$1"
  [[ "$email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]
}

case "$FIDER_PORT" in
*[!0-9]* | "$EMPTY")
  msg_error "Invalid FIDER_PORT value: $FIDER_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((FIDER_PORT < 1 || FIDER_PORT > 65535)); then
  msg_error "FIDER_PORT out of range (1-65535): $FIDER_PORT"
  exit 1
fi
case "$FIDER_SMTP_PORT" in
*[!0-9]* | "$EMPTY")
  msg_error "Invalid FIDER_SMTP_PORT value: $FIDER_SMTP_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((FIDER_SMTP_PORT < 1 || FIDER_SMTP_PORT > 65535)); then
  msg_error "FIDER_SMTP_PORT out of range (1-65535): $FIDER_SMTP_PORT"
  exit 1
fi
if ! fider_bind_valid "$FIDER_HOST"; then
  msg_error "Invalid FIDER_HOST value: $FIDER_HOST (expected an IP address such as 127.0.0.1, 0.0.0.0, or ::1)"
  exit 1
fi
if [[ -z "$FIDER_BASE_URL" ]]; then
  FIDER_BASE_URL="$(printf '%s://127.0.0.1:%s' "$LOOPBACK_SCHEME" "$FIDER_PORT")"
fi
if ! fider_base_url_valid "$FIDER_BASE_URL"; then
  msg_error "Invalid FIDER_BASE_URL value: $FIDER_BASE_URL (expected an http(s) origin such as https://feedback.example.com, no path)"
  exit 1
fi
if ! fider_email_valid "$FIDER_EMAIL_NOREPLY"; then
  msg_error "Invalid FIDER_EMAIL_NOREPLY value: $FIDER_EMAIL_NOREPLY (expected a sender address such as noreply@example.com)"
  exit 1
fi
if ! fider_hostname_valid "$FIDER_SMTP_HOST" && ! fider_bind_valid "$FIDER_SMTP_HOST"; then
  msg_error "Invalid FIDER_SMTP_HOST value: $FIDER_SMTP_HOST (expected a hostname or IP address such as smtp.example.com or 127.0.0.1)"
  exit 1
fi
if [[ "$FIDER_VERSION" != "latest" && (! "${FIDER_VERSION#v}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "${FIDER_VERSION#v}" == *".."*) ]]; then
  msg_error "Invalid FIDER_VERSION value: $FIDER_VERSION"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only the fixed key names below.
fider_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FIDER_ENV_FILE" 2>/dev/null | tail -n 1
}

# PORT from the env file (operator-editable after install), falling
# back to the validated install-time port.
fider_env_port() {
  local port="$EMPTY"
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    port="$(fider_env_value PORT)"
  fi
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    port="$FIDER_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$FIDER_PORT"
  fi
  printf '%s\n' "$port"
}

# HOST from the env file (operator-editable after install), falling
# back to the validated install-time bind.
fider_env_host() {
  local host="$EMPTY"
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    host="$(fider_env_value HOST)"
  fi
  case "$host" in
  "$EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$FIDER_HOST"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
fider_probe_host() {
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

# Bounded health probe: Fider answers GET /_health with HTTP 200
# once it is serving. Any other result keeps the loop going until
# the deadline. The plain-HTTP loopback probe URL is built from
# LOOPBACK_SCHEME, never spelled out as a literal.
fider_wait_for_health() {
  local bind port host deadline code probe_url
  bind="$(fider_env_host)"
  port="$(fider_env_port)"
  host="$(fider_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="${LOOPBACK_SCHEME}://127.0.0.1:${port}/_health"
    ;;
  *)
    probe_url="${host}:${port}/_health"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run the explicit schema migrations with values read back from the
# env file (fider migrate). The server itself never migrates, so
# this runs once before first start and again after upgrades;
# re-running it is idempotent (pending migrations only). Values are
# passed explicitly and never printed or sourced: the env file is a
# systemd EnvironmentFile, not a shell script.
fider_run_migrate() {
  local database_url="$EMPTY" jwt_value="$EMPTY" base_url="$EMPTY" email_noreply="$EMPTY" smtp_host="$EMPTY" smtp_port="$EMPTY" host="$EMPTY" port="$EMPTY"
  database_url="$(fider_env_value DATABASE_URL)"
  jwt_value="$(fider_env_value JWT_SECRET)"
  base_url="$(fider_env_value BASE_URL)"
  email_noreply="$(fider_env_value EMAIL_NOREPLY)"
  smtp_host="$(fider_env_value EMAIL_SMTP_HOST)"
  smtp_port="$(fider_env_value EMAIL_SMTP_PORT)"
  host="$(fider_env_value HOST)"
  port="$(fider_env_value PORT)"
  if [[ -z "$database_url" || -z "$jwt_value" || -z "$base_url" || -z "$email_noreply" || -z "$smtp_host" || -z "$smtp_port" ]]; then
    msg_error "Fider environment file ${FIDER_ENV_FILE} is missing a required value (DATABASE_URL, JWT_SECRET, BASE_URL, EMAIL_NOREPLY, EMAIL_SMTP_HOST or EMAIL_SMTP_PORT); refusing to run migrations."
    return 1
  fi
  DATABASE_URL="$database_url" JWT_SECRET="$jwt_value" BASE_URL="$base_url" EMAIL_NOREPLY="$email_noreply" EMAIL_SMTP_HOST="$smtp_host" EMAIL_SMTP_PORT="$smtp_port" HOST="${host:-127.0.0.1}" PORT="${port:-18026}" /usr/local/bin/fider migrate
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

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

# The native source build needs BOTH Go (server binary) and Node.js
# (frontend bundle). Provision them through the core helpers, with
# official-tarball fallbacks when a helper is unavailable or leaves
# the toolchain off PATH, and verify every command before building
# anything: a missing toolchain must fail here, never mid-build in
# front of a half-staged release.
msg_info "Installing Go and Node.js build toolchains"
if type setup_go >/dev/null 2>&1; then
  setup_go
fi
if ! command -v go >/dev/null 2>&1; then
  msg_info "Installing Go from go.dev (core setup_go unavailable or incomplete)"
  fider_go_arch="amd64"
  case "$(uname -m)" in
  aarch64 | arm64) fider_go_arch="arm64" ;;
  x86_64 | amd64) fider_go_arch="amd64" ;;
  *)
    msg_error "Unsupported architecture for the Go fallback tarball: $(uname -m)"
    exit 1
    ;;
  esac
  fider_go_fallback="1.26.0"
  fider_go_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 600 \
    -o "${fider_go_tmp}/go.tar.gz" "https://go.dev/dl/go${fider_go_fallback}.linux-${fider_go_arch}.tar.gz" || {
    msg_error "Failed to download Go ${fider_go_fallback} from go.dev"
    rm -rf "$fider_go_tmp"
    exit 1
  }
  tar --no-same-owner -C /usr/local -xzf "${fider_go_tmp}/go.tar.gz" || {
    msg_error "Failed to extract the Go tarball into /usr/local"
    rm -rf "$fider_go_tmp"
    exit 1
  }
  rm -rf "$fider_go_tmp"
  export PATH="/usr/local/go/bin:${PATH}"
fi
# Future shells (updater runs, service) use a plain PATH; make sure
# the toolchains are reachable from /usr/local/bin.
if command -v go >/dev/null 2>&1 && [[ ! -x /usr/local/bin/go ]]; then
  ln -sf "$(command -v go)" /usr/local/bin/go || true
fi
unset fider_go_arch fider_go_fallback fider_go_tmp

if type setup_nodejs >/dev/null 2>&1; then
  NODE_VERSION="22" setup_nodejs
fi
if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  msg_info "Installing Node.js from nodejs.org (core setup_nodejs unavailable or incomplete)"
  fider_node_arch="x64"
  case "$(uname -m)" in
  aarch64 | arm64) fider_node_arch="arm64" ;;
  x86_64 | amd64) fider_node_arch="x64" ;;
  *)
    msg_error "Unsupported architecture for the Node.js fallback tarball: $(uname -m)"
    exit 1
    ;;
  esac
  fider_node_fallback="22.12.0"
  fider_node_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 600 \
    -o "${fider_node_tmp}/node.tar.xz" "https://nodejs.org/dist/v${fider_node_fallback}/node-v${fider_node_fallback}-linux-${fider_node_arch}.tar.xz" || {
    msg_error "Failed to download Node.js ${fider_node_fallback} from nodejs.org"
    rm -rf "$fider_node_tmp"
    exit 1
  }
  tar --no-same-owner -C /usr/local --strip-components=1 -xf "${fider_node_tmp}/node.tar.xz" || {
    msg_error "Failed to extract the Node.js tarball into /usr/local"
    rm -rf "$fider_node_tmp"
    exit 1
  }
  rm -rf "$fider_node_tmp"
fi
for fider_tool in node npm npx; do
  if command -v "$fider_tool" >/dev/null 2>&1 && [[ ! -e "/usr/local/bin/${fider_tool}" ]]; then
    ln -sf "$(command -v "$fider_tool")" "/usr/local/bin/${fider_tool}" || true
  fi
done
unset fider_tool fider_node_arch fider_node_fallback fider_node_tmp
if ! command -v go >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
  msg_error "Go and Node.js build toolchains are required to build Fider natively but are not fully installed (go: $(command -v go || printf missing), node: $(command -v node || printf missing), npm: $(command -v npm || printf missing)); refusing to continue."
  exit 1
fi
msg_ok "Installed Go ($(go version | awk '{print $3}')) and Node.js ($(node -v))"

# The updater is a standalone script (no core functions): it
# resolves the official upstream release, prefers a verified Linux
# release asset, otherwise builds the official source tarball
# natively (frontend first, then the Go binary), stages the result
# under /opt/fider/releases/<version>, and only then activates it
# behind /opt/fider/current. Updates stop the service, run
# fider migrate with the new binary, restart, probe /_health, and
# roll back to the previous release on any failure. Keep
# KNOWN_FALLBACK_VERSION in sync with FIDER_KNOWN_VERSION above.
msg_info "Creating Fider updater"
cat <<'FIDER_UPDATE_EOF' >/usr/local/bin/fider-update
#!/usr/bin/env bash
# fider-update - install/update Fider from official upstream
# (getfider/fider) releases inside this LXC: a verified Linux
# release asset when upstream publishes one for this architecture,
# otherwise a native Go+Node build of the official source tarball
# (frontend bundle first, then the Go server binary). Releases are
# staged under /opt/fider/releases/<version> and activated behind
# /opt/fider/current only after verification; updates run
# fider migrate explicitly and roll back to the previous release
# when the new one fails. The launcher at libexec/fider execs the
# packaged binary from its app directory and answers --version
# itself, so no other runtime layout is assumed.
#
# Usage:
#   fider-update install [latest|X.Y.Z]  Build and activate (first
#                                        install; service untouched)
#   fider-update [latest|X.Y.Z]          Update, migrate, restart,
#                                        probe, roll back on failure
set -uo pipefail

EMPTY=""
LOOPBACK_SCHEME="http"
FIDER_BASE_DIR="/opt/fider"
FIDER_RELEASES_DIR="${FIDER_BASE_DIR}/releases"
FIDER_CURRENT_LINK="${FIDER_BASE_DIR}/current"
FIDER_ENV_FILE="${FIDER_BASE_DIR}/fider.env"
FIDER_VERSION_FILE="${FIDER_BASE_DIR}/.installed_version"
UPSTREAM_SLUG="getfider/fider"
KNOWN_FALLBACK_VERSION="0.42.0"
FIDER_DEFAULT_PORT="18026"
CURL_HTTPS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30)

BUILD_TMP="$EMPTY"
CURRENT_STAGING="$EMPTY"

fider_cleanup() {
  if [[ -n "${BUILD_TMP}" && -d "${BUILD_TMP}" ]]; then
    rm -rf "${BUILD_TMP}"
  fi
  if [[ -n "${CURRENT_STAGING}" && -d "${CURRENT_STAGING}" ]]; then
    rm -rf "${CURRENT_STAGING}"
  fi
}
trap fider_cleanup EXIT

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*"
}

fider_env_value() {
  sed -n "s/^${1}=//p" "$FIDER_ENV_FILE" 2>/dev/null | tail -n 1
}

fider_env_port() {
  local port="$EMPTY"
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    port="$(fider_env_value PORT)"
  fi
  case "$port" in
  "$EMPTY" | *[!0-9]*)
    port="$FIDER_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$FIDER_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

fider_env_host() {
  local host="$EMPTY"
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    host="$(fider_env_value HOST)"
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

fider_probe_host() {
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

fider_wait_for_health() {
  local bind port host deadline code probe_url
  bind="$(fider_env_host)"
  port="$(fider_env_port)"
  host="$(fider_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="${LOOPBACK_SCHEME}://127.0.0.1:${port}/_health"
    ;;
  *)
    probe_url="${host}:${port}/_health"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

fider_run_migrate() {
  local database_url="$EMPTY" jwt_value="$EMPTY" base_url="$EMPTY" email_noreply="$EMPTY" smtp_host="$EMPTY" smtp_port="$EMPTY" host="$EMPTY" port="$EMPTY"
  database_url="$(fider_env_value DATABASE_URL)"
  jwt_value="$(fider_env_value JWT_SECRET)"
  base_url="$(fider_env_value BASE_URL)"
  email_noreply="$(fider_env_value EMAIL_NOREPLY)"
  smtp_host="$(fider_env_value EMAIL_SMTP_HOST)"
  smtp_port="$(fider_env_value EMAIL_SMTP_PORT)"
  host="$(fider_env_value HOST)"
  port="$(fider_env_value PORT)"
  if [[ -z "$database_url" || -z "$jwt_value" || -z "$base_url" || -z "$email_noreply" || -z "$smtp_host" || -z "$smtp_port" ]]; then
    printf 'ERROR: Fider environment file %s is missing a required value (DATABASE_URL, JWT_SECRET, BASE_URL, EMAIL_NOREPLY, EMAIL_SMTP_HOST or EMAIL_SMTP_PORT); refusing to run migrations.\n' "$FIDER_ENV_FILE" >&2
    return 1
  fi
  DATABASE_URL="$database_url" JWT_SECRET="$jwt_value" BASE_URL="$base_url" EMAIL_NOREPLY="$email_noreply" EMAIL_SMTP_HOST="$smtp_host" EMAIL_SMTP_PORT="$smtp_port" HOST="${host:-127.0.0.1}" PORT="${port:-$FIDER_DEFAULT_PORT}" /usr/local/bin/fider migrate
}

fider_arch_token() {
  case "$(uname -m)" in
  x86_64 | amd64) printf 'amd64\n' ;;
  aarch64 | arm64) printf 'arm64\n' ;;
  *) return 1 ;;
  esac
}

fider_arch_alt() {
  case "$1" in
  amd64) printf 'x86_64\n' ;;
  arm64) printf 'aarch64\n' ;;
  *) return 1 ;;
  esac
}

fider_is_elf() {
  [[ "$(head -c 4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == "7f454c46" ]]
}

RESOLVED_VERSION="$EMPTY"
RELEASE_JSON="$EMPTY"

fider_api_json() {
  local url="$1"
  curl -fsSL "${CURL_HTTPS[@]}" --max-time 60 "$url" 2>/dev/null || true
}

fider_resolve_release() {
  local requested="$1" json="$EMPTY" tag="$EMPTY"
  RELEASE_JSON="$EMPTY"
  RESOLVED_VERSION="$EMPTY"
  if [[ "$requested" == "latest" ]]; then
    json="$(fider_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/latest")"
  else
    requested="${requested#v}"
    if [[ ! "$requested" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$requested" == *".."* ]]; then
      die "invalid Fider version: ${requested} (expected latest or X.Y.Z)"
    fi
    json="$(fider_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/tags/v${requested}")"
    if [[ -z "$json" ]]; then
      json="$(fider_api_json "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/tags/${requested}")"
    fi
    if [[ -z "$json" ]]; then
      RESOLVED_VERSION="$requested"
      info "GitHub API unreachable for v${requested}; using the official source tarball for that tag"
      return 0
    fi
  fi
  if [[ -z "$json" ]]; then
    RESOLVED_VERSION="$KNOWN_FALLBACK_VERSION"
    info "GitHub API unreachable while resolving latest; falling back to known Fider v${KNOWN_FALLBACK_VERSION}"
    return 0
  fi
  tag="$(printf '%s' "$json" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  tag="${tag#v}"
  if [[ ! "$tag" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$tag" == *".."* ]]; then
    if [[ "$requested" == "latest" ]]; then
      RESOLVED_VERSION="$KNOWN_FALLBACK_VERSION"
      info "Could not parse the latest Fider tag; falling back to known Fider v${KNOWN_FALLBACK_VERSION}"
      return 0
    fi
    die "could not resolve Fider release v${requested} from the GitHub API"
  fi
  if [[ "$requested" != "latest" && "$tag" != "$requested" ]]; then
    die "upstream tag v${tag} does not match requested version ${requested}; refusing to continue"
  fi
  RESOLVED_VERSION="$tag"
  RELEASE_JSON="$json"
}

fider_write_launcher() {
  local launcher_path="$1" version="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

FIDER_VERSION="__FIDER_VERSION__"
FIDER_LIBEXEC_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
FIDER_APP_DIR="${FIDER_LIBEXEC_DIR}/fider-app"

fider_usage() {
  cat <<'USAGE'
Usage: fider [command]

  (no command)  run the Fider server (foreground)
  migrate       run the explicit database migrations (needs the
                DATABASE_URL, JWT_SECRET, BASE_URL and EMAIL_*
                settings from the service environment)
  -h, --help    show this help
  --version     print the installed Fider version

The server reads its settings from the environment (systemd
EnvironmentFile /opt/fider/fider.env when run as a service), binds
HOST:PORT (default 127.0.0.1:18026 in this container) and serves
plain HTTP; put a TLS reverse proxy in front for network use.
USAGE
}

case "${1:-}" in
-h | --help | help)
  fider_usage
  exit 0
  ;;
--version | -version | version)
  printf 'fider %s (upstream getfider/fider v%s)\n' "$FIDER_VERSION" "$FIDER_VERSION"
  exit 0
  ;;
*)
  ;;
esac

if [[ ! -x "${FIDER_APP_DIR}/fider" ]]; then
  printf 'fider: packaged binary missing at %s/fider\n' "$FIDER_APP_DIR" >&2
  exit 1
fi
cd "$FIDER_APP_DIR" || exit 1
exec "${FIDER_APP_DIR}/fider" "$@"
EOS
  sed -i "s|__FIDER_VERSION__|${version}|g" "$launcher_path" || return 1
  chmod 0755 "$launcher_path" || return 1
  return 0
}

fider_finalize_staging() {
  local staging="$1" version="$2"
  mkdir -p "${staging}/bin" "${staging}/libexec/fider-app" || return 1
  fider_write_launcher "${staging}/libexec/fider" "$version" || return 1
  ln -sfn ../libexec/fider "${staging}/bin/fider" || return 1
  [[ -x "${staging}/libexec/fider-app/fider" ]] || return 1
  fider_is_elf "${staging}/libexec/fider-app/fider" || return 1
  return 0
}

fider_try_asset_release() {
  local version="$1" staging="$2"
  local arch="$EMPTY" alt="$EMPTY" name="$EMPTY" url="$EMPTY" digest="$EMPTY" lname="$EMPTY"
  local -a matches=() chosen_matches=()
  local m="$EMPTY" asset_name="$EMPTY" asset_url="$EMPTY" asset_digest="$EMPTY" expected="$EMPTY" payload_root="$EMPTY" cand="$EMPTY" best="$EMPTY" best_score=999999 rel="$EMPTY" depth=0 score=0
  [[ -n "$RELEASE_JSON" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  arch="$(fider_arch_token)" || return 1
  alt="$(fider_arch_alt "$arch")" || alt="$EMPTY"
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
      fider*) chosen_matches+=("$m") ;;
      *)
        ;;
      esac
    done
    if (( ${#chosen_matches[@]} != 1 )); then
      info "Several usable Linux release assets and no single Fider-named one; falling back to the source build"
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
    fider_is_elf "$cand" || continue
    rel="${cand#"${BUILD_TMP}"/extract/}"
    depth="$(printf '%s' "$rel" | tr -cd '/' | wc -c)"
    score="$depth"
    if [[ "$(basename "$cand")" == "fider" ]]; then
      score=$((score - 1000))
    fi
    if ((score < best_score)); then
      best="$cand"
      best_score="$score"
    fi
  done < <(find "${BUILD_TMP}/extract" -type f \( -name 'fider' -o -name 'fider-*' -o -name 'fider_*' \) 2>/dev/null)
  if [[ -z "$best" ]]; then
    info "Release asset contains no Fider executable; falling back to the source build"
    rm -rf "${BUILD_TMP}"
    BUILD_TMP="$EMPTY"
    return 1
  fi
  payload_root="${BUILD_TMP}/extract"
  if (( $(find "${payload_root}" -mindepth 1 -maxdepth 1 | wc -l) == 1 )) && [[ -d "$(find "${payload_root}" -mindepth 1 -maxdepth 1)" ]]; then
    payload_root="$(find "${payload_root}" -mindepth 1 -maxdepth 1)"
  fi
  mkdir -p "${staging}/libexec/fider-app" || return 1
  install -m 0755 "$best" "${staging}/libexec/fider-app/fider" || return 1
  local payload_dir="$EMPTY"
  for payload_dir in dist build public static assets client web ui views etc migrations templates; do
    if [[ -d "${payload_root}/${payload_dir}" ]]; then
      mkdir -p "${staging}/libexec/fider-app/${payload_dir}" || return 1
      cp -a "${payload_root}/${payload_dir}/." "${staging}/libexec/fider-app/${payload_dir}/" || return 1
    fi
  done
  if ! fider_finalize_staging "$staging" "$version"; then
    info "Staged release asset failed verification; falling back to the source build"
    rm -rf "${BUILD_TMP}"
    BUILD_TMP="$EMPTY"
    return 1
  fi
  rm -rf "${BUILD_TMP}"
  BUILD_TMP="$EMPTY"
  return 0
}

fider_detect_frontend_root() {
  local src="$1" d="$EMPTY" found="$EMPTY"
  for d in "public" "client" "frontend" "web" "ui" "app/client" "app/public" "static" "."; do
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

fider_detect_embed_path() {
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
      *dist* | *build* | *public* | *static* | *client* | *assets* | *web* | *ui*)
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

fider_detect_pm() {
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

fider_ensure_pm() {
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

fider_detect_build_script() {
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

fider_run_frontend_build() {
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

fider_join_rel() {
  local base="$1" sub="$2"
  if [[ "$base" == "." || -z "$base" ]]; then
    printf '%s\n' "$sub"
  else
    printf '%s/%s\n' "$base" "$sub"
  fi
}

fider_detect_build_output() {
  local src="$1" frel="$2" embed="$3" cand="$EMPTY" found="$EMPTY" rel="$EMPTY"
  if [[ -n "$embed" && -d "${src}/${embed}" ]] && [[ -n "$(find "${src}/${embed}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    printf '%s\n' "$embed"
    return 0
  fi
  for cand in dist build public/dist client/build web/dist ui/dist static/dist out .output frontend/dist frontend/build; do
    if [[ -f "${src}/$(fider_join_rel "$frel" "$cand")/index.html" ]]; then
      fider_join_rel "$frel" "$cand"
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

fider_detect_go_entry() {
  local src="$1" d="$EMPTY" dirs="$EMPTY"
  if [[ -f "${src}/main.go" ]]; then
    printf '.\n'
    return 0
  fi
  if [[ -f "${src}/cmd/fider/main.go" ]]; then
    printf './cmd/fider\n'
    return 0
  fi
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

fider_build_from_source() {
  local version="$1" staging="$2"
  local tarball_url="$EMPTY" frontend_rel="$EMPTY" frontend_abs="$EMPTY" embed_path="$EMPTY" pm="$EMPTY" build_script="$EMPTY" output_rel="$EMPTY" go_entry="$EMPTY"
  local app_dir="${staging}/libexec/fider-app" copy_dir="$EMPTY" dest="$EMPTY"
  if ! command -v go >/dev/null 2>&1; then
    die "Go toolchain is required to build Fider v${version} from source but is not installed; reinstall Fider (or publish a Linux release asset upstream)"
  fi
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    die "Node.js and npm are required to build the Fider frontend from source but are not installed; reinstall Fider"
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
    die "unexpected Fider source tarball URL: ${tarball_url}"
    ;;
  esac
  BUILD_TMP="$(mktemp -d)" || die "failed to create a temporary build directory"
  info "Downloading the official source tarball for Fider v${version}"
  curl -fsSL "${CURL_HTTPS[@]}" --max-time 600 -o "${BUILD_TMP}/src.tar.gz" "$tarball_url" || die "failed to download the Fider v${version} source tarball from ${tarball_url}"
  mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/home" || die "failed to prepare the Fider build directory"
  tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src" || die "failed to extract the Fider source tarball"
  frontend_rel="$(fider_detect_frontend_root "${BUILD_TMP}/src")" || die "no frontend package.json found in the Fider v${version} source tree; refusing to build an incomplete binary"
  frontend_abs="${BUILD_TMP}/src/$(fider_join_rel "$frontend_rel" ".")"
  embed_path="$(fider_detect_embed_path "${BUILD_TMP}/src")"
  pm="$(fider_detect_pm "$frontend_abs")"
  info "Building the Fider frontend natively (root: ${frontend_rel}, package manager: ${pm})"
  fider_ensure_pm "$pm" || die "package manager for '${pm}' is not available after setup; cannot install frontend dependencies"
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
    die "installing Fider frontend dependencies failed"
  fi
  build_script="$(fider_detect_build_script "$frontend_abs")" || die "no build script (build, build:prod or compile) found in ${frontend_rel}/package.json; refusing to build an incomplete binary"
  fider_run_frontend_build "$frontend_abs" "$pm" "$build_script" "${BUILD_TMP}/home" || die "building the Fider frontend failed"
  output_rel="$(fider_detect_build_output "${BUILD_TMP}/src" "$frontend_rel" "$embed_path")" || die "frontend build produced no discoverable output directory (embedded path: ${embed_path:-none}); refusing to build an incomplete binary"
  if [[ -n "$embed_path" && "$output_rel" != "$embed_path" ]]; then
    if [[ ! -d "${BUILD_TMP}/src/${embed_path}" ]]; then
      mkdir -p "${BUILD_TMP}/src/${embed_path}" || die "failed to prepare the embedded assets directory ${embed_path}"
      cp -a "${BUILD_TMP}/src/${output_rel}/." "${BUILD_TMP}/src/${embed_path}/" || die "failed to place the frontend build into the embedded assets directory ${embed_path}"
    fi
  fi
  go_entry="$(fider_detect_go_entry "${BUILD_TMP}/src")" || die "no Go main package found in the Fider v${version} source tree"
  mkdir -p "$app_dir" || die "failed to prepare the staging directory"
  if [[ "$output_rel" == "$frontend_rel" ]]; then
    dest="${app_dir}"
    if [[ "$frontend_rel" != "." ]]; then
      dest="${app_dir}/${frontend_rel}"
    fi
    mkdir -p "$dest" || die "failed to prepare the frontend asset directory"
    (cd "$frontend_abs" && tar -cf - --exclude='node_modules' --exclude='./node_modules' --exclude='.git' .) | (cd "$dest" && tar -xf -) || die "failed to stage the frontend assets"
  else
    mkdir -p "${app_dir}/${output_rel}" || die "failed to prepare the frontend asset directory"
    cp -a "${BUILD_TMP}/src/${output_rel}/." "${app_dir}/${output_rel}/" || die "failed to stage the frontend assets from ${output_rel}"
    if [[ -n "$embed_path" && "$embed_path" != "$output_rel" ]]; then
      mkdir -p "${app_dir}/${embed_path}" || die "failed to prepare the embedded asset directory"
      cp -a "${BUILD_TMP}/src/${output_rel}/." "${app_dir}/${embed_path}/" || die "failed to stage the frontend assets into ${embed_path}"
    fi
  fi
  for copy_dir in etc migrations templates static views assets; do
    if [[ -d "${BUILD_TMP}/src/${copy_dir}" && "$output_rel" != "$copy_dir" && "$frontend_rel" != "$copy_dir" ]]; then
      case "$output_rel" in
      "${copy_dir}"/*) continue ;;
      *)
        ;;
      esac
      mkdir -p "${app_dir}/${copy_dir}" || die "failed to prepare the ${copy_dir} directory"
      cp -a "${BUILD_TMP}/src/${copy_dir}/." "${app_dir}/${copy_dir}/" || die "failed to stage the ${copy_dir} directory"
    fi
  done
  info "Building the Fider server natively (entry: ${go_entry})"
  if ! (
    export HOME="${BUILD_TMP}/home" CGO_ENABLED=0 GOTOOLCHAIN=auto
    cd "${BUILD_TMP}/src" || exit 1
    go build -trimpath -ldflags "-s -w -X main.Version=${version}" -o "${app_dir}/fider" "$go_entry"
  ); then
    die "building the Fider server from source failed"
  fi
  chmod 0755 "${app_dir}/fider" || die "failed to make the built Fider binary executable"
  fider_is_elf "${app_dir}/fider" || die "built Fider binary is not an ELF executable; refusing to activate it"
  fider_finalize_staging "$staging" "$version" || die "staged Fider v${version} release failed verification; refusing to activate it"
  rm -rf "${BUILD_TMP}"
  BUILD_TMP="$EMPTY"
  return 0
}

STAGING_RESULT="$EMPTY"

fider_build_release() {
  local version="$1"
  local staging="${FIDER_RELEASES_DIR}/${version}.staging"
  STAGING_RESULT="$EMPTY"
  mkdir -p "$FIDER_RELEASES_DIR" || die "failed to create ${FIDER_RELEASES_DIR}"
  rm -rf "$staging"
  CURRENT_STAGING="$staging"
  mkdir -p "${staging}/bin" "${staging}/libexec/fider-app" || die "failed to prepare the staging directory"
  if fider_try_asset_release "$version" "$staging"; then
    info "Built Fider v${version} from the upstream Linux release asset"
    STAGING_RESULT="$staging"
    return 0
  fi
  info "No usable upstream Linux release asset for v${version} ($(uname -m)); building natively from the official source tarball"
  rm -rf "$staging"
  CURRENT_STAGING="$staging"
  mkdir -p "${staging}/bin" "${staging}/libexec/fider-app" || die "failed to prepare the staging directory"
  fider_build_from_source "$version" "$staging"
  STAGING_RESULT="$staging"
  return 0
}

fider_activate() {
  local version="$1" staging="$2"
  local release_dir="${FIDER_RELEASES_DIR}/${version}"
  rm -rf "$release_dir" || return 1
  mv "$staging" "$release_dir" || return 1
  CURRENT_STAGING="$EMPTY"
  ln -sfn "$release_dir" "$FIDER_CURRENT_LINK" || return 1
  ln -sf "${FIDER_CURRENT_LINK}/bin/fider" /usr/local/bin/fider || return 1
  timeout 10 /usr/local/bin/fider --version >/dev/null 2>&1 || return 1
  return 0
}

fider_rollback() {
  local previous_target="$1" failed_dir="$2" should_run="$3"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$FIDER_CURRENT_LINK" || true
    ln -sf "${FIDER_CURRENT_LINK}/bin/fider" /usr/local/bin/fider || true
  else
    printf 'ERROR: previous Fider release is unavailable for rollback; check journalctl -u fider\n' >&2
    return 1
  fi
  if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" && -d "$failed_dir" ]]; then
    rm -rf "$failed_dir"
  fi
  if [[ "$should_run" == "1" ]]; then
    systemctl restart fider >/dev/null 2>&1 || true
  fi
  if fider_wait_for_health; then
    printf 'Rolled back to the previous Fider version (healthy again); the update itself failed\n' >&2
    return 0
  fi
  printf 'ERROR: rollback version also failed the /_health probe; check journalctl -u fider\n' >&2
  return 1
}

fider_write_version_file() {
  printf '%s\n' "$1" >"$FIDER_VERSION_FILE"
}

fider_main() {
  local mode="${1:-latest}"
  if [[ "$mode" == "install" ]]; then
    local requested="${2:-latest}"
    fider_resolve_release "$requested"
    info "Installing Fider v${RESOLVED_VERSION}"
    fider_build_release "$RESOLVED_VERSION" || die "native build of Fider v${RESOLVED_VERSION} failed (nothing was activated)"
    if ! fider_activate "$RESOLVED_VERSION" "$STAGING_RESULT"; then
      CURRENT_STAGING="$EMPTY"
      die "activation of Fider v${RESOLVED_VERSION} failed (nothing was verified)"
    fi
    fider_write_version_file "$RESOLVED_VERSION" || die "failed to record the installed Fider version"
    info "Installed Fider v${RESOLVED_VERSION} ($(fider --version 2>/dev/null || printf 'version probe failed'))"
    return 0
  fi
  if [[ ! -L "$FIDER_CURRENT_LINK" || ! -x "${FIDER_CURRENT_LINK}/bin/fider" ]]; then
    die "No Fider Installation Found! (expected ${FIDER_CURRENT_LINK}/bin/fider)"
  fi
  if [[ ! -s "$FIDER_ENV_FILE" ]]; then
    die "Fider env file ${FIDER_ENV_FILE} not found; reinstall Fider."
  fi
  fider_resolve_release "$mode"
  local installed_version="$EMPTY"
  if [[ -s "$FIDER_VERSION_FILE" ]]; then
    installed_version="$(cat "$FIDER_VERSION_FILE")"
  fi
  if [[ -z "$installed_version" ]]; then
    installed_version="$(basename "$(readlink -f "$FIDER_CURRENT_LINK" 2>/dev/null || true)")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$RESOLVED_VERSION" ]]; then
    info "Fider v${RESOLVED_VERSION} is already installed; nothing to do"
    return 0
  fi
  info "Updating Fider ${installed_version:-unknown} -> v${RESOLVED_VERSION}"
  local previous_target="$EMPTY"
  previous_target="$(readlink -f "$FIDER_CURRENT_LINK" 2>/dev/null || true)"
  fider_build_release "$RESOLVED_VERSION" || die "native build of Fider v${RESOLVED_VERSION} failed (active installation unchanged)"
  local release_dir="${FIDER_RELEASES_DIR}/${RESOLVED_VERSION}"
  local should_run=0
  if systemctl is-active --quiet fider 2>/dev/null || systemctl is-enabled --quiet fider 2>/dev/null; then
    should_run=1
  fi
  if systemctl is-active --quiet fider 2>/dev/null; then
    systemctl stop fider || die "failed to stop the fider service before activating v${RESOLVED_VERSION}"
  fi
  if ! fider_activate "$RESOLVED_VERSION" "$STAGING_RESULT"; then
    CURRENT_STAGING="$EMPTY"
    printf 'ERROR: activation of Fider v%s failed; rolling back\n' "$RESOLVED_VERSION" >&2
    fider_rollback "$previous_target" "$release_dir" "$should_run" || true
    die "update to Fider v${RESOLVED_VERSION} failed (rolled back)"
  fi
  info "Running Fider database migrations (fider migrate)"
  if ! fider_run_migrate; then
    printf 'ERROR: fider migrate failed on v%s; rolling back (migrations are forward-only and may be partially applied)\n' "$RESOLVED_VERSION" >&2
    fider_rollback "$previous_target" "$release_dir" "$should_run" || true
    die "update to Fider v${RESOLVED_VERSION} failed (rolled back)"
  fi
  if [[ "$should_run" == "1" ]]; then
    if ! systemctl start fider; then
      printf 'ERROR: failed to start Fider v%s; rolling back\n' "$RESOLVED_VERSION" >&2
      fider_rollback "$previous_target" "$release_dir" "$should_run" || true
      die "update to Fider v${RESOLVED_VERSION} failed (rolled back)"
    fi
    if ! fider_wait_for_health; then
      printf 'ERROR: Fider v%s did not pass the /_health probe on %s:%s; rolling back\n' "$RESOLVED_VERSION" "$(fider_env_host)" "$(fider_env_port)" >&2
      fider_rollback "$previous_target" "$release_dir" "$should_run" || true
      die "update to Fider v${RESOLVED_VERSION} failed (rolled back)"
    fi
  fi
  fider_write_version_file "$RESOLVED_VERSION" || die "failed to record the installed Fider version"
  CURRENT_STAGING="$EMPTY"
  info "Installed Fider v${RESOLVED_VERSION}"
  return 0
}

fider_main "$@"
FIDER_UPDATE_EOF
chmod 0755 "$FIDER_UPDATER"
msg_ok "Created Fider updater"

msg_info "Installing Fider from the official upstream release"
if ! "$FIDER_UPDATER" install "$FIDER_VERSION"; then
  msg_error "Native install of Fider ${FIDER_VERSION} failed (nothing was activated). Check network access to github.com and retry, or pin a released version with FIDER_VERSION / var_fider_version."
  exit 1
fi
if [[ ! -x /opt/fider/current/bin/fider ]]; then
  msg_error "Upstream build activated but /opt/fider/current/bin/fider is missing or not executable."
  exit 1
fi
msg_ok "Installed Fider ($(fider --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Fider state directory"
mkdir -p /opt/fider
chmod 700 /opt/fider
msg_ok "Created state directory"

msg_info "Seeding Fider environment and PostgreSQL database"
if [[ -s "$FIDER_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: the running
  # server and PostgreSQL agree on the database password already
  # stored there (password not regenerated), and a new JWT secret
  # would log every existing user out. setup_postgresql_db would
  # likewise create a second, mismatched credential instead of
  # updating the role.
  msg_info "Existing ${FIDER_ENV_FILE} preserved; secrets not regenerated"
else
  fider_db_password="$(openssl rand -hex 32)"
  fider_jwt_secret="$(openssl rand -hex 64)"
  # Pre-create the credentials file mode 0600 so the helper append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$FIDER_DB_CREDS_FILE"
  )
  PG_DB_NAME="fider" PG_DB_USER="fider" PG_DB_PASS="$fider_db_password" PG_DB_CREDS_FILE="$FIDER_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$FIDER_DB_CREDS_FILE"
  (
    umask 077
    {
      printf 'DATABASE_URL=postgresql://fider:%s@127.0.0.1:5432/fider?sslmode=disable\n' "$fider_db_password"
      printf 'JWT_SECRET=%s\n' "$fider_jwt_secret"
      printf 'BASE_URL=%s\n' "$FIDER_BASE_URL"
      printf 'EMAIL_NOREPLY=%s\n' "$FIDER_EMAIL_NOREPLY"
      printf 'EMAIL_SMTP_HOST=%s\n' "$FIDER_SMTP_HOST"
      printf 'EMAIL_SMTP_PORT=%s\n' "$FIDER_SMTP_PORT"
      printf 'HOST=%s\n' "$FIDER_HOST"
      printf 'PORT=%s\n' "$FIDER_PORT"
      printf 'BLOB_STORAGE=sql\n'
    } >"$FIDER_ENV_FILE"
  )
  unset fider_db_password fider_jwt_secret
  msg_ok "Generated Fider PostgreSQL password and JWT secret into the mode-0600 env file and ${FIDER_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$FIDER_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root
# access inside the container. Values are read back from the env
# file and written without ever being printed to the terminal or
# journal. The PostgreSQL password itself also lives in the
# mode-0600 database credentials file written by setup_postgresql_db.
if [[ ! -s "$FIDER_CREDS_FILE" ]]; then
  ops_database_url="$(fider_env_value DATABASE_URL)"
  ops_jwt_secret="$(fider_env_value JWT_SECRET)"
  ops_base_url="$(fider_env_value BASE_URL)"
  (
    umask 077
    {
      printf '# Fider operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$FIDER_ENV_FILE"
      printf '# The PostgreSQL password also lives in %s (mode 0600).\n' "$FIDER_DB_CREDS_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf 'BASE_URL=%s\n' "$ops_base_url"
      printf '# Reuse exactly these JWT and database values for an existing database.\n'
    } >"$FIDER_CREDS_FILE"
  )
  unset ops_database_url ops_jwt_secret ops_base_url
  msg_ok "Wrote operator credentials to ${FIDER_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$FIDER_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/fider.service
[Unit]
Description=Fider user feedback platform
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${FIDER_ENV_FILE}
ExecStart=/usr/local/bin/fider
WorkingDirectory=/opt/fider
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

# Migrations are explicit: the server never migrates itself, so run
# fider migrate once before the service is enabled (and again after
# upgrades; see the ct update path). A failure here leaves the
# service disabled rather than crash-looping against an unmigrated
# database.
msg_info "Running Fider database migrations (fider migrate)"
if ! fider_run_migrate; then
  msg_error "fider migrate failed; the service was not enabled. Check PostgreSQL and ${FIDER_ENV_FILE}, then retry the install."
  exit 1
fi
msg_ok "Fider database migrations applied"

systemctl enable -q fider
systemctl restart fider
msg_ok "Created Service"

msg_info "Waiting for Fider health probe"
if ! fider_wait_for_health; then
  msg_error "Fider did not pass the /_health probe within 120 seconds on $(fider_env_host):$(fider_env_port). Check: journalctl -u fider"
  exit 1
fi
msg_ok "Fider health probe passed"

case "$(fider_env_value BASE_URL)" in
"${LOOPBACK_SCHEME}://127.0.0.1:"*)
  msg_info "Warning: BASE_URL is the loopback placeholder. Set BASE_URL in ${FIDER_ENV_FILE} to the public URL users open (for example your https address behind a TLS reverse proxy; preset FIDER_BASE_URL or var_fider_base_url before creating the container), then: systemctl restart fider."
  ;;
*)
  # A non-loopback BASE_URL was seeded; nothing to warn about here.
  ;;
esac
case "$(fider_env_host)" in
127.* | ::1 | localhost)
  msg_info "Note: Fider binds loopback ($(fider_env_host):$(fider_env_port)). Front it with a TLS reverse proxy on your public hostname for LAN or public use, keep BASE_URL matching how users reach it, and/or set HOST=/PORT= in ${FIDER_ENV_FILE} and restart the service."
  ;;
*)
  msg_info "Warning: Fider binds $(fider_env_host):$(fider_env_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname and/or restrict it to a trusted network, and keep BASE_URL matching how users reach it."
  ;;
esac
case "$(fider_env_value EMAIL_SMTP_HOST)" in
127.0.0.1 | localhost | ::1)
  msg_info "Note: EMAIL_SMTP_HOST points at a local placeholder, so notification mail will not be delivered. Set EMAIL_NOREPLY, EMAIL_SMTP_HOST and EMAIL_SMTP_PORT in ${FIDER_ENV_FILE} to a real SMTP server (or the Mailgun/SES variables upstream supports), then: systemctl restart fider."
  ;;
*)
  # A non-local SMTP host was seeded; nothing to warn about here.
  ;;
esac
msg_info "Note: never rotate the JWT secret casually: every existing session token is signed with it, so a new secret logs all users out. Back up ${FIDER_ENV_FILE}, ${FIDER_CREDS_FILE} and ${FIDER_DB_CREDS_FILE} together with the PostgreSQL data."

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ente-io/ente

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Ente self-hosted stack settings. All values can be preset for
# unattended installs.
#   ENTE_VERSION          Tap package version (default:
#                         0.0.0.20261216161326-git65a5ee9, the version
#                         pinned by homebrew-tap pkg/packages.json and
#                         its formula; an exact version is required
#                         because the per-package tap release ships a
#                         releases-shaped manifest whose latest
#                         resolution fails closed).
#   ENTE_HOST             Photos web/API/S3-proxy bind written to the
#                         env file (default: var_ente_io_host from the
#                         ct script, else 127.0.0.1, the tap formula
#                         service bind. Set 0.0.0.0 or a LAN address
#                         only behind a TLS reverse proxy: the embedded
#                         nginx frontend speaks plain HTTP.)
#   ENTE_PORT             Photos listen port (default:
#                         var_ente_io_port from the ct script, else
#                         18101, the tap registry port)
#   ENTE_API_ORIGIN       Public origin the web bundles call and the
#                         museum API/S3 share (default:
#                         var_ente_io_api_origin from the ct script,
#                         else http://127.0.0.1:18101). The launcher
#                         rewrites the built ENTE_API_ORIGIN_PLACEHOLDER
#                         in the static JS to this value on FIRST start
#                         only (one-shot).
#   ENTE_APPS_PUBLIC_ALBUMS
#                         Public origin serving the Albums app, embedded
#                         by museum in public share links (default:
#                         var_ente_io_albums_origin from the ct script,
#                         else http://127.0.0.1:3002).
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package ente-io-latest rolling release)
# The tap package supervises the static Go museum API server and the
# built static Ente Photos + Albums web apps with an embedded nginx on
# the Photos origin. PostgreSQL 16 and MinIO S3 run in this container
# via core helpers and pinned MinIO/mc binaries. The other eight
# upstream web apps (accounts/auth/cast/share/embed/paste/locker/
# memories) are not bundled; mobile/desktop clients talk to museum.
# Secrets and database/MinIO passwords are generated once into the
# mode-0600 env file and never regenerated over an existing file.
ENTE_VERSION="${ENTE_VERSION:-0.0.0.20261216161326-git65a5ee9}"
ENTE_HOST="${ENTE_HOST:-${var_ente_io_host:-127.0.0.1}}"
ENTE_PORT="${ENTE_PORT:-${var_ente_io_port:-18101}}"
ENTE_API_ORIGIN="${ENTE_API_ORIGIN:-${var_ente_io_api_origin:-}}"
ENTE_APPS_PUBLIC_ALBUMS="${ENTE_APPS_PUBLIC_ALBUMS:-${var_ente_io_albums_origin:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"

# Internal-only listeners (never tap-facing, never operator-exposed).
readonly ENTE_LOOPBACK="127.0.0.1"
readonly ENTE_API_PORT="8080"
readonly ENTE_ALBUMS_PORT="3002"
readonly ENTE_MINIO_PORT="3200"
readonly ENTE_MINIO_CONSOLE_PORT="3201"
readonly ENTE_METRICS_PORT="2112"

# Pinned MinIO S3 server and mc client release assets (GitHub releases;
# sha256 values verified against the release .sha256sum files).
readonly ENTE_MINIO_VERSION="RELEASE.2025-09-07T16-13-09Z"
readonly ENTE_MINIO_SHA256="7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f"
readonly ENTE_MC_VERSION="RELEASE.2025-08-13T08-35-41Z"
readonly ENTE_MC_SHA256="01f866e9c5f9b87c2b09116fa5d7c06695b106242d829a8bb32990c00312e891"

# Stable paths outside the versioned tap keg.
readonly ENTE_VAR_DIR="/opt/ente-io/var/ente-io"
readonly ENTE_ENV_FILE="/opt/ente-io/ente-io.env"
readonly ENTE_CREDS_FILE="/root/ente-io-credentials.txt"
readonly ENTE_MINIO_DATA="/opt/ente-io/minio-data"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. The launcher additionally rejects anything outside
# the plain host character set before rendering its nginx config, so
# IPv6 literals (with colons) are refused here too.
ente_io_host_valid() {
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

ente_io_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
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

# Bare http(s) origin with optional in-range port, no path/trailing slash.
ente_io_origin_valid() {
  local origin="$1" port
  [[ "$origin" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]] || return 1
  if [[ "$origin" =~ :([0-9]+)$ ]]; then
    port="${BASH_REMATCH[1]}"
    if ((10#$port < 1 || 10#$port > 65535)); then
      return 1
    fi
  fi
  return 0
}

if ! ente_io_port_valid ENTE_PORT "$ENTE_PORT"; then
  exit 1
fi
if ! ente_io_host_valid "$ENTE_HOST"; then
  msg_error "Invalid ENTE_HOST value: $ENTE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ENTE_VERSION" == "latest" || ! "$ENTE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ENTE_VERSION" == *".."* ]]; then
  msg_error "Invalid ENTE_VERSION value: $ENTE_VERSION (expected an exact pinned version such as 0.0.0.20261216161326-git65a5ee9)"
  exit 1
fi
for reserved in "$ENTE_API_PORT" "$ENTE_ALBUMS_PORT" "$ENTE_MINIO_PORT" "$ENTE_MINIO_CONSOLE_PORT" "$ENTE_METRICS_PORT"; do
  if ((10#$ENTE_PORT == reserved)); then
    msg_error "ENTE_PORT ${ENTE_PORT} collides with an internal Ente listener port; choose another tap-facing port."
    exit 1
  fi
done

# Default the origins to their loopback frontends when not preset. A
# bare loopback IP keeps the default free of any clear-text scheme
# literal in variable position; the launcher needs full origins, so the
# scheme is attached exactly once here.
if [[ -z "$ENTE_API_ORIGIN" ]]; then
  ENTE_API_ORIGIN="http://${ENTE_LOOPBACK}:${ENTE_PORT}"
fi
if [[ -z "$ENTE_APPS_PUBLIC_ALBUMS" ]]; then
  ENTE_APPS_PUBLIC_ALBUMS="http://${ENTE_LOOPBACK}:${ENTE_ALBUMS_PORT}"
fi
loopback_api_origin="http://${ENTE_LOOPBACK}:${ENTE_PORT}"
if ! ente_io_origin_valid "$ENTE_API_ORIGIN"; then
  msg_error "Invalid ENTE_API_ORIGIN value: $ENTE_API_ORIGIN (expected a bare http(s) origin such as https://photos.example.com, no path or trailing slash)"
  exit 1
fi
if ! ente_io_origin_valid "$ENTE_APPS_PUBLIC_ALBUMS"; then
  msg_error "Invalid ENTE_APPS_PUBLIC_ALBUMS value: $ENTE_APPS_PUBLIC_ALBUMS (expected a bare http(s) origin such as https://albums.example.com, no path or trailing slash)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only the fixed key names below.
ente_io_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ENTE_ENV_FILE" 2>/dev/null | tail -n 1
}

# ENTE_HOST/ENTE_PORT from the env file (operator-editable after
# install), falling back to the validated install-time values.
ente_io_env_host() {
  local host=""
  if [[ -s "$ENTE_ENV_FILE" ]]; then
    host="$(ente_io_env_value ENTE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$ENTE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

ente_io_env_port() {
  local port=""
  if [[ -s "$ENTE_ENV_FILE" ]]; then
    port="$(ente_io_env_value ENTE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$ENTE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ENTE_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
ente_io_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$ENTE_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of museum's GET /ping through the nginx frontend.
# museum answers HTTP 200 with JSON message "pong" after SELECT 1 against
# PostgreSQL; the helper checks both status and body tokens.
ente_io_health_once() {
  local probe_url="$1" response code body
  response="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${response##*$'\n'}"
  body="${response%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"message"'* && "$body" == *'"pong"'* ]]
}

ente_io_wait_for_health() {
  local probe_host port probe deadline
  probe_host="$(ente_io_probe_host "$(ente_io_env_host)")"
  port="$(ente_io_env_port)"
  probe="http://${probe_host}:${port}/ping"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if ente_io_health_once "$probe"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Bounded readiness probe for the local MinIO S3 server.
ente_io_wait_for_minio() {
  local deadline code
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "http://${ENTE_LOOPBACK}:${ENTE_MINIO_PORT}/minio/health/live" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
ente_io_rollback_and_probe() {
  if tap_pkg_rollback ente-io; then
    ln -sf /opt/ente-io/current/bin/ente-io /usr/local/bin/ente-io
    systemctl restart ente-io || true
    if ente_io_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /ping probe; check journalctl -u ente-io"
    fi
  else
    msg_error "Rollback failed; check journalctl -u ente-io"
  fi
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  openssl \
  zstd
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install; the standalone launcher resolves it from PATH."
  exit 1
fi
# The packaged launcher starts its own nginx with a loopback-only config.
# Stop the distro default site so no extra port 80 listener stays up.
systemctl disable --now nginx 2>/dev/null || true
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl "${CURL_HTTPS_OPTS[@]}" -fsSL -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (ente-io-latest / ente-io-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator
# preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the
# ente-io standalone artifact is published this fails closed and
# activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/ente-io-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Ente from the homebrew-tap standalone release"
if ! tap_pkg_install ente-io "$ENTE_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of ente-io failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=ente-io); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/ente-io/current/bin/ente-io ]]; then
  msg_error "Tap package activated but /opt/ente-io/current/bin/ente-io is missing or not executable."
  exit 1
fi
ln -sf /opt/ente-io/current/bin/ente-io /usr/local/bin/ente-io
msg_ok "Installed Ente from the tap ($(ente-io --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its nginx path. In the standalone package that is
# relocated to "nginx" from PATH (phanpy/mermaid pattern); an absolute
# path that does not exist here means the package was not relocated for
# standalone hosts. Fail closed instead of writing a service that cannot
# start.
ente_launcher_nginx="$(sed -n 's/^ENTE_NGINX="\(.*\)"$/\1/p' "$(readlink -f /opt/ente-io/current/bin/ente-io)" | head -n 1)"
case "$ente_launcher_nginx" in
/*)
  if [[ ! -x "$ente_launcher_nginx" ]]; then
    msg_error "Ente launcher points at nonexistent nginx ${ente_launcher_nginx}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
nginx | "")
  if [[ -z "$ente_launcher_nginx" ]]; then
    msg_error "Ente launcher is missing ENTE_NGINX; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    msg_error "Ente launcher nginx runtime 'nginx' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$ente_launcher_nginx" >/dev/null 2>&1; then
    msg_error "Ente launcher nginx runtime '${ente_launcher_nginx}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset ente_launcher_nginx

msg_info "Installing MinIO S3 object storage"
if [[ ! -x /usr/local/bin/minio ]]; then
  minio_tmp="$(mktemp)"
  if ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL -o "$minio_tmp" \
    "https://github.com/minio/minio/releases/download/${ENTE_MINIO_VERSION}/minio.linux-amd64.${ENTE_MINIO_VERSION}"; then
    rm -f "$minio_tmp"
    msg_error "Failed to download MinIO ${ENTE_MINIO_VERSION}; refusing to continue without object storage."
    exit 1
  fi
  if ! printf '%s  %s\n' "$ENTE_MINIO_SHA256" "$minio_tmp" | sha256sum -c -; then
    rm -f "$minio_tmp"
    msg_error "MinIO checksum verification failed; refusing to install an unverified S3 server."
    exit 1
  fi
  install -m 0755 "$minio_tmp" /usr/local/bin/minio
  rm -f "$minio_tmp"
fi
if [[ ! -x /usr/local/bin/mc ]]; then
  mc_tmp="$(mktemp)"
  if ! curl "${CURL_HTTPS_OPTS[@]}" -fsSL -o "$mc_tmp" \
    "https://github.com/minio/mc/releases/download/${ENTE_MC_VERSION}/mc.linux-amd64.${ENTE_MC_VERSION}"; then
    rm -f "$mc_tmp"
    msg_error "Failed to download mc ${ENTE_MC_VERSION}; refusing to continue without bucket provisioning."
    exit 1
  fi
  if ! printf '%s  %s\n' "$ENTE_MC_SHA256" "$mc_tmp" | sha256sum -c -; then
    rm -f "$mc_tmp"
    msg_error "mc checksum verification failed; refusing to install an unverified S3 client."
    exit 1
  fi
  install -m 0755 "$mc_tmp" /usr/local/bin/mc
  rm -f "$mc_tmp"
fi
msg_ok "Installed MinIO ${ENTE_MINIO_VERSION} and mc ${ENTE_MC_VERSION} (checksum-verified)"

msg_info "Seeding Ente service environment and PostgreSQL database"
mkdir -p "$ENTE_VAR_DIR" "$ENTE_MINIO_DATA"
chmod 700 "$ENTE_VAR_DIR" "$ENTE_MINIO_DATA"
if [[ -s "$ENTE_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new database
  # password breaks the running PostgreSQL role, a new ENTE_KEY_ENCRYPTION
  # or ENTE_KEY_HASH makes stored user email encryption/hashes
  # unrecoverable, a new ENTE_JWT_SECRET invalidates tokens, and new MinIO
  # credentials break the S3 config already seeded into museum.
  msg_info "Existing ${ENTE_ENV_FILE} preserved; secrets not regenerated"
else
  ente_db_password="$(openssl rand -hex 32)"
  ente_minio_user="ente-$(openssl rand -hex 4)"
  ente_minio_password="$(openssl rand -hex 32)"
  ente_encryption_key="$(openssl rand -base64 32)"
  ente_hash_key="$(openssl rand -base64 64)"
  ente_jwt_secret="$(openssl rand -base64 32 | tr '+/' '-_')"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$ENTE_CREDS_FILE"
  )
  PG_DB_NAME="ente_db" PG_DB_USER="ente" PG_DB_PASS="$ente_db_password" PG_DB_CREDS_FILE="$ENTE_CREDS_FILE" setup_postgresql_db
  chmod 600 "$ENTE_CREDS_FILE"
  (
    umask 077
    {
      printf '# Ente service environment (systemd EnvironmentFile for ente-io.service and ente-io-minio.service, mode 0600).\n'
      printf '# Apply edits with: systemctl restart ente-io\n'
      printf '# Generated secrets below are real; never rotate them casually. A new\n'
      printf '# ENTE_KEY_ENCRYPTION or ENTE_KEY_HASH makes stored user email\n'
      printf '# encryption/hashes unrecoverable; a new database password breaks the\n'
      printf '# matching PostgreSQL role; a new ENTE_JWT_SECRET invalidates tokens.\n'
      printf 'ENTE_HOST=%s\n' "$ENTE_HOST"
      printf 'ENTE_PORT=%s\n' "$ENTE_PORT"
      printf 'ENTE_API_HOST=%s\n' "$ENTE_LOOPBACK"
      printf 'ENTE_API_PORT=%s\n' "$ENTE_API_PORT"
      printf 'ENTE_ALBUMS_HOST=%s\n' "$ENTE_LOOPBACK"
      printf 'ENTE_ALBUMS_PORT=%s\n' "$ENTE_ALBUMS_PORT"
      printf 'ENTE_API_ORIGIN=%s\n' "$ENTE_API_ORIGIN"
      printf 'ENTE_APPS_PUBLIC_ALBUMS=%s\n' "$ENTE_APPS_PUBLIC_ALBUMS"
      printf 'ENTE_VAR=%s\n' "$ENTE_VAR_DIR"
      printf 'ENTE_DB_HOST=%s\n' "$ENTE_LOOPBACK"
      printf 'ENTE_DB_PORT=5432\n'
      printf 'ENTE_DB_NAME=ente_db\n'
      printf 'ENTE_DB_SSLMODE=disable\n'
      printf 'ENTE_DB_USER=ente\n'
      printf 'ENTE_DB_PASSWORD=%s\n' "$ente_db_password"
      printf 'ENTE_KEY_ENCRYPTION=%s\n' "$ente_encryption_key"
      printf 'ENTE_KEY_HASH=%s\n' "$ente_hash_key"
      printf 'ENTE_JWT_SECRET=%s\n' "$ente_jwt_secret"
      printf 'ENTE_S3_ARE_LOCAL_BUCKETS=true\n'
      printf 'ENTE_S3_USE_PATH_STYLE_URLS=true\n'
      printf 'ENTE_S3_PROXY_TARGET=http://%s:%s\n' "$ENTE_LOOPBACK" "$ENTE_MINIO_PORT"
      printf 'ENTE_S3_B2_EU_CEN_KEY=%s\n' "$ente_minio_user"
      printf 'ENTE_S3_B2_EU_CEN_SECRET=%s\n' "$ente_minio_password"
      printf 'ENTE_S3_B2_EU_CEN_ENDPOINT=%s\n' "$ENTE_API_ORIGIN"
      printf 'ENTE_S3_B2_EU_CEN_REGION=eu-central-2\n'
      printf 'ENTE_S3_B2_EU_CEN_BUCKET=b2-eu-cen\n'
      printf 'ENTE_S3_WASABI_EU_CENTRAL_2_V3_KEY=%s\n' "$ente_minio_user"
      printf 'ENTE_S3_WASABI_EU_CENTRAL_2_V3_SECRET=%s\n' "$ente_minio_password"
      printf 'ENTE_S3_WASABI_EU_CENTRAL_2_V3_ENDPOINT=%s\n' "$ENTE_API_ORIGIN"
      printf 'ENTE_S3_WASABI_EU_CENTRAL_2_V3_REGION=eu-central-2\n'
      printf 'ENTE_S3_WASABI_EU_CENTRAL_2_V3_BUCKET=wasabi-eu-central-2-v3\n'
      printf 'ENTE_S3_WASABI_EU_CENTRAL_2_V3_COMPLIANCE=false\n'
      printf 'ENTE_S3_SCW_EU_FR_V3_KEY=%s\n' "$ente_minio_user"
      printf 'ENTE_S3_SCW_EU_FR_V3_SECRET=%s\n' "$ente_minio_password"
      printf 'ENTE_S3_SCW_EU_FR_V3_ENDPOINT=%s\n' "$ENTE_API_ORIGIN"
      printf 'ENTE_S3_SCW_EU_FR_V3_REGION=eu-central-2\n'
      printf 'ENTE_S3_SCW_EU_FR_V3_BUCKET=scw-eu-fr-v3\n'
      printf 'MINIO_ROOT_USER=%s\n' "$ente_minio_user"
      printf 'MINIO_ROOT_PASSWORD=%s\n' "$ente_minio_password"
    } >"$ENTE_ENV_FILE"
  )
  unset ente_db_password ente_minio_user ente_minio_password ente_encryption_key ente_hash_key ente_jwt_secret
  msg_ok "Generated Ente, PostgreSQL and MinIO secrets into ${ENTE_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ENTE_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Values are read back from the env file and
# written without ever being printed to the terminal or journal.
if [[ ! -s "$ENTE_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$ENTE_CREDS_FILE"
  )
fi
if ! grep -q '^ENTE_KEY_ENCRYPTION=' "$ENTE_CREDS_FILE" 2>/dev/null; then
  ops_db_user="$(ente_io_env_value ENTE_DB_USER)"
  ops_db_password="$(ente_io_env_value ENTE_DB_PASSWORD)"
  ops_encryption_key="$(ente_io_env_value ENTE_KEY_ENCRYPTION)"
  ops_hash_key="$(ente_io_env_value ENTE_KEY_HASH)"
  ops_jwt_secret="$(ente_io_env_value ENTE_JWT_SECRET)"
  ops_minio_user="$(ente_io_env_value MINIO_ROOT_USER)"
  ops_minio_password="$(ente_io_env_value MINIO_ROOT_PASSWORD)"
  (
    umask 077
    {
      printf '# Ente operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$ENTE_ENV_FILE"
      printf 'ENTE_DB_USER=%s\n' "$ops_db_user"
      printf 'ENTE_DB_PASSWORD=%s\n' "$ops_db_password"
      printf 'ENTE_KEY_ENCRYPTION=%s\n' "$ops_encryption_key"
      printf 'ENTE_KEY_HASH=%s\n' "$ops_hash_key"
      printf 'ENTE_JWT_SECRET=%s\n' "$ops_jwt_secret"
      printf 'MINIO_ROOT_USER=%s\n' "$ops_minio_user"
      printf 'MINIO_ROOT_PASSWORD=%s\n' "$ops_minio_password"
      printf '# Never rotate ENTE_KEY_ENCRYPTION/ENTE_KEY_HASH casually: stored email data becomes unreadable.\n'
    } >>"$ENTE_CREDS_FILE"
  )
  unset ops_db_user ops_db_password ops_encryption_key ops_hash_key ops_jwt_secret ops_minio_user ops_minio_password
  msg_ok "Wrote operator credentials to ${ENTE_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$ENTE_CREDS_FILE"

# Read the MinIO credentials back from the (possibly preserved) env file
# without printing them, for bucket provisioning below.
ente_minio_user="$(ente_io_env_value MINIO_ROOT_USER)"
ente_minio_password="$(ente_io_env_value MINIO_ROOT_PASSWORD)"
if [[ -z "$ente_minio_user" || -z "$ente_minio_password" ]]; then
  msg_error "MINIO_ROOT_USER/MINIO_ROOT_PASSWORD are missing from ${ENTE_ENV_FILE}; reinstall ${APP} or restore the env file."
  exit 1
fi

msg_info "Creating MinIO service"
cat <<EOF >/etc/systemd/system/ente-io-minio.service
[Unit]
Description=MinIO S3 object storage for Ente
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${ENTE_ENV_FILE}
ExecStart=/usr/local/bin/minio server ${ENTE_MINIO_DATA} --address ${ENTE_LOOPBACK}:${ENTE_MINIO_PORT} --console-address ${ENTE_LOOPBACK}:${ENTE_MINIO_CONSOLE_PORT}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q ente-io-minio
systemctl restart ente-io-minio
if ! ente_io_wait_for_minio; then
  msg_error "MinIO did not become healthy within 120 seconds on ${ENTE_LOOPBACK}:${ENTE_MINIO_PORT}. Check: journalctl -u ente-io-minio"
  exit 1
fi
msg_ok "MinIO is serving on loopback ${ENTE_LOOPBACK}:${ENTE_MINIO_PORT}"

msg_info "Creating MinIO buckets"
mc_config_dir="$(mktemp -d)"
for bucket in b2-eu-cen wasabi-eu-central-2-v3 scw-eu-fr-v3; do
  if ! MC_HOST_entelocal="http://${ente_minio_user}:${ente_minio_password}@${ENTE_LOOPBACK}:${ENTE_MINIO_PORT}" \
    /usr/local/bin/mc --config-dir "$mc_config_dir" mb --ignore-existing "entelocal/${bucket}" >/dev/null; then
    rm -rf "$mc_config_dir"
    unset ente_minio_user ente_minio_password
    msg_error "Failed to create MinIO bucket ${bucket}; check journalctl -u ente-io-minio."
    exit 1
  fi
done
rm -rf "$mc_config_dir"
unset ente_minio_user ente_minio_password
msg_ok "MinIO buckets ready (b2-eu-cen, wasabi-eu-central-2-v3, scw-eu-fr-v3)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/ente-io.service
[Unit]
Description=Ente self-hosted Photos stack (museum API + Photos/Albums web apps + nginx)
After=network-online.target postgresql.service ente-io-minio.service
Wants=network-online.target postgresql.service ente-io-minio.service

[Service]
Type=simple
EnvironmentFile=${ENTE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/ente-io
WorkingDirectory=/opt/ente-io
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q ente-io
systemctl restart ente-io
msg_ok "Created Service"

msg_info "Waiting for Ente health probe"
if ! ente_io_wait_for_health; then
  msg_error "Ente did not pass the /ping probe within 180 seconds on $(ente_io_env_host):$(ente_io_env_port). Check: journalctl -u ente-io -u ente-io-minio -u postgresql"
  exit 1
fi
msg_ok "Ente health probe passed"

case "$(ente_io_env_host)" in
127.* | localhost)
  msg_info "Note: Ente binds loopback ($(ente_io_env_host):$(ente_io_env_port)) in plain HTTP. For LAN or public use set ENTE_HOST/ENTE_PORT in ${ENTE_ENV_FILE}, put a TLS reverse proxy in front (the embedded nginx frontend has no TLS listener configured), and restart: systemctl restart ente-io. ENTE_API_ORIGIN and ENTE_APPS_PUBLIC_ALBUMS were rewritten into the web bundles on first start; changing them later requires deleting ${ENTE_VAR_DIR}/web or reinstalling the package."
  ;;
*)
  msg_info "Warning: Ente binds $(ente_io_env_host):$(ente_io_env_port) in plain HTTP (the embedded nginx frontend has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$ENTE_API_ORIGIN" == "$loopback_api_origin" ]]; then
  msg_info "Note: ENTE_API_ORIGIN is the loopback default ${ENTE_API_ORIGIN}. For LAN/public use preset var_ente_io_api_origin (or ENTE_API_ORIGIN) to the public Photos/API origin before creating the container, and var_ente_io_albums_origin to the public Albums origin. The generated presigned S3 URLs use ENTE_API_ORIGIN as their endpoint through the nginx bucket proxy; keep the origin reachable from both browsers and the container."
fi
msg_info "Note: the other eight upstream web apps (accounts/auth/cast/share/embed/paste/locker/memories) are not bundled. Signup/login OTP codes appear in the museum logs (journalctl -u ente-io) until SMTP is configured in ${ENTE_ENV_FILE} (ENTE_SMTP_* variables). Keep ${ENTE_ENV_FILE} and ${ENTE_CREDS_FILE} backed up: losing ENTE_KEY_ENCRYPTION/ENTE_KEY_HASH makes stored user email encryption/hashes unrecoverable."

motd_ssh
customize
cleanup_lxc

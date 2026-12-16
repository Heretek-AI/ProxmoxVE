#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/brave/go-sync

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Brave Sync Server settings. All values can be preset for unattended
# installs.
#   BRAVE_SYNC_SERVER_VERSION  Tap package version (default:
#                              0.1.21.20261106223504-git76745a6, the
#                              version pinned by the homebrew-tap formula
#                              and pkg/packages.json). Exact version only:
#                              the per-package tap release ships a
#                              releases-shaped manifest, so latest fails
#                              closed.
#   BRAVE_SYNC_SERVER_HOST     Listen address written to the env file
#                              (default: var_brave_sync_server_host from
#                              the ct script, else 127.0.0.1, the tap
#                              formula launcher bind. Set 0.0.0.0 or a LAN
#                              address only behind a TLS reverse proxy:
#                              the server speaks plain HTTP.)
#   BRAVE_SYNC_SERVER_PORT     Listen port (default:
#                              var_brave_sync_server_port from the ct
#                              script, else 18110, the tap registry port;
#                              upstream hardcodes :8295 on all interfaces)
#   TAP_ARCH                   Tap package arch (default: linux-x86_64,
#                              the only arch the standalone pipeline
#                              publishes for this package)
#   TAP_RELEASE_BASE           Tap release base override (default: the
#                              per-package brave-sync-server-latest rolling
#                              release)
# Redis runs in this container on loopback 127.0.0.1:6379. Upstream
# go-sync parses REDIS_URL as a comma-separated host:port address list and
# sends no AUTH password, so the client cannot use a Redis password; keep
# Redis loopback-only with protected-mode on. DynamoDB Local runs in this
# container (pinned AWS tarball checksum-verified below and launched under
# Java 21 from the core setup_java helper) with the upstream table schema
# from the tap keg (schema/dynamodb/table.json: ClientID/ID keys,
# ClientIDDataTypeMtimeIndex GSI and ExpirationTime TTL). Upstream
# DynamoDB Local has no bind-address flag and listens on all container
# interfaces on port 8000; firewall it at the container/host edge or point
# the env file AWS_* settings at a real AWS DynamoDB table. The env file
# and the generated DynamoDB Local credentials are written once mode 0600
# and never regenerated over an existing env file.
BRAVE_SYNC_SERVER_VERSION="${BRAVE_SYNC_SERVER_VERSION:-0.1.21.20261106223504-git76745a6}"
BRAVE_SYNC_SERVER_HOST="${BRAVE_SYNC_SERVER_HOST:-${var_brave_sync_server_host:-127.0.0.1}}"
BRAVE_SYNC_SERVER_PORT="${BRAVE_SYNC_SERVER_PORT:-${var_brave_sync_server_port:-18110}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"

readonly BRAVE_SYNC_SERVER_STATE_DIR="/opt/brave-sync-server"
readonly BRAVE_SYNC_SERVER_ENV_FILE="${BRAVE_SYNC_SERVER_STATE_DIR}/brave-sync-server.env"
readonly BRAVE_SYNC_SERVER_CREDS_FILE="/root/brave-sync-server-credentials.txt"
readonly BRAVE_SYNC_SERVER_VAR_DIR="${BRAVE_SYNC_SERVER_STATE_DIR}/var"
readonly BRAVE_SYNC_SERVER_SAMPLE_ENV="${BRAVE_SYNC_SERVER_STATE_DIR}/current/share/brave-sync-server/brave-sync-server.env.example"
readonly BRAVE_SYNC_SERVER_TABLE_SCHEMA="${BRAVE_SYNC_SERVER_STATE_DIR}/current/share/brave-sync-server/table.json"
readonly BRAVE_SYNC_SERVER_BIN="${BRAVE_SYNC_SERVER_STATE_DIR}/current/bin/brave-sync-server"
readonly BRAVE_SYNC_SERVER_BIN_LINK="/usr/local/bin/brave-sync-server"
readonly BRAVE_SYNC_SERVER_USER="brave-sync"
readonly BRAVE_SYNC_SERVER_SERVICE="brave-sync-server"
readonly BRAVE_SYNC_SERVER_HEALTH_PATH="/health-check"
readonly BRAVE_SYNC_SERVER_DDB_DIR="${BRAVE_SYNC_SERVER_STATE_DIR}/dynamodb"
readonly BRAVE_SYNC_SERVER_DDB_TARBALL_URL="https://d1ni2b6xgvw0s0.cloudfront.net/v2.x/dynamodb_local_latest.tar.gz"
readonly BRAVE_SYNC_SERVER_DDB_TARBALL_SHA256="7a94eb65f81aee270738751a4e5e3e6a7ad02a5d25194f55b83e08ec2ba6342b"
readonly BRAVE_SYNC_SERVER_DDB_JAR="DynamoDBLocal.jar"
readonly BRAVE_SYNC_SERVER_DDB_PORT="8000"
readonly BRAVE_SYNC_SERVER_REDIS_PORT="6379"
readonly BRAVE_SYNC_SERVER_REDIS_CONF="/etc/redis/redis.conf"
readonly BRAVE_SYNC_SERVER_TABLE_NAME="client-entity-dev"
readonly BRAVE_SYNC_SERVER_TAP_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/brave-sync-server-latest"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Anything else (host names, paths, whitespace, IPv6
# literals) never reaches the env file.
brave_sync_server_host_valid() {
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

brave_sync_server_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  return 0
}

brave_sync_server_version_valid() {
  local version="$1"
  if [[ "$version" == "latest" ]]; then
    return 1
  fi
  if [[ ! "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$version" == *".."* ]]; then
    return 1
  fi
  return 0
}

if ! brave_sync_server_port_valid "$BRAVE_SYNC_SERVER_PORT"; then
  msg_error "Invalid BRAVE_SYNC_SERVER_PORT value: $BRAVE_SYNC_SERVER_PORT (expected 1-65535)"
  exit 1
fi
if ! brave_sync_server_host_valid "$BRAVE_SYNC_SERVER_HOST"; then
  msg_error "Invalid BRAVE_SYNC_SERVER_HOST value: $BRAVE_SYNC_SERVER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! brave_sync_server_version_valid "$BRAVE_SYNC_SERVER_VERSION"; then
  msg_error "Invalid BRAVE_SYNC_SERVER_VERSION value: $BRAVE_SYNC_SERVER_VERSION (expected an exact version such as 0.1.21.20261106223504-git76745a6; latest is not supported because the tap manifest is releases-shaped)"
  exit 1
fi

# Read one fixed KEY from the per-service env file without printing
# secrets to the terminal.
brave_sync_server_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BRAVE_SYNC_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

brave_sync_server_env_host() {
  local host=""
  if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
    host="$(brave_sync_server_env_value BRAVE_SYNC_SERVER_HOST)"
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

brave_sync_server_env_port() {
  local port=""
  if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
    port="$(brave_sync_server_env_value BRAVE_SYNC_SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18110"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18110"
  fi
  printf '%s\n' "$port"
}

brave_sync_server_probe_host() {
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

# Replace or append KEY=VALUE in the env file (values passed here are
# validated host/port/hex/fixed defaults, never operator free text).
brave_sync_server_set_env() {
  local key="$1" value="$2"
  if grep -q "^${key}=" "$BRAVE_SYNC_SERVER_ENV_FILE"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$BRAVE_SYNC_SERVER_ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$value" >>"$BRAVE_SYNC_SERVER_ENV_FILE"
  fi
}

# Create the editable env file only when absent: seed from the packaged tap
# sample when present (falling back to a builtin template), substitute the
# validated bind host/port, datastore defaults and generated DynamoDB Local
# credentials, and enforce mode 0600. An existing env file is preserved
# byte-for-byte so operator edits and secrets survive reinstalls.
brave_sync_server_seed_env() {
  local env_file="$BRAVE_SYNC_SERVER_ENV_FILE"
  local sample="$BRAVE_SYNC_SERVER_SAMPLE_ENV"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file" 2>/dev/null || true
    return 0
  fi
  mkdir -p "$(dirname "$env_file")"
  (
    umask 077
    if [[ -s "$sample" ]]; then
      cp -- "$sample" "$env_file"
      brave_sync_server_set_env ENV "local"
      brave_sync_server_set_env BRAVE_SYNC_SERVER_HOST "$BRAVE_SYNC_SERVER_HOST"
      brave_sync_server_set_env BRAVE_SYNC_SERVER_PORT "$BRAVE_SYNC_SERVER_PORT"
      brave_sync_server_set_env REDIS_URL "127.0.0.1:${BRAVE_SYNC_SERVER_REDIS_PORT}"
      brave_sync_server_set_env AWS_REGION "us-west-2"
      brave_sync_server_set_env AWS_ENDPOINT "http://127.0.0.1:${BRAVE_SYNC_SERVER_DDB_PORT}"
      brave_sync_server_set_env AWS_ACCESS_KEY_ID "$brave_sync_server_access_key"
      brave_sync_server_set_env AWS_SECRET_ACCESS_KEY "$brave_sync_server_secret_key"
      brave_sync_server_set_env TABLE_NAME "$BRAVE_SYNC_SERVER_TABLE_NAME"
    else
      {
        printf '# Brave Sync Server service environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Apply edits with: systemctl restart %s\n' "$BRAVE_SYNC_SERVER_SERVICE"
        printf 'ENV=local\n'
        printf 'BRAVE_SYNC_SERVER_HOST=%s\n' "$BRAVE_SYNC_SERVER_HOST"
        printf 'BRAVE_SYNC_SERVER_PORT=%s\n' "$BRAVE_SYNC_SERVER_PORT"
        printf 'REDIS_URL=127.0.0.1:%s\n' "$BRAVE_SYNC_SERVER_REDIS_PORT"
        printf 'AWS_REGION=us-west-2\n'
        printf 'AWS_ENDPOINT=http://127.0.0.1:%s\n' "$BRAVE_SYNC_SERVER_DDB_PORT"
        printf 'AWS_ACCESS_KEY_ID=%s\n' "$brave_sync_server_access_key"
        printf 'AWS_SECRET_ACCESS_KEY=%s\n' "$brave_sync_server_secret_key"
        printf 'TABLE_NAME=%s\n' "$BRAVE_SYNC_SERVER_TABLE_NAME"
      } >"$env_file"
    fi
  )
  chmod 600 "$env_file"
}

# Force the Debian redis-server config to loopback 127.0.0.1:6379 with
# protected-mode on and no requirepass: upstream go-sync parses REDIS_URL
# as a comma-separated host:port list and its Redis client sends no AUTH,
# so a password would break sync operations.
brave_sync_server_configure_redis() {
  local conf="$BRAVE_SYNC_SERVER_REDIS_CONF"
  if [[ ! -s "$conf" ]]; then
    return 1
  fi
  sed -i \
    -e '/^[[:space:]]*bind[[:space:]]/d' \
    -e '/^[[:space:]]*port[[:space:]]/d' \
    -e '/^[[:space:]]*protected-mode[[:space:]]/d' \
    -e '/^[[:space:]]*requirepass[[:space:]]/d' \
    "$conf"
  {
    printf 'bind 127.0.0.1\n'
    printf 'port %s\n' "$BRAVE_SYNC_SERVER_REDIS_PORT"
    printf 'protected-mode yes\n'
  } >>"$conf"
  chown redis:redis "$conf" 2>/dev/null || true
  chmod 640 "$conf"
}

# Run an aws dynamodb subcommand with the env file's AWS endpoint/region
# and generated DynamoDB Local credentials, never printing secrets.
brave_sync_server_aws() {
  (
    set -a
    # shellcheck source=/dev/null
    source "$BRAVE_SYNC_SERVER_ENV_FILE"
    set +a
    export AWS_PAGER=""
    aws dynamodb "$@" --endpoint-url "$AWS_ENDPOINT" --region "$AWS_REGION"
  )
}

# Bounded HTTP readiness checks. DynamoDB Local answers HTTP (even a 400/404
# proves Jetty is listening); the go-sync server answers GET /health-check
# with HTTP 200 while serving. Both probes are restricted to the http
# protocol and bounded per request.
brave_sync_server_wait_for_dynamodb() {
  local deadline=$((SECONDS + 120)) code
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${BRAVE_SYNC_SERVER_DDB_PORT}/" 2>/dev/null || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

brave_sync_server_wait_for_health() {
  local probe_host port deadline code probe_url
  probe_host="$(brave_sync_server_probe_host "$(brave_sync_server_env_host)")"
  port="$(brave_sync_server_env_port)"
  probe_url="http://${probe_host}:${port}${BRAVE_SYNC_SERVER_HEALTH_PATH}"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  awscli \
  ca-certificates \
  curl \
  gnupg \
  jq \
  openssl \
  redis-server \
  zstd
for required_cmd in aws curl jq openssl redis-server zstd; do
  if ! command -v "$required_cmd" >/dev/null 2>&1; then
    msg_error "${required_cmd} not found on PATH after apt install; refusing to continue."
    exit 1
  fi
done
msg_ok "Installed Dependencies"

msg_info "Installing Java 21 (Temurin via core setup_java)"
JAVA_VERSION="21" setup_java
if ! command -v java >/dev/null 2>&1; then
  msg_error "java not found on PATH after setup_java; DynamoDB Local cannot run."
  exit 1
fi
JAVA_BIN="$(command -v java)"
msg_ok "Installed Java 21 (${JAVA_BIN})"

msg_info "Configuring loopback Redis"
if ! brave_sync_server_configure_redis; then
  msg_error "Redis config ${BRAVE_SYNC_SERVER_REDIS_CONF} not found; refusing to guess its layout."
  exit 1
fi
systemctl enable -q redis-server
systemctl restart redis-server
msg_ok "Configured Redis on 127.0.0.1:${BRAVE_SYNC_SERVER_REDIS_PORT} (no AUTH, loopback protected-mode)"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (brave-sync-server-latest / brave-sync-server-<version>,
# never the repository-wide latest), so point tap-pkg at the per-package
# tag unless the operator preset TAP_RELEASE_BASE. Until the release is
# published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="$BRAVE_SYNC_SERVER_TAP_BASE"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Brave Sync Server from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's latest resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest, so resolving
# latest finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install brave-sync-server "$BRAVE_SYNC_SERVER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of brave-sync-server failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=brave-sync-server); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x "$BRAVE_SYNC_SERVER_BIN" ]]; then
  msg_error "Tap package activated but ${BRAVE_SYNC_SERVER_BIN} is missing or not executable."
  exit 1
fi
if [[ ! -s "$BRAVE_SYNC_SERVER_TABLE_SCHEMA" ]]; then
  msg_error "Tap package did not stage the DynamoDB table schema at ${BRAVE_SYNC_SERVER_TABLE_SCHEMA}; refusing to provision without the pinned upstream schema."
  exit 1
fi
ln -sf "$BRAVE_SYNC_SERVER_BIN" "$BRAVE_SYNC_SERVER_BIN_LINK"
msg_ok "Installed Brave Sync Server from the tap ($(brave-sync-server --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating service user and directories"
if ! id "$BRAVE_SYNC_SERVER_USER" >/dev/null 2>&1; then
  $STD useradd --system --home-dir "$BRAVE_SYNC_SERVER_STATE_DIR" --shell /usr/sbin/nologin --no-create-home "$BRAVE_SYNC_SERVER_USER"
fi
mkdir -p "$BRAVE_SYNC_SERVER_VAR_DIR" "$BRAVE_SYNC_SERVER_DDB_DIR/data"
chown "$BRAVE_SYNC_SERVER_USER:$BRAVE_SYNC_SERVER_USER" "$BRAVE_SYNC_SERVER_VAR_DIR"
chmod 750 "$BRAVE_SYNC_SERVER_VAR_DIR"
msg_ok "Created service user ${BRAVE_SYNC_SERVER_USER} and directories"

msg_info "Seeding Brave Sync Server service environment"
if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: operator datastore
  # settings and generated DynamoDB Local credentials must persist across
  # reinstalls. The preserved file is used as-is below.
  msg_info "Existing ${BRAVE_SYNC_SERVER_ENV_FILE} preserved; secrets not regenerated"
else
  brave_sync_server_access_key="$(openssl rand -hex 16)"
  brave_sync_server_secret_key="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$BRAVE_SYNC_SERVER_CREDS_FILE"
  )
  brave_sync_server_seed_env
  unset brave_sync_server_access_key brave_sync_server_secret_key
  msg_ok "Seeded ${BRAVE_SYNC_SERVER_ENV_FILE} from the tap sample (mode 0600, secrets never printed)"
fi
chmod 600 "$BRAVE_SYNC_SERVER_ENV_FILE"

# Operator copy of the generated credentials for pubkey-less root access
# inside the container. Values are read back from the env file and written
# without ever being printed to the terminal or journal.
if [[ ! -s "$BRAVE_SYNC_SERVER_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$BRAVE_SYNC_SERVER_CREDS_FILE"
  )
fi
if ! grep -q '^AWS_ACCESS_KEY_ID=' "$BRAVE_SYNC_SERVER_CREDS_FILE" 2>/dev/null; then
  ops_access_key="$(brave_sync_server_env_value AWS_ACCESS_KEY_ID)"
  ops_secret_key="$(brave_sync_server_env_value AWS_SECRET_ACCESS_KEY)"
  (
    umask 077
    {
      printf '# Brave Sync Server operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: the same values live in %s (mode 0600).\n' "$BRAVE_SYNC_SERVER_ENV_FILE"
      printf 'AWS_ACCESS_KEY_ID=%s\n' "$ops_access_key"
      printf 'AWS_SECRET_ACCESS_KEY=%s\n' "$ops_secret_key"
      printf '# These are DynamoDB Local endpoint credentials; replace them in the env file together with AWS_ENDPOINT for a real AWS table.\n'
    } >>"$BRAVE_SYNC_SERVER_CREDS_FILE"
  )
  unset ops_access_key ops_secret_key
fi
chmod 600 "$BRAVE_SYNC_SERVER_CREDS_FILE"

msg_info "Installing DynamoDB Local"
DDB_TMP="$(mktemp -d)"
if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "${DDB_TMP}/dynamodb_local.tar.gz" "$BRAVE_SYNC_SERVER_DDB_TARBALL_URL"; then
  msg_error "Download of DynamoDB Local tarball failed; refusing to install."
  rm -rf "$DDB_TMP"
  exit 1
fi
if ! echo "${BRAVE_SYNC_SERVER_DDB_TARBALL_SHA256}  ${DDB_TMP}/dynamodb_local.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for the DynamoDB Local tarball; refusing to install."
  rm -rf "$DDB_TMP"
  exit 1
fi
if ! $STD tar -xzf "${DDB_TMP}/dynamodb_local.tar.gz" -C "$DDB_TMP"; then
  msg_error "Extraction of the DynamoDB Local tarball failed; refusing to install."
  rm -rf "$DDB_TMP"
  exit 1
fi
mkdir -p "$BRAVE_SYNC_SERVER_DDB_DIR/data"
if ! $STD cp -a "${DDB_TMP}/${BRAVE_SYNC_SERVER_DDB_JAR}" "${BRAVE_SYNC_SERVER_DDB_DIR}/${BRAVE_SYNC_SERVER_DDB_JAR}"; then
  msg_error "Installing DynamoDBLocal.jar failed."
  rm -rf "$DDB_TMP"
  exit 1
fi
if ! $STD cp -a "${DDB_TMP}/DynamoDBLocal_lib" "$BRAVE_SYNC_SERVER_DDB_DIR/"; then
  msg_error "Installing DynamoDBLocal_lib failed."
  rm -rf "$DDB_TMP"
  exit 1
fi
rm -rf "$DDB_TMP"
chown -R "$BRAVE_SYNC_SERVER_USER:$BRAVE_SYNC_SERVER_USER" "${BRAVE_SYNC_SERVER_DDB_DIR}/data"
chmod 750 "${BRAVE_SYNC_SERVER_DDB_DIR}/data"
msg_ok "Installed DynamoDB Local (checksum-verified AWS tarball v2.x, Java 21)"

msg_info "Creating DynamoDB Local Service"
cat <<EOF >/etc/systemd/system/dynamodb-local.service
[Unit]
Description=DynamoDB Local for Brave Sync Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${BRAVE_SYNC_SERVER_USER}
Group=${BRAVE_SYNC_SERVER_USER}
WorkingDirectory=${BRAVE_SYNC_SERVER_DDB_DIR}
# Upstream DynamoDB Local has no bind-address flag: it listens on all
# container interfaces on port ${BRAVE_SYNC_SERVER_DDB_PORT}. Firewall it at
# the container/host edge or point the env file AWS_* settings at real AWS.
ExecStart=${JAVA_BIN} -Djava.library.path=${BRAVE_SYNC_SERVER_DDB_DIR}/DynamoDBLocal_lib -jar ${BRAVE_SYNC_SERVER_DDB_DIR}/${BRAVE_SYNC_SERVER_DDB_JAR} -sharedDb -dbPath ${BRAVE_SYNC_SERVER_DDB_DIR}/data -port ${BRAVE_SYNC_SERVER_DDB_PORT} -disableTelemetry
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now dynamodb-local
msg_info "Waiting for DynamoDB Local to become reachable"
if ! brave_sync_server_wait_for_dynamodb; then
  msg_error "DynamoDB Local did not answer within 120 seconds on 127.0.0.1:${BRAVE_SYNC_SERVER_DDB_PORT}. Check: journalctl -u dynamodb-local"
  exit 1
fi
msg_ok "Created DynamoDB Local Service"

msg_info "Provisioning DynamoDB table ${BRAVE_SYNC_SERVER_TABLE_NAME}"
if ! brave_sync_server_aws describe-table --table-name "$BRAVE_SYNC_SERVER_TABLE_NAME" >/dev/null 2>&1; then
  if ! brave_sync_server_aws create-table --cli-input-json "file://${BRAVE_SYNC_SERVER_TABLE_SCHEMA}" >/dev/null; then
    msg_error "Failed to create DynamoDB table ${BRAVE_SYNC_SERVER_TABLE_NAME} from ${BRAVE_SYNC_SERVER_TABLE_SCHEMA}. Check: journalctl -u dynamodb-local"
    exit 1
  fi
fi
if ! brave_sync_server_aws update-time-to-live --table-name "$BRAVE_SYNC_SERVER_TABLE_NAME" \
  --time-to-live-specification "Enabled=true,AttributeName=ExpirationTime" >/dev/null; then
  msg_error "Failed to enable the ExpirationTime TTL on DynamoDB table ${BRAVE_SYNC_SERVER_TABLE_NAME}."
  exit 1
fi
msg_ok "Provisioned DynamoDB table ${BRAVE_SYNC_SERVER_TABLE_NAME} (ClientIDDataTypeMtimeIndex GSI + ExpirationTime TTL)"

msg_info "Creating Brave Sync Server Service"
cat <<EOF >/etc/systemd/system/brave-sync-server.service
[Unit]
Description=Brave Sync Server v2 (brave/go-sync)
After=network-online.target redis-server.service dynamodb-local.service
Wants=network-online.target
Requires=redis-server.service dynamodb-local.service

[Service]
Type=simple
User=${BRAVE_SYNC_SERVER_USER}
Group=${BRAVE_SYNC_SERVER_USER}
EnvironmentFile=${BRAVE_SYNC_SERVER_ENV_FILE}
Environment=BRAVE_SYNC_SERVER_SKIP_ENV_FILE=1
Environment=BRAVE_SYNC_SERVER_VAR=${BRAVE_SYNC_SERVER_VAR_DIR}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${BRAVE_SYNC_SERVER_BIN_LINK}
WorkingDirectory=${BRAVE_SYNC_SERVER_STATE_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q brave-sync-server
systemctl restart brave-sync-server
msg_ok "Created Brave Sync Server Service"

msg_info "Waiting for Brave Sync Server health probe"
if ! brave_sync_server_wait_for_health; then
  msg_error "Brave Sync Server did not pass the ${BRAVE_SYNC_SERVER_HEALTH_PATH} probe within 180 seconds on $(brave_sync_server_env_host):$(brave_sync_server_env_port). Check: journalctl -u brave-sync-server dynamodb-local redis-server"
  exit 1
fi
msg_ok "Brave Sync Server health probe passed"

motd_ssh
customize
cleanup_lxc

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Brave Sync Server v2 endpoint (plain HTTP on the container address; the server has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18110/v2${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18110 by default (the tap formula launcher default; upstream hardcodes :8295 on all interfaces). For LAN or public use set BRAVE_SYNC_SERVER_HOST and BRAVE_SYNC_SERVER_PORT in /opt/brave-sync-server/brave-sync-server.env (preset var_brave_sync_server_host / var_brave_sync_server_port before creating the container), put your own TLS reverse proxy on your hostname in front of the bind, point Brave clients at https://<your-hostname>/v2, and restart: systemctl restart brave-sync-server. Do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Datastores bundled in this container: Redis on loopback 127.0.0.1:6379 (no AUTH password: upstream go-sync parses REDIS_URL as a host:port address list and sends no AUTH, so keep Redis loopback-only) and DynamoDB Local at 127.0.0.1:8000 (table client-entity-dev created from the pinned table.json schema with ClientIDDataTypeMtimeIndex GSI and ExpirationTime TTL; data under /opt/brave-sync-server/dynamodb/data). Upstream DynamoDB Local has no bind-address flag and listens on all container interfaces on port 8000: firewall it at the container/host edge or point AWS_ENDPOINT and AWS_* at a real AWS DynamoDB table instead. Both datastore units are required by brave-sync-server.service.${CL}"
echo -e "${INFO}${YW} Configuration and secrets: /opt/brave-sync-server/brave-sync-server.env (mode 0600) holds the bind host/port and datastore settings; generated DynamoDB Local access/secret keys are in that file and an operator copy at /root/brave-sync-server-credentials.txt (mode 0600, root only), and the installer never prints them. Existing env files are preserved and secrets are never regenerated over them across reinstalls or updates. Back up the env file and /opt/brave-sync-server/dynamodb/data together.${CL}"
echo -e "${INFO}${YW} First run: there are no default application credentials and no admin account. Brave Sync authentication is client-side: the browser generates an ed25519 key pair and signs short-lived access tokens that the server verifies (optional BLOCKED_CLIENT_IDS in the env file). The upstream server exposes POST /v2/command/, GET /health-check and GET /metrics, with no web UI; keep /metrics and the optional PPROF_ENABLED :6061 listener off public exposure.${CL}"
echo -e "${INFO}${YW} Updates: /usr/bin/update runs tap_pkg_update with the exact pinned version 0.1.21.20261106223504-git76745a6 (the per-package brave-sync-server-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; bump the pin with the installer), relinks the launcher, restarts the service and gates on the bounded /health-check probe, rolling back to the previous version when restart or probe fails. The env file, DynamoDB data and Redis data live outside the versioned tap keg so updates never orphan them.${CL}"
echo -e "${INFO}${YW} Licence: MPL-2.0 (upstream brave/go-sync); the packaged build is pinned to upstream master commit 76745a639255 and patches the hardcoded :8295 listener line to honor GOSYNC_LISTEN_ADDR.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback brave-sync-server && systemctl restart brave-sync-server${CL}"

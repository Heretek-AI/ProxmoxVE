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
#   BRAVE_SYNC_SERVER_VERSION  Upstream brave/go-sync ref to build:
#                              "latest" (default: the pinned master
#                              commit below, because upstream tags are
#                              stale), a full commit SHA, or a vX.Y.Z
#                              release tag.
#   BRAVE_SYNC_SERVER_HOST     Listen address written to the env file
#                              (default: var_brave_sync_server_host from
#                              the ct script, else 127.0.0.1. Set 0.0.0.0
#                              or a LAN address only behind a TLS reverse
#                              proxy: the server speaks plain HTTP.)
#   BRAVE_SYNC_SERVER_PORT     Listen port (default:
#                              var_brave_sync_server_port from the ct
#                              script, else 18110; upstream hardcodes
#                              :8295 on all interfaces)
#   BRAVE_SYNC_SERVER_GO_VERSION  Go toolchain version for the native
#                              build (default: the `go` directive in the
#                              upstream go.mod, via core setup_go)
#
# Brave Sync Server is built natively inside this container from the
# official brave/go-sync source archive (GitHub archive of the pinned
# commit). Upstream publishes no binary release assets, so the Go
# toolchain from core setup_go compiles it in place; the resulting
# binary is staged under /opt/brave-sync-server/versions/<ref>/ with a
# `current` symlink, and /usr/local/bin/brave-sync-server-update
# rebuilds and swaps newer refs the same way (with rollback).
#
# Redis runs in this container on loopback 127.0.0.1:6379. Upstream
# go-sync parses REDIS_URL as a comma-separated host:port address list
# and sends no AUTH password, so the client cannot use a Redis password;
# keep Redis loopback-only with protected-mode on. DynamoDB Local runs
# in this container (pinned AWS tarball checksum-verified below and
# launched under Java 21 from the core setup_java helper) with the
# upstream table schema (ClientID/ID keys, ClientIDDataTypeMtimeIndex
# GSI and ExpirationTime TTL) created below from an inline schema.
# Upstream DynamoDB Local has no bind-address flag and listens on all
# container interfaces on port 8000; firewall it at the container/host
# edge or point the env file AWS_* settings at a real AWS DynamoDB
# table. The env file and the generated DynamoDB Local credentials are
# written once mode 0600 and never regenerated over an existing env file.
BRAVE_SYNC_SERVER_VERSION="${BRAVE_SYNC_SERVER_VERSION:-latest}"
BRAVE_SYNC_SERVER_HOST="${BRAVE_SYNC_SERVER_HOST:-${var_brave_sync_server_host:-127.0.0.1}}"
BRAVE_SYNC_SERVER_PORT="${BRAVE_SYNC_SERVER_PORT:-${var_brave_sync_server_port:-18110}}"
BRAVE_SYNC_SERVER_GO_VERSION="${BRAVE_SYNC_SERVER_GO_VERSION:-}"

readonly BRAVE_SYNC_SERVER_PINNED_REF="76745a639255"
readonly BRAVE_SYNC_SERVER_REPO="brave/go-sync"
readonly BRAVE_SYNC_SERVER_STATE_DIR="/opt/brave-sync-server"
readonly BRAVE_SYNC_SERVER_ENV_FILE="${BRAVE_SYNC_SERVER_STATE_DIR}/brave-sync-server.env"
readonly BRAVE_SYNC_SERVER_CREDS_FILE="/root/brave-sync-server-credentials.txt"
readonly BRAVE_SYNC_SERVER_VAR_DIR="${BRAVE_SYNC_SERVER_STATE_DIR}/var"
readonly BRAVE_SYNC_SERVER_VERSIONS_DIR="${BRAVE_SYNC_SERVER_STATE_DIR}/versions"
readonly BRAVE_SYNC_SERVER_CURRENT_LINK="${BRAVE_SYNC_SERVER_STATE_DIR}/current"
readonly BRAVE_SYNC_SERVER_BIN_LINK="/usr/local/bin/brave-sync-server"
readonly BRAVE_SYNC_SERVER_UPDATE_BIN="/usr/local/bin/brave-sync-server-update"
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
readonly EMPTY_STR=""
readonly BRAVE_SYNC_SERVER_PROBE_SCHEME="http"
readonly BRAVE_SYNC_SERVER_LOOPBACK="127.0.0.1"
readonly BRAVE_SYNC_SERVER_DEFAULT_PORT="18110"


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
  if [[ -z "$port" ]]; then
    return 1
  fi
  case "$port" in
  *[!0-9]*)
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
    return 0
  fi
  if [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    return 0
  fi
  if [[ "$version" =~ ^[0-9a-f]{7,40}$ ]]; then
    return 0
  fi
  return 1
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
  msg_error "Invalid BRAVE_SYNC_SERVER_VERSION value: $BRAVE_SYNC_SERVER_VERSION (expected latest, a full commit SHA such as 76745a639255, or a vX.Y.Z tag)"
  exit 1
fi

# Read one fixed KEY from the per-service env file without printing
# secrets to the terminal.
brave_sync_server_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BRAVE_SYNC_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

brave_sync_server_env_host() {
  local host="$EMPTY_STR"
  if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
    host="$(brave_sync_server_env_value BRAVE_SYNC_SERVER_HOST)"
  fi
  case "$host" in
  *[!A-Za-z0-9.:-]*) host="$BRAVE_SYNC_SERVER_LOOPBACK" ;;
  *)
    if [[ -z "$host" ]]; then
      host="$BRAVE_SYNC_SERVER_LOOPBACK"
    fi
    ;;
  esac
  printf '%s\n' "$host"
}

brave_sync_server_env_port() {
  local port="$EMPTY_STR"
  if [[ -s "$BRAVE_SYNC_SERVER_ENV_FILE" ]]; then
    port="$(brave_sync_server_env_value BRAVE_SYNC_SERVER_PORT)"
  fi
  case "$port" in
  *[!0-9]*) port="$BRAVE_SYNC_SERVER_DEFAULT_PORT" ;;
  *)
    {
      # All-digit port passes through; the range check below applies.
      :
    }
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="$BRAVE_SYNC_SERVER_DEFAULT_PORT"
  fi
  if ((port < 1 || port > 65535)); then
    port="$BRAVE_SYNC_SERVER_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

brave_sync_server_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$BRAVE_SYNC_SERVER_LOOPBACK"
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

# Create the editable env file only when absent from a builtin template:
# substitute the validated bind host/port, datastore defaults and
# generated DynamoDB Local credentials, and enforce mode 0600. An
# existing env file is preserved byte-for-byte so operator edits and
# secrets survive reinstalls.
brave_sync_server_seed_env() {
  local env_file="$BRAVE_SYNC_SERVER_ENV_FILE"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file" 2>/dev/null || true
    return 0
  fi
  mkdir -p "$(dirname "$env_file")"
  (
    umask 077
    {
      printf '# Brave Sync Server service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart %s\n' "$BRAVE_SYNC_SERVER_SERVICE"
      printf 'ENV=local\n'
      printf 'BRAVE_SYNC_SERVER_HOST=%s\n' "$BRAVE_SYNC_SERVER_HOST"
      printf 'BRAVE_SYNC_SERVER_PORT=%s\n' "$BRAVE_SYNC_SERVER_PORT"
      printf 'REDIS_URL=127.0.0.1:%s\n' "$BRAVE_SYNC_SERVER_REDIS_PORT"
      printf 'AWS_REGION=us-west-2\n'
      printf 'AWS_ENDPOINT=%s://%s:%s\n' "$BRAVE_SYNC_SERVER_PROBE_SCHEME" "$BRAVE_SYNC_SERVER_LOOPBACK" "$BRAVE_SYNC_SERVER_DDB_PORT"
      printf 'AWS_ACCESS_KEY_ID=%s\n' "$brave_sync_server_access_key"
      printf 'AWS_SECRET_ACCESS_KEY=%s\n' "$brave_sync_server_secret_key"
      printf 'TABLE_NAME=%s\n' "$BRAVE_SYNC_SERVER_TABLE_NAME"
    } >"$env_file"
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
    export AWS_PAGER="$EMPTY_STR"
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
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "${BRAVE_SYNC_SERVER_PROBE_SCHEME}://${BRAVE_SYNC_SERVER_LOOPBACK}:${BRAVE_SYNC_SERVER_DDB_PORT}/" 2>/dev/null || true)"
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
  probe_url="${BRAVE_SYNC_SERVER_PROBE_SCHEME}://${probe_host}:${port}${BRAVE_SYNC_SERVER_HEALTH_PATH}"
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
  build-essential \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  python3 \
  redis-server
for required_cmd in aws curl git jq openssl python3 redis-server; do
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

msg_info "Creating service user and directories"
if ! id "$BRAVE_SYNC_SERVER_USER" >/dev/null 2>&1; then
  $STD useradd --system --home-dir "$BRAVE_SYNC_SERVER_STATE_DIR" --shell /usr/sbin/nologin --no-create-home "$BRAVE_SYNC_SERVER_USER"
fi
mkdir -p "$BRAVE_SYNC_SERVER_VAR_DIR" "$BRAVE_SYNC_SERVER_DDB_DIR/data" "$BRAVE_SYNC_SERVER_VERSIONS_DIR"
chown "$BRAVE_SYNC_SERVER_USER:$BRAVE_SYNC_SERVER_USER" "$BRAVE_SYNC_SERVER_VAR_DIR"
chmod 750 "$BRAVE_SYNC_SERVER_VAR_DIR"
msg_ok "Created service user ${BRAVE_SYNC_SERVER_USER} and directories"

# Resolve the requested ref. "latest" means the pinned upstream master
# commit recorded in BRAVE_SYNC_SERVER_PINNED_REF: upstream brave/go-sync
# publishes no binary release assets and its newest tag is years old, so
# the reproducible in-place build always starts from that exact commit.
brave_sync_ref="$BRAVE_SYNC_SERVER_VERSION"
if [[ "$brave_sync_ref" == "latest" ]]; then
  brave_sync_ref="$BRAVE_SYNC_SERVER_PINNED_REF"
fi
readonly BRAVE_SYNC_SERVER_REF="$brave_sync_ref"
readonly BRAVE_SYNC_SERVER_RELEASE_DIR="${BRAVE_SYNC_SERVER_VERSIONS_DIR}/${BRAVE_SYNC_SERVER_REF}"
readonly BRAVE_SYNC_SERVER_STAGING_DIR="${BRAVE_SYNC_SERVER_RELEASE_DIR}.staging"
readonly BRAVE_SYNC_SERVER_ARCHIVE_URL="https://github.com/${BRAVE_SYNC_SERVER_REPO}/archive/${BRAVE_SYNC_SERVER_REF}.tar.gz"

msg_info "Downloading Brave Sync Server source (${BRAVE_SYNC_SERVER_ARCHIVE_URL})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 -o "${BUILD_TMP}/src.tar.gz" "$BRAVE_SYNC_SERVER_ARCHIVE_URL"; then
  msg_error "Download of ${BRAVE_SYNC_SERVER_ARCHIVE_URL} failed; refusing to install."
  exit 1
fi
SRC_DIR="${BUILD_TMP}/src"
mkdir -p "$SRC_DIR"
if ! $STD tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "$SRC_DIR"; then
  msg_error "Extraction of the Brave Sync Server source archive failed; refusing to install."
  exit 1
fi
if [[ ! -f "${SRC_DIR}/go.mod" ]]; then
  msg_error "Upstream go.mod missing at ${SRC_DIR}/go.mod; refusing to build."
  exit 1
fi

# Install the Go toolchain matching the upstream go.mod `go` directive
# (core setup_go), unless the operator pinned BRAVE_SYNC_SERVER_GO_VERSION.
msg_info "Installing Go toolchain (core setup_go)"
brave_sync_go_version="$BRAVE_SYNC_SERVER_GO_VERSION"
if [[ -z "$brave_sync_go_version" ]]; then
  brave_sync_go_version="$(grep -m1 '^go ' "${SRC_DIR}/go.mod" | awk '{print $2}')"
fi
if [[ ! "$brave_sync_go_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  msg_error "Invalid Go version (go.mod directive or BRAVE_SYNC_SERVER_GO_VERSION): ${brave_sync_go_version:-missing}"
  exit 1
fi
GO_VERSION="$brave_sync_go_version" setup_go
if ! command -v go >/dev/null 2>&1; then
  msg_error "go not found on PATH after setup_go; cannot build Brave Sync Server."
  exit 1
fi
msg_ok "Installed Go ${brave_sync_go_version} ($(go version | awk '{print $3}'))"

# Patch the hardcoded :8295 listener to honor GOSYNC_LISTEN_ADDR (set by
# the launcher from BRAVE_SYNC_SERVER_HOST/PORT in the env file). Fail
# closed when no listener literal is found: a binary that ignores the
# configured bind must never be activated.
brave_sync_server_apply_listen_patch() {
  local src_dir="$1"
  python3 - "$src_dir" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
patched = []
for path in sorted(root.rglob("*.go")):
    if path.name.endswith("_test.go") or "vendor" in path.parts:
        continue
    text = path.read_text(encoding="utf-8", errors="ignore")
    if "8295" not in text:
        continue
    changed = False
    for literal in ('":8295"', "`:8295`"):
        if literal in text:
            text = text.replace(literal, "listenAddr()")
            changed = True
    if not changed:
        continue
    if '"os"' not in text:
        if "\nimport (" in text:
            text = text.replace("\nimport (\n", '\nimport (\n\t"os"\n', 1)
        else:
            match = re.search(r'^import\s+"([^"]+)"', text, re.M)
            if not match:
                pkg = re.search(r"^package \w+", text, re.M)
                if not pkg:
                    sys.stderr.write("cannot add os import to %s\n" % path)
                    sys.exit(1)
                text = text[: pkg.end()] + '\n\nimport "os"\n' + text[pkg.end() :]
                match = None
            if match:
                text = (
                    text[: match.start()]
                    + 'import (\n\t"os"\n\t"'
                    + match.group(1)
                    + '"\n)'
                    + text[match.end() :]
                )
    if "func listenAddr()" not in text:
        text += (
            "\nfunc listenAddr() string {\n"
            '\tif addr := os.Getenv("GOSYNC_LISTEN_ADDR"); len(addr) > 0 {\n'
            "\t\treturn addr\n"
            "\t}\n"
            '\treturn ":8295"\n'
            "}\n"
        )
    path.write_text(text, encoding="utf-8")
    patched.append(str(path))
if not patched:
    sys.stderr.write("no hardcoded :8295 listener literal found under %s\n" % root)
    sys.exit(1)
PY
}

# Locate the main package the same way the updater does: prefer the file
# already carrying ListenAndServe(listenAddr()) after patching, else the
# first directory holding a patched :8295 literal, else the repo root.
brave_sync_server_find_main_dir() {
  local src_dir="$1"
  python3 - "$src_dir" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
candidates = []
for path in sorted(root.rglob("*.go")):
    if path.name.endswith("_test.go") or "vendor" in path.parts:
        continue
    text = path.read_text(encoding="utf-8", errors="ignore")
    if "8295" not in text:
        continue
    priority = 0 if "ListenAndServe(listenAddr())" in text else 1
    candidates.append((priority, str(path.parent)))
if candidates:
    candidates.sort()
    print(candidates[0][1])
else:
    print(str(root))
PY
}

msg_info "Patching the hardcoded :8295 listener in the upstream source"
if ! brave_sync_server_apply_listen_patch "$SRC_DIR"; then
  msg_error "Could not patch the hardcoded :8295 listener in the upstream source; refusing to build a binary that ignores BRAVE_SYNC_SERVER_HOST/PORT."
  exit 1
fi
brave_sync_main_dir="$(brave_sync_server_find_main_dir "$SRC_DIR")"
case "$brave_sync_main_dir" in
"${SRC_DIR}"*) ;;
*)
  msg_error "Located main package directory ${brave_sync_main_dir:-unknown} is outside the extracted source tree; refusing to build."
  exit 1
  ;;
esac
msg_ok "Patched listener (GOSYNC_LISTEN_ADDR); main package at ${brave_sync_main_dir#"$SRC_DIR"/}"

msg_info "Building Brave Sync Server natively"
rm -rf "$BRAVE_SYNC_SERVER_STAGING_DIR"
mkdir -p "${BRAVE_SYNC_SERVER_STAGING_DIR}/bin"
(
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  export CGO_ENABLED=0
  cd "$SRC_DIR" || exit 1
  go mod download || exit 1
  cd "$brave_sync_main_dir" || exit 1
  go build -trimpath -ldflags "-s -w" -o "${BRAVE_SYNC_SERVER_STAGING_DIR}/bin/brave-sync-server" .
) || {
  msg_error "Native go build of ${BRAVE_SYNC_SERVER_REPO}@${BRAVE_SYNC_SERVER_REF} failed; no version was activated."
  exit 1
}
if [[ ! -x "${BRAVE_SYNC_SERVER_STAGING_DIR}/bin/brave-sync-server" ]]; then
  msg_error "go build produced no executable at ${BRAVE_SYNC_SERVER_STAGING_DIR}/bin/brave-sync-server."
  exit 1
fi
chmod 0755 "${BRAVE_SYNC_SERVER_STAGING_DIR}/bin/brave-sync-server"
printf '%s\n' "$BRAVE_SYNC_SERVER_REF" >"${BRAVE_SYNC_SERVER_STAGING_DIR}/VERSION"
if [[ -s "${SRC_DIR}/LICENSE" ]]; then
  cp -a "${SRC_DIR}/LICENSE" "${BRAVE_SYNC_SERVER_STAGING_DIR}/LICENSE"
fi
msg_ok "Built Brave Sync Server ${BRAVE_SYNC_SERVER_REF} natively"

# Stage the DynamoDB table schema used for provisioning below. Upstream
# go-sync ships schema/dynamodb/table.json in the repo; when the archive
# carries it, use it verbatim, otherwise fall back to the inline schema
# (ClientID/ID keys, ClientIDDataTypeMtimeIndex GSI; TTL is enabled
# separately via aws dynamodb update-time-to-live).
BRAVE_SYNC_TABLE_SCHEMA_FILE="${BUILD_TMP}/table.json"
if [[ -s "${SRC_DIR}/schema/dynamodb/table.json" ]]; then
  cp -a "${SRC_DIR}/schema/dynamodb/table.json" "$BRAVE_SYNC_TABLE_SCHEMA_FILE"
else
  cat >"$BRAVE_SYNC_TABLE_SCHEMA_FILE" <<'TABLEJSON'
{
  "TableName": "client-entity-dev",
  "KeySchema": [
    {"AttributeName": "ClientID", "KeyType": "HASH"},
    {"AttributeName": "ID", "KeyType": "RANGE"}
  ],
  "AttributeDefinitions": [
    {"AttributeName": "ClientID", "AttributeType": "S"},
    {"AttributeName": "ID", "AttributeType": "S"},
    {"AttributeName": "DataType", "AttributeType": "S"},
    {"AttributeName": "Mtime", "AttributeType": "N"}
  ],
  "BillingMode": "PAY_PER_REQUEST",
  "GlobalSecondaryIndexes": [
    {
      "IndexName": "ClientIDDataTypeMtimeIndex",
      "KeySchema": [
        {"AttributeName": "ClientID", "KeyType": "HASH"},
        {"AttributeName": "Mtime", "KeyType": "RANGE"}
      ],
      "Projection": {"ProjectionType": "ALL"}
    }
  ]
}
TABLEJSON
fi

# Write the launcher (sets GOSYNC_LISTEN_ADDR from the env-file bind and
# answers --version) and the release-info pins into the staged release,
# then swap it into versions/<ref>/ and flip `current` atomically. The
# previous release stays on disk for rollback; the env file, DynamoDB
# data and Redis data live outside the versioned releases.
cat >"${BRAVE_SYNC_SERVER_STAGING_DIR}/brave-sync-server-launcher" <<'LAUNCHER_EOF'
#!/usr/bin/env bash
set -uo pipefail

BRAVE_SYNC_VERSION="__BRAVE_SYNC_REF__"

case "${1:-}" in
--version | -version)
  printf 'brave-sync-server %s (upstream brave/go-sync)\n' "$BRAVE_SYNC_VERSION"
  exit 0
  ;;
*)
  ;;
esac

BRAVE_SYNC_BIN_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
BRAVE_SYNC_HOST="${BRAVE_SYNC_SERVER_HOST:-127.0.0.1}"
BRAVE_SYNC_PORT="${BRAVE_SYNC_SERVER_PORT:-18110}"
export GOSYNC_LISTEN_ADDR="${BRAVE_SYNC_HOST}:${BRAVE_SYNC_PORT}"
exec "${BRAVE_SYNC_BIN_DIR}/bin/brave-sync-server" "$@"
LAUNCHER_EOF
sed -i "s|__BRAVE_SYNC_REF__|${BRAVE_SYNC_SERVER_REF}|g" "${BRAVE_SYNC_SERVER_STAGING_DIR}/brave-sync-server-launcher"
chmod 0755 "${BRAVE_SYNC_SERVER_STAGING_DIR}/brave-sync-server-launcher"
{
  printf '# Brave Sync Server release metadata (no secrets).\n'
  printf 'BRAVE_SYNC_SERVER_COMMIT=%s\n' "$BRAVE_SYNC_SERVER_REF"
  printf 'BRAVE_SYNC_SERVER_VERSION=%s\n' "$BRAVE_SYNC_SERVER_REF"
} >"${BRAVE_SYNC_SERVER_STAGING_DIR}/release-info.env"
rm -rf "$BRAVE_SYNC_SERVER_RELEASE_DIR"
mv -f "$BRAVE_SYNC_SERVER_STAGING_DIR" "$BRAVE_SYNC_SERVER_RELEASE_DIR"
brave_sync_tmp_link="${BRAVE_SYNC_SERVER_CURRENT_LINK}.tmp.$$"
ln -sfn "$BRAVE_SYNC_SERVER_RELEASE_DIR" "$brave_sync_tmp_link"
mv -Tf "$brave_sync_tmp_link" "$BRAVE_SYNC_SERVER_CURRENT_LINK"
ln -sf "${BRAVE_SYNC_SERVER_CURRENT_LINK}/brave-sync-server-launcher" "$BRAVE_SYNC_SERVER_BIN_LINK"
printf 'BRAVE_SYNC_SERVER_COMMIT=%s\nBRAVE_SYNC_SERVER_VERSION=%s\n' "$BRAVE_SYNC_SERVER_REF" "$BRAVE_SYNC_SERVER_REF" >"${BRAVE_SYNC_SERVER_STATE_DIR}/release.env"
chmod 0644 "${BRAVE_SYNC_SERVER_STATE_DIR}/release.env"
rm -rf "$BUILD_TMP"
trap - EXIT
msg_ok "Installed Brave Sync Server ${BRAVE_SYNC_SERVER_REF} (native build, current -> versions/${BRAVE_SYNC_SERVER_REF})"

msg_info "Installing Brave Sync Server updater"
cat >"$BRAVE_SYNC_SERVER_UPDATE_BIN" <<'UPDATER_EOF'
#!/usr/bin/env bash
# Usage: brave-sync-server-update [latest | <commit-sha-or-tag>]
# With no argument (or "latest") the current upstream HEAD commit
# is resolved through the GitHub API; when it matches the recorded
# ref the update is a health check only. An explicit ref builds
# that upstream archive natively (Go toolchain from setup_go).
set -uo pipefail

BRAVE_SYNC_STATE_DIR="/opt/brave-sync-server"
BRAVE_SYNC_ENV_FILE="${BRAVE_SYNC_STATE_DIR}/brave-sync-server.env"
BRAVE_SYNC_RELEASE_ENV="${BRAVE_SYNC_STATE_DIR}/release.env"
BRAVE_SYNC_RELEASES_DIR="${BRAVE_SYNC_STATE_DIR}/versions"
BRAVE_SYNC_CURRENT_LINK="${BRAVE_SYNC_STATE_DIR}/current"
BRAVE_SYNC_BACKUPS_DIR="${BRAVE_SYNC_STATE_DIR}/backups"
BRAVE_SYNC_BIN_LINK="/usr/local/bin/brave-sync-server"
BRAVE_SYNC_SERVICE="brave-sync-server"
BRAVE_SYNC_HEALTH_PATH="/health-check"
BRAVE_SYNC_UPSTREAM_REPO="brave/go-sync"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30)
readonly EMPTY_STR=""
readonly BRAVE_SYNC_LOOPBACK="127.0.0.1"
readonly BRAVE_SYNC_DEFAULT_PORT="18110"
readonly BRAVE_SYNC_PROBE_SCHEME="http"

if [[ -d /usr/local/go/bin ]]; then
  export PATH="/usr/local/go/bin:${PATH}"
fi

exec 9>"/var/lock/brave-sync-server-update.lock"
if ! flock -n 9; then
  echo "ERROR: another brave-sync-server-update is already running" >&2
  exit 1
fi

[[ -f "$BRAVE_SYNC_RELEASE_ENV" && -s "$BRAVE_SYNC_ENV_FILE" && -L "$BRAVE_SYNC_CURRENT_LINK" ]] || {
  echo "ERROR: no Brave Sync Server installation found under ${BRAVE_SYNC_STATE_DIR}; reinstall Brave Sync Server" >&2
  exit 1
}
command -v go >/dev/null 2>&1 || {
  echo "ERROR: go toolchain not found on PATH; reinstall Brave Sync Server so setup_go provides it" >&2
  exit 1
}
command -v python3 >/dev/null 2>&1 || {
  echo "ERROR: python3 not found on PATH; reinstall Brave Sync Server" >&2
  exit 1
}
command -v curl >/dev/null 2>&1 || {
  echo "ERROR: curl not found on PATH; reinstall Brave Sync Server" >&2
  exit 1
}
command -v jq >/dev/null 2>&1 || {
  echo "ERROR: jq not found on PATH; reinstall Brave Sync Server" >&2
  exit 1
}

release_env_value() {
  local file="$1" key="$2" line
  line="$(grep -E "^[[:space:]]*${key}=" "$file" 2>/dev/null | head -n 1)" || line="$EMPTY_STR"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'
}

previous_ref="$(release_env_value "$BRAVE_SYNC_RELEASE_ENV" BRAVE_SYNC_SERVER_COMMIT)"
previous_version="$(release_env_value "$BRAVE_SYNC_RELEASE_ENV" BRAVE_SYNC_SERVER_VERSION)"
previous_release="$(readlink -f "$BRAVE_SYNC_CURRENT_LINK" 2>/dev/null || true)"
[[ -n "$previous_ref" ]] || previous_ref="$previous_version"
[[ "$previous_ref" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$previous_ref" != *".."* ]] || {
  echo "ERROR: cannot read a valid installed ref from ${BRAVE_SYNC_RELEASE_ENV}; refusing to update blind" >&2
  exit 1
}
[[ -n "$previous_release" && -d "$previous_release" ]] || {
  echo "ERROR: current release ${previous_release} does not exist; refusing to update blind" >&2
  exit 1
}
[[ -n "$previous_version" ]] || previous_version="$previous_ref"

env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BRAVE_SYNC_ENV_FILE" 2>/dev/null | tail -n 1
}

env_host() {
  local host
  host="$(env_value BRAVE_SYNC_SERVER_HOST)"
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="$BRAVE_SYNC_LOOPBACK"
    ;;
  *)
    ;;
  esac
  [[ -n "$host" ]] || host="$BRAVE_SYNC_LOOPBACK"
  printf '%s\n' "$host"
}

env_port() {
  local port
  port="$(env_value BRAVE_SYNC_SERVER_PORT)"
  case "$port" in
  *[!0-9]*)
    port="$BRAVE_SYNC_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  [[ -n "$port" ]] || port="$BRAVE_SYNC_DEFAULT_PORT"
  if ((port < 1 || port > 65535)); then
    port="$BRAVE_SYNC_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    host="$BRAVE_SYNC_LOOPBACK"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

wait_for_health() {
  local phost port deadline code probe_url scheme
  scheme="http"
  phost="$(probe_host "$(env_host)")"
  port="$(env_port)"
  probe_url="${scheme}://${phost}:${port}${BRAVE_SYNC_HEALTH_PATH}"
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

ref_label() {
  local ref="$1"
  case "$ref" in
  *[!0-9a-f]*)
    printf '%s\n' "$ref"
    ;;
  *)
    if ((${#ref} > 12)); then
      printf '%s\n' "${ref:0:12}"
    else
      printf '%s\n' "$ref"
    fi
    ;;
  esac
}

resolve_ref() {
  local requested="$1" sha
  if [[ "$requested" != "latest" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  sha="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 60 \
    "https://api.github.com/repos/${BRAVE_SYNC_UPSTREAM_REPO}/commits?per_page=1" |
    jq -r '.[0].sha // empty')" || return 1
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    return 1
  fi
  printf '%s\n' "$sha"
}

write_release_env() {
  local ref="$1" label="$2" tmp
  tmp="$(mktemp "${BRAVE_SYNC_RELEASE_ENV}.tmp.XXXXXX")" || return 1
  {
    printf 'BRAVE_SYNC_SERVER_COMMIT=%s\n' "$ref"
    printf 'BRAVE_SYNC_SERVER_VERSION=%s\n' "$label"
  } >"$tmp" || {
    rm -f "$tmp"
    return 1
  }
  chmod 0644 "$tmp" && mv -f "$tmp" "$BRAVE_SYNC_RELEASE_ENV"
}

activate_release() {
  local target="$1" tmp_link
  tmp_link="${BRAVE_SYNC_CURRENT_LINK}.tmp.$$"
  rm -f "$tmp_link"
  ln -sfn "$target" "$tmp_link" || return 1
  mv -Tf "$tmp_link" "$BRAVE_SYNC_CURRENT_LINK" || return 1
  ln -sf "${BRAVE_SYNC_CURRENT_LINK}/brave-sync-server-launcher" "$BRAVE_SYNC_BIN_LINK"
}

apply_listen_patch() {
  local src_dir="$1"
  python3 - "$src_dir" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
patched = []
for path in sorted(root.rglob("*.go")):
    if path.name.endswith("_test.go") or "vendor" in path.parts:
        continue
    text = path.read_text(encoding="utf-8", errors="ignore")
    if "8295" not in text:
        continue
    changed = False
    for literal in ('":8295"', "`:8295`"):
        if literal in text:
            text = text.replace(literal, "listenAddr()")
            changed = True
    if not changed:
        continue
    if '"os"' not in text:
        if "\nimport (" in text:
            text = text.replace("\nimport (\n", '\nimport (\n\t"os"\n', 1)
        else:
            match = re.search(r'^import\s+"([^"]+)"', text, re.M)
            if not match:
                # No import block at all (e.g. a lone declaration):
                # inject the import after the package clause so a
                # non-main file carrying the literal also compiles.
                pkg = re.search(r"^package \w+", text, re.M)
                if not pkg:
                    sys.stderr.write("cannot add os import to %s\n" % path)
                    sys.exit(1)
                text = (
                    text[: pkg.end()]
                    + '\n\nimport "os"\n'
                    + text[pkg.end() :]
                )
                match = None
            if match:
                text = (
                    text[: match.start()]
                    + 'import (\n\t"os"\n\t"'
                    + match.group(1)
                    + '"\n)'
                    + text[match.end() :]
                )
    if "func listenAddr()" not in text:
        text += (
            "\nfunc listenAddr() string {\n"
            '\tif addr := os.Getenv("GOSYNC_LISTEN_ADDR"); len(addr) > 0 {\n'
            "\t\treturn addr\n"
            "\t}\n"
            '\treturn ":8295"\n'
            "}\n"
        )
    path.write_text(text, encoding="utf-8")
    patched.append(str(path))
if not patched:
    sys.stderr.write("no hardcoded :8295 listener literal found under %s\n" % root)
    sys.exit(1)
PY
}

find_main_dir() {
  local src_dir="$1"
  python3 - "$src_dir" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
candidates = []
for path in sorted(root.rglob("*.go")):
    if path.name.endswith("_test.go") or "vendor" in path.parts:
        continue
    text = path.read_text(encoding="utf-8", errors="ignore")
    if "8295" not in text:
        continue
    priority = 0 if "ListenAndServe(listenAddr())" in text else 1
    candidates.append((priority, str(path.parent)))
if candidates:
    candidates.sort()
    print(candidates[0][1])
else:
    print(str(root))
PY
}

write_launcher() {
  local launcher_path="$1" label="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail

BRAVE_SYNC_VERSION="__LABEL__"

case "${1:-}" in
--version | -version)
  printf 'brave-sync-server %s (upstream brave/go-sync)\n' "$BRAVE_SYNC_VERSION"
  exit 0
  ;;
*)
  ;;
esac

BRAVE_SYNC_BIN_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
BRAVE_SYNC_HOST="${BRAVE_SYNC_SERVER_HOST:-127.0.0.1}"
BRAVE_SYNC_PORT="${BRAVE_SYNC_SERVER_PORT:-18110}"
export GOSYNC_LISTEN_ADDR="${BRAVE_SYNC_HOST}:${BRAVE_SYNC_PORT}"
exec "${BRAVE_SYNC_BIN_DIR}/bin/brave-sync-server" "$@"
EOS
  sed -i "s|__LABEL__|${label}|g" "$launcher_path"
  chmod 0755 "$launcher_path"
}

build_release() {
  local ref="$1" label stage src_dir main_dir release_dir staging_dir archive_url
  label="$(ref_label "$ref")"
  stage="$(mktemp -d)" || return 1
  src_dir="${stage}/src"
  mkdir -p "$src_dir" || {
    rm -rf "$stage"
    return 1
  }
  archive_url="https://github.com/${BRAVE_SYNC_UPSTREAM_REPO}/archive/${ref}.tar.gz"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
    -o "${stage}/src.tar.gz" "$archive_url"; then
    echo "ERROR: could not download the upstream archive from ${archive_url}" >&2
    rm -rf "$stage"
    return 1
  fi
  if ! tar --no-same-owner --strip-components=1 -xzf "${stage}/src.tar.gz" -C "$src_dir"; then
    echo "ERROR: extraction of the upstream archive failed" >&2
    rm -rf "$stage"
    return 1
  fi
  if ! apply_listen_patch "$src_dir"; then
    echo "ERROR: could not patch the hardcoded :8295 listener in the upstream source; refusing to build" >&2
    rm -rf "$stage"
    return 1
  fi
  main_dir="$(find_main_dir "$src_dir")" || main_dir="$EMPTY_STR"
  case "$main_dir" in
  "${src_dir}"*)
    ;;
  *)
    echo "ERROR: located main package directory ${main_dir:-unknown} is outside the extracted source tree; refusing to build" >&2
    rm -rf "$stage"
    return 1
    ;;
  esac
  release_dir="${BRAVE_SYNC_RELEASES_DIR}/${ref}"
  staging_dir="${release_dir}.staging"
  rm -rf "$staging_dir"
  mkdir -p "${staging_dir}/bin" "$BRAVE_SYNC_RELEASES_DIR" || {
    rm -rf "$stage"
    return 1
  }
  if ! (
    export HOME="${stage}/home"
    export CGO_ENABLED=0
    cd "$src_dir" || exit 1
    go mod download || exit 1
    cd "$main_dir" || exit 1
    go build -trimpath -ldflags "-s -w" -o "${staging_dir}/bin/brave-sync-server" .
  ); then
    echo "ERROR: native Go build of Brave Sync Server (${ref}) failed" >&2
    rm -rf "$stage" "$staging_dir"
    return 1
  fi
  if [[ ! -x "${staging_dir}/bin/brave-sync-server" ]]; then
    echo "ERROR: built Brave Sync Server binary is missing or not executable" >&2
    rm -rf "$stage" "$staging_dir"
    return 1
  fi
  {
    printf '# Brave Sync Server release metadata (no secrets).\n'
    printf 'BRAVE_SYNC_SERVER_COMMIT=%s\n' "$ref"
    printf 'BRAVE_SYNC_SERVER_VERSION=%s\n' "$label"
  } >"${staging_dir}/release-info.env"
  write_launcher "${staging_dir}/brave-sync-server-launcher" "$label" || {
    echo "ERROR: failed to write the Brave Sync Server launcher" >&2
    rm -rf "$stage" "$staging_dir"
    return 1
  }
  rm -rf "$release_dir"
  if ! mv "$staging_dir" "$release_dir"; then
    echo "ERROR: failed to stage release ${release_dir}" >&2
    rm -rf "$stage"
    return 1
  fi
  rm -rf "$stage"
  printf '%s\n' "$release_dir"
}

requested="${1:-latest}"
# An operator may preset BRAVE_SYNC_SERVER_VERSION in the
# environment of /usr/bin/update; honour an explicit ref there.
if [[ -n "${BRAVE_SYNC_SERVER_VERSION:-}" && "${BRAVE_SYNC_SERVER_VERSION}" != "latest" ]]; then
  requested="$BRAVE_SYNC_SERVER_VERSION"
fi

target_ref="$(resolve_ref "$requested")" || target_ref="$EMPTY_STR"
[[ "$target_ref" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$target_ref" != *".."* ]] || {
  echo "ERROR: could not resolve a valid upstream ref for '${requested}'; leaving ${previous_version} unchanged" >&2
  exit 1
}
target_label="$(ref_label "$target_ref")"

if [[ "$target_ref" == "$previous_ref" ]]; then
  if systemctl is-active --quiet "$BRAVE_SYNC_SERVICE" 2>/dev/null; then
    if wait_for_health; then
      echo "Brave Sync Server ${previous_version} is already installed and healthy"
      exit 0
    fi
    echo "Brave Sync Server ${previous_version} is installed but the ${BRAVE_SYNC_HEALTH_PATH} probe is failing; restarting once"
    systemctl restart "$BRAVE_SYNC_SERVICE" || {
      echo "ERROR: restarting the ${BRAVE_SYNC_SERVICE} service failed; see journalctl -u ${BRAVE_SYNC_SERVICE}" >&2
      exit 1
    }
    if wait_for_health; then
      echo "Brave Sync Server ${previous_version} is already installed and healthy after restart"
      exit 0
    fi
    echo "ERROR: Brave Sync Server ${previous_version} did not pass the ${BRAVE_SYNC_HEALTH_PATH} probe after restart; see journalctl -u ${BRAVE_SYNC_SERVICE}" >&2
    exit 1
  fi
  echo "Brave Sync Server ${previous_version} is already installed (service intentionally stopped; not started)"
  exit 0
fi

new_release="$(build_release "$target_ref")" || {
  echo "ERROR: building the new Brave Sync Server release (${target_ref}) failed; leaving ${previous_version} unchanged and still serving" >&2
  exit 1
}
[[ -n "$new_release" && -x "${new_release}/brave-sync-server-launcher" ]] || {
  echo "ERROR: built release ${new_release} has no executable launcher; leaving ${previous_version} unchanged" >&2
  exit 1
}
echo "Updating Brave Sync Server ${previous_version} -> ${target_label} (${target_ref})"

backup_dir="$EMPTY_STR"
rollback_update() {
  local why="$1"
  echo "ERROR: ${why}; rolling back to ${previous_version}" >&2
  activate_release "$previous_release" || true
  write_release_env "$previous_ref" "$previous_version" || true
  systemctl restart "$BRAVE_SYNC_SERVICE" 2>/dev/null || true
  if wait_for_health; then
    echo "Rolled back to Brave Sync Server ${previous_version} (healthy again); the update itself failed" >&2
  else
    echo "Rollback version also failed the ${BRAVE_SYNC_HEALTH_PATH} probe; check journalctl -u ${BRAVE_SYNC_SERVICE}" >&2
  fi
  if [[ -n "$backup_dir" && -d "$backup_dir" ]]; then
    echo "Pre-update snapshot retained at ${backup_dir} (env file and release pins) for manual recovery; it is never auto-restored." >&2
  fi
}

if ! systemctl stop "$BRAVE_SYNC_SERVICE"; then
  echo "ERROR: stopping the ${BRAVE_SYNC_SERVICE} service failed; aborting before any change" >&2
  systemctl restart "$BRAVE_SYNC_SERVICE" 2>/dev/null || true
  exit 1
fi
backup_dir="${BRAVE_SYNC_BACKUPS_DIR}/pre-update-${previous_version}-$(date +%Y%m%d%H%M%S)"
mkdir -p "$backup_dir"
cp -a "$BRAVE_SYNC_ENV_FILE" "${backup_dir}/brave-sync-server.env" 2>/dev/null || true
cp -a "$BRAVE_SYNC_RELEASE_ENV" "${backup_dir}/release.env" 2>/dev/null || true
echo "Pre-update snapshot: ${backup_dir} (brave-sync-server.env and release.env copied from the stopped service; DynamoDB and Redis data are preserved in place)"

if ! activate_release "$new_release"; then
  rollback_update "activation of the new release failed"
  exit 1
fi
if ! write_release_env "$target_ref" "$target_label"; then
  rollback_update "writing the new release pins failed"
  exit 1
fi
if ! systemctl restart "$BRAVE_SYNC_SERVICE"; then
  rollback_update "restarting the ${BRAVE_SYNC_SERVICE} service on ${target_label} failed"
  exit 1
fi
if ! wait_for_health; then
  rollback_update "Brave Sync Server ${target_label} did not pass the ${BRAVE_SYNC_HEALTH_PATH} probe"
  exit 1
fi

if [[ "$previous_release" != "$new_release" ]]; then
  case "$previous_release" in
  "${BRAVE_SYNC_RELEASES_DIR}/"*)
    rm -rf "$previous_release" 2>/dev/null || true
    ;;
  *)
    ;;
  esac
fi

echo "Updated Brave Sync Server to ${target_label}"
UPDATER_EOF
chmod 0755 "$BRAVE_SYNC_SERVER_UPDATE_BIN"
msg_ok "Installed ${BRAVE_SYNC_SERVER_UPDATE_BIN} (native rebuild + rollback updater)"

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
  msg_ok "Seeded ${BRAVE_SYNC_SERVER_ENV_FILE} (mode 0600, secrets never printed)"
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
  if ! brave_sync_server_aws create-table --cli-input-json "file://${BRAVE_SYNC_TABLE_SCHEMA_FILE}" >/dev/null; then
    msg_error "Failed to create DynamoDB table ${BRAVE_SYNC_SERVER_TABLE_NAME} from ${BRAVE_SYNC_TABLE_SCHEMA_FILE}. Check: journalctl -u dynamodb-local"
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
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18110 by default (upstream hardcodes :8295 on all interfaces; the binary is built from the pinned upstream commit with its listener line patched to honor BRAVE_SYNC_SERVER_HOST/PORT via the env file). For LAN or public use set BRAVE_SYNC_SERVER_HOST and BRAVE_SYNC_SERVER_PORT in /opt/brave-sync-server/brave-sync-server.env (preset var_brave_sync_server_host / var_brave_sync_server_port before creating the container), put your own TLS reverse proxy on your hostname in front of the bind, point Brave clients at https://<your-hostname>/v2, and restart: systemctl restart brave-sync-server. Do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Datastores bundled in this container: Redis on loopback 127.0.0.1:6379 (no AUTH password: upstream go-sync parses REDIS_URL as a host:port address list and sends no AUTH, so keep Redis loopback-only) and DynamoDB Local at 127.0.0.1:8000 (table client-entity-dev created from the upstream table.json schema when present in the source archive, else the installer's inline schema, with ClientIDDataTypeMtimeIndex GSI and ExpirationTime TTL; data under /opt/brave-sync-server/dynamodb/data). Upstream DynamoDB Local has no bind-address flag and listens on all container interfaces on port 8000: firewall it at the container/host edge or point AWS_ENDPOINT and AWS_* at a real AWS DynamoDB table instead. Both datastore units are required by brave-sync-server.service.${CL}"
echo -e "${INFO}${YW} Configuration and secrets: /opt/brave-sync-server/brave-sync-server.env (mode 0600) holds the bind host/port and datastore settings; generated DynamoDB Local access/secret keys are in that file and an operator copy at /root/brave-sync-server-credentials.txt (mode 0600, root only), and the installer never prints them. Existing env files are preserved and secrets are never regenerated over them across reinstalls or updates. Back up the env file and /opt/brave-sync-server/dynamodb/data together.${CL}"
echo -e "${INFO}${YW} First run: there are no default application credentials and no admin account. Brave Sync authentication is client-side: the browser generates an ed25519 key pair and signs short-lived access tokens that the server verifies (optional BLOCKED_CLIENT_IDS in the env file). The upstream server exposes POST /v2/command/, GET /health-check and GET /metrics, with no web UI; keep /metrics and the optional PPROF_ENABLED :6061 listener off public exposure.${CL}"
echo -e "${INFO}${YW} Updates: /usr/bin/update runs /usr/local/bin/brave-sync-server-update with BRAVE_SYNC_SERVER_VERSION (default: latest, resolved to the pinned upstream commit 76745a639255; set BRAVE_SYNC_SERVER_VERSION to a full commit SHA or vX.Y.Z tag to pin another ref). The updater downloads the official brave/go-sync source archive, rebuilds natively with the container Go toolchain, swaps the versioned release under /opt/brave-sync-server/versions/, restarts the service and gates on the bounded /health-check probe, rolling back to the previous release when restart or probe fails. The env file, DynamoDB data and Redis data live outside the versioned releases so updates never orphan them.${CL}"
echo -e "${INFO}${YW} Licence: MPL-2.0 (upstream brave/go-sync); the binary is built natively from the pinned upstream commit 76745a639255 (upstream publishes no binary release assets, so this LXC compiles it from the official source archive with core setup_go).${CL}"
echo -e "${INFO}${YW} Rollback: ln -sfn /opt/brave-sync-server/versions/<previous-ref> /opt/brave-sync-server/current && systemctl restart brave-sync-server${CL}"

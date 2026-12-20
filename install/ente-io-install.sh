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

# Ente self-hosted stack settings. All values can be preset for unattended installs.
#   ENTE_VERSION             Upstream commit/tag or "latest" (default: latest)
#   ENTE_HOST                Photos web/API/S3-proxy bind (default: 127.0.0.1)
#   ENTE_PORT                Photos listen port (default: 18101)
#   ENTE_API_ORIGIN          Public origin the web bundles call (default: http://127.0.0.1:${ENTE_PORT})
#   ENTE_APPS_PUBLIC_ALBUMS  Public Albums origin (default: http://127.0.0.1:3002)
ENTE_VERSION="${ENTE_VERSION:-latest}"
ENTE_HOST="${ENTE_HOST:-${var_ente_io_host:-127.0.0.1}}"
ENTE_PORT="${ENTE_PORT:-${var_ente_io_port:-18101}}"
ENTE_API_ORIGIN="${ENTE_API_ORIGIN:-${var_ente_io_api_origin:-}}"
ENTE_APPS_PUBLIC_ALBUMS="${ENTE_APPS_PUBLIC_ALBUMS:-${var_ente_io_albums_origin:-}}"

readonly ENTE_LOOPBACK="127.0.0.1"
readonly ENTE_API_PORT="8080"
readonly ENTE_ALBUMS_PORT="3002"
readonly ENTE_MINIO_PORT="3200"
readonly ENTE_MINIO_CONSOLE_PORT="3201"

readonly ENTE_MINIO_VERSION="RELEASE.2025-09-07T16-13-09Z"
readonly ENTE_MINIO_SHA256="7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f"
readonly ENTE_MC_VERSION="RELEASE.2025-08-13T08-35-41Z"
readonly ENTE_MC_SHA256="01f866e9c5f9b87c2b09116fa5d7c06695b106242d829a8bb32990c00312e891"

readonly ENTE_BASE_DIR="/opt/ente-io"
readonly ENTE_RELEASES_DIR="/opt/ente-io/releases"
readonly ENTE_CURRENT_LINK="/opt/ente-io/current"
readonly ENTE_VAR_DIR="/opt/ente-io/var/ente-io"
readonly ENTE_ENV_FILE="/opt/ente-io/ente-io.env"
readonly ENTE_VERSION_FILE="/opt/ente-io/.installed_version"
readonly ENTE_CREDS_FILE="/root/ente-io-credentials.txt"
readonly ENTE_MINIO_DATA="/opt/ente-io/minio-data"

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

ente_io_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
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
  '' | 0* | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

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
case "$ENTE_PORT" in
"$ENTE_API_PORT" | "$ENTE_ALBUMS_PORT" | "$ENTE_MINIO_PORT" | "$ENTE_MINIO_CONSOLE_PORT" | 2112)
  msg_error "ENTE_PORT ${ENTE_PORT} collides with an internal loopback port (8080, 3002, 3200, 3201, 2112); choose another port."
  exit 1
  ;;
*)
  ;;
esac
if ! ente_io_host_valid "$ENTE_HOST"; then
  msg_error "Invalid ENTE_HOST value: $ENTE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ENTE_VERSION" != "latest" && (! "$ENTE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$ENTE_VERSION" == *".."*) ]]; then
  msg_error "Invalid ENTE_VERSION value: $ENTE_VERSION"
  exit 1
fi

loopback_api_origin="http://127.0.0.1:${ENTE_PORT}"
if [[ -z "$ENTE_API_ORIGIN" ]]; then
  ENTE_API_ORIGIN="$loopback_api_origin"
fi
if [[ -z "$ENTE_APPS_PUBLIC_ALBUMS" ]]; then
  ENTE_APPS_PUBLIC_ALBUMS="http://127.0.0.1:${ENTE_ALBUMS_PORT}"
fi
if ! ente_io_origin_valid "$ENTE_API_ORIGIN"; then
  msg_error "Invalid ENTE_API_ORIGIN value: $ENTE_API_ORIGIN (expected a bare http(s) origin such as https://photos.example.com, no path or trailing slash)"
  exit 1
fi
if ! ente_io_origin_valid "$ENTE_APPS_PUBLIC_ALBUMS"; then
  msg_error "Invalid ENTE_APPS_PUBLIC_ALBUMS value: $ENTE_APPS_PUBLIC_ALBUMS (expected a bare http(s) origin such as https://albums.example.com, no path or trailing slash)"
  exit 1
fi

ente_io_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ENTE_ENV_FILE" 2>/dev/null | tail -n 1
}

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
  local probe_scheme="http"
  probe_host="$(ente_io_probe_host "$(ente_io_env_host)")"
  port="$(ente_io_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe="http://127.0.0.1:${port}/ping"
  else
    probe="${probe_scheme}://${probe_host}:${port}/ping"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if ente_io_health_once "$probe"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

ente_io_wait_for_minio() {
  local deadline code
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${ENTE_MINIO_PORT}/minio/health/live" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

ente_io_resolve_commit() {
  if [[ "$ENTE_VERSION" != "latest" ]]; then
    printf '%s\n' "$ENTE_VERSION"
    return 0
  fi
  local sha=""
  sha="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/ente-io/ente/commits/main" | jq -r '.sha // empty')" || return 1
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    return 1
  fi
  printf '%s\n' "$sha"
}

ente_io_write_launcher() {
  local launcher_path="$1" app_version="$2" git_commit="$3"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

ENTE_VERSION="__VERSION__"
ENTE_NGINX="nginx"
ENTE_VAR_DEFAULT="/opt/ente-io/var/ente-io"
ENTE_GIT_COMMIT="__GIT_COMMIT__"

case "${1:-}" in
-h | --help)
  cat <<'USAGE'
Usage: ente-io

Runs the self-hosted Ente stack built from upstream ente-io/ente:
the museum Go API server plus the static Ente Photos and public
Albums web apps, supervised together with one embedded nginx.
USAGE
  exit 0
  ;;
--version)
  printf 'ente-io %s (upstream ente-io/ente %s)\n' \
    "$ENTE_VERSION" "$ENTE_GIT_COMMIT"
  exit 0
  ;;
"")
  ;;
*)
  printf 'ente-io: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac

ENTE_BIN_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
ENTE_RELEASE_DIR="$(dirname -- "$ENTE_BIN_DIR")"
ENTE_LIBEXEC="${ENTE_RELEASE_DIR}/libexec"
ENTE_VAR="${ENTE_VAR:-$ENTE_VAR_DEFAULT}"
ENTE_HOST="${ENTE_HOST:-127.0.0.1}"
ENTE_PORT="${ENTE_PORT:-18101}"
ENTE_API_HOST="${ENTE_API_HOST:-127.0.0.1}"
ENTE_API_PORT="${ENTE_API_PORT:-8080}"
ENTE_ALBUMS_HOST="${ENTE_ALBUMS_HOST:-127.0.0.1}"
ENTE_ALBUMS_PORT="${ENTE_ALBUMS_PORT:-3002}"

host_re='^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'
for host in "$ENTE_HOST" "$ENTE_API_HOST" "$ENTE_ALBUMS_HOST"; do
  if [[ ! "$host" =~ $host_re ]]; then
    printf 'ente-io: error: invalid ENTE_HOST/ENTE_API_HOST/ENTE_ALBUMS_HOST: %s\n' "$host" >&2
    exit 1
  fi
done
for port in "$ENTE_PORT" "$ENTE_API_PORT" "$ENTE_ALBUMS_PORT"; do
  if [[ ! "$port" =~ ^[0-9]+$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
    printf 'ente-io: error: invalid ENTE_PORT/ENTE_API_PORT/ENTE_ALBUMS_PORT: %s\n' "$port" >&2
    exit 1
  fi
done
if [[ "$ENTE_PORT" == "$ENTE_API_PORT" || "$ENTE_PORT" == "$ENTE_ALBUMS_PORT" || "$ENTE_API_PORT" == "$ENTE_ALBUMS_PORT" ]]; then
  printf 'ente-io: error: ENTE_PORT, ENTE_API_PORT and ENTE_ALBUMS_PORT must differ\n' >&2
  exit 1
fi

origin_valid() {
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
if [[ -z "${ENTE_API_ORIGIN:-}" ]]; then
  ENTE_API_ORIGIN="http://127.0.0.1:${ENTE_PORT}"
fi
if [[ -z "${ENTE_APPS_PUBLIC_ALBUMS:-}" ]]; then
  ENTE_APPS_PUBLIC_ALBUMS="http://127.0.0.1:${ENTE_ALBUMS_PORT}"
fi
if ! origin_valid "$ENTE_API_ORIGIN"; then
  printf 'ente-io: error: invalid ENTE_API_ORIGIN: %s (expected a bare http(s) origin)\n' "$ENTE_API_ORIGIN" >&2
  exit 1
fi
if ! origin_valid "$ENTE_APPS_PUBLIC_ALBUMS"; then
  printf 'ente-io: error: invalid ENTE_APPS_PUBLIC_ALBUMS: %s (expected a bare http(s) origin)\n' "$ENTE_APPS_PUBLIC_ALBUMS" >&2
  exit 1
fi
if [[ -n "${ENTE_S3_PROXY_TARGET:-}" ]] && ! origin_valid "$ENTE_S3_PROXY_TARGET"; then
  printf 'ente-io: error: invalid ENTE_S3_PROXY_TARGET: %s (expected a bare http(s) origin)\n' "$ENTE_S3_PROXY_TARGET" >&2
  exit 1
fi

missing=0
for var in \
  ENTE_KEY_ENCRYPTION ENTE_KEY_HASH ENTE_JWT_SECRET \
  ENTE_DB_USER ENTE_DB_PASSWORD \
  ENTE_S3_B2_EU_CEN_KEY ENTE_S3_B2_EU_CEN_SECRET \
  ENTE_S3_B2_EU_CEN_ENDPOINT ENTE_S3_B2_EU_CEN_REGION \
  ENTE_S3_B2_EU_CEN_BUCKET; do
  if [[ -z "${!var:-}" ]]; then
    printf 'ente-io: %s is not set\n' "$var" >&2
    missing=1
  fi
done
if ((missing)); then
  exit 1
fi

export ENTE_DB_HOST="${ENTE_DB_HOST:-127.0.0.1}"
export ENTE_DB_PORT="${ENTE_DB_PORT:-5432}"
export ENTE_DB_NAME="${ENTE_DB_NAME:-ente_db}"
export ENTE_DB_SSLMODE="${ENTE_DB_SSLMODE:-disable}"
export ENTE_HTTP_HOST="$ENTE_API_HOST"
export ENTE_HTTP_PORT="$ENTE_API_PORT"
export ENTE_APPS_PUBLIC_ALBUMS
export GIT_COMMIT="${GIT_COMMIT:-$ENTE_GIT_COMMIT}"

(umask 022 && mkdir -p "$ENTE_VAR")
var_dir_abs="$(cd "$ENTE_VAR" && pwd -P)"
run_dir="$ENTE_VAR/run"
mkdir -p "$run_dir/logs" \
  "$run_dir/tmp/client_body" "$run_dir/tmp/proxy" \
  "$run_dir/tmp/fastcgi" "$run_dir/tmp/uwsgi" "$run_dir/tmp/scgi"
run_dir="$(cd "$run_dir" && pwd -P)"
web_dir="$ENTE_VAR/web"
web_marker="${ENTE_VERSION}|${ENTE_API_ORIGIN}"
if [[ ! -f "$web_dir/photos/index.html" ||
      ! -f "$web_dir/albums/index.html" ||
      "$(cat "$web_dir/.ente-web-origin" 2>/dev/null || true)" != "$web_marker" ]]; then
  rm -rf "$web_dir"
  mkdir -p "$web_dir"
  cp -R "$ENTE_LIBEXEC/web/photos" "$web_dir/photos"
  cp -R "$ENTE_LIBEXEC/web/albums" "$web_dir/albums"
  replacement="${ENTE_API_ORIGIN//\\/\\\\}"
  replacement="${replacement//&/\\&}"
  replacement="${replacement//|/\\|}"
  while IFS= read -r -d '' file; do
    if grep -qF "ENTE_API_ORIGIN_PLACEHOLDER" "$file" 2>/dev/null; then
      sed -i "s|ENTE_API_ORIGIN_PLACEHOLDER|${replacement}|g" "$file"
    fi
  done < <(find "$web_dir" -type f -name '*.js' -print0)
  printf '%s\n' "$web_marker" >"$web_dir/.ente-web-origin"
fi
chmod 0755 "$var_dir_abs" "$web_dir"
find "$web_dir" -type d -exec chmod 0755 {} +
find "$web_dir" -type f -exec chmod 0644 {} +

cp "$ENTE_LIBEXEC/nginx-mime.types" "$run_dir/mime.types"
nginx_run_dir="${run_dir//\\/\\\\}"
nginx_run_dir="${nginx_run_dir//\"/\\\"}"
nginx_web_dir="${web_dir//\\/\\\\}"
nginx_web_dir="${nginx_web_dir//\"/\\\"}"

s3_proxy_conf=""
if [[ -n "${ENTE_S3_PROXY_TARGET:-}" ]]; then
  s3_proxy_conf="    location ~ ^/(b2-eu-cen|wasabi-eu-central-2-v3|scw-eu-fr-v3)(/|\$) {
            proxy_pass ${ENTE_S3_PROXY_TARGET};
            proxy_set_header Host \$http_host;
            proxy_http_version 1.1;
            proxy_request_buffering off;
            proxy_buffering off;
            proxy_read_timeout 300s;
        }"
fi

rm -f "$run_dir/nginx.pid"
cat >"$run_dir/nginx.conf" <<EOF
pid "$nginx_run_dir/nginx.pid";
error_log "$nginx_run_dir/logs/error.log";
worker_processes 1;
events { worker_connections 1024; }
http {
    access_log "$nginx_run_dir/logs/access.log";
    client_body_temp_path "$nginx_run_dir/tmp/client_body";
    proxy_temp_path "$nginx_run_dir/tmp/proxy";
    fastcgi_temp_path "$nginx_run_dir/tmp/fastcgi";
    uwsgi_temp_path "$nginx_run_dir/tmp/uwsgi";
    scgi_temp_path "$nginx_run_dir/tmp/scgi";
    include "$nginx_run_dir/mime.types";
    default_type application/octet-stream;
    sendfile on;
    server_tokens off;
    client_max_body_size 0;
    proxy_request_buffering off;
    proxy_http_version 1.1;
    server {
        listen ${ENTE_HOST}:${ENTE_PORT};
        server_name localhost;
        root "$nginx_web_dir/photos";
        index index.html;
        location = /passkeys/finish { try_files /passkeys/finish.html =404; }
        location = /passkeys/recover { try_files /passkeys/recover.html =404; }
        location ~ ^/(account|admin|anon-identity|anon-profiles|attachments|authenticator|billing|cast|collection|collection-actions|collections|comments|comments-reactions|contacts|conversations|custom-domain|diff|discount|discussions|email|email-hash|emails-from-hashes|email-subscriptions|emergency-contacts|entity|events|family|feed|file|file-data|file-link|files|fire|friends|info|key|legacy-kits|link|listmonk|mail|memory-share|messages|multipart-upload-url|notifications|participants|pass-info|passkeys|paste|pending-files|ping|posts|pq-key|profile|public-collection|public-memory|push|reactions|remote-store|rotate|slug|social|space|spaces|storage-bonus|thumbnail|trash|unread|upload-url|uploads|user|user-entity|users|verify-password)(/|\$) {
            proxy_pass http://${ENTE_API_HOST}:${ENTE_API_PORT};
            proxy_set_header Host \$http_host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_read_timeout 300s;
        }
${s3_proxy_conf}
        location / { try_files \$uri \$uri.html \$uri/ /index.html; }
    }
    server {
        listen ${ENTE_ALBUMS_HOST}:${ENTE_ALBUMS_PORT};
        server_name localhost;
        root "$nginx_web_dir/albums";
        index index.html;
        location / { try_files \$uri \$uri.html \$uri/ /index.html; }
    }
}
EOF

museum_pid=""
nginx_pid=""
cleanup() {
  trap - EXIT INT TERM
  if [[ -n "$nginx_pid" ]]; then kill "$nginx_pid" 2>/dev/null || true; fi
  if [[ -n "$museum_pid" ]]; then kill "$museum_pid" 2>/dev/null || true; fi
  wait 2>/dev/null || true
}
trap cleanup EXIT INT TERM

(cd "${ENTE_LIBEXEC}/museum" && exec "${ENTE_LIBEXEC}/museum/museum") &
museum_pid=$!
"$ENTE_NGINX" -c "$run_dir/nginx.conf" -p "$run_dir" -g 'daemon off;' &
nginx_pid=$!

status=0
while kill -0 "$museum_pid" 2>/dev/null && kill -0 "$nginx_pid" 2>/dev/null; do
  sleep 1
done
if ! kill -0 "$museum_pid" 2>/dev/null; then
  wait "$museum_pid" || status=$?
else
  wait "$nginx_pid" || status=$?
fi
cleanup
if ((status == 0)); then
  printf 'ente-io: museum or nginx exited unexpectedly\n' >&2
  exit 1
fi
exit "$status"
EOS
  sed -i "s|__VERSION__|${app_version}|g; s|__GIT_COMMIT__|${git_commit}|g" "$launcher_path"
  chmod 0755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  nginx \
  openssl \
  pkg-config \
  python3 \
  zstd
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install"
  exit 1
fi
systemctl disable --now nginx || true
msg_ok "Installed Dependencies"

msg_info "Installing Go, Node.js 24, and Rust WASM toolchains"
setup_go
NODE_VERSION="24" setup_nodejs
setup_rust
export PATH="/root/.cargo/bin:${PATH}"
$STD rustup target add wasm32-unknown-unknown
msg_ok "Installed Go ($(go version | awk '{print $3}')), Node.js ($(node -v)), and Rust"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Resolving Ente upstream commit"
TARGET_VERSION="$(ente_io_resolve_commit)" || {
  msg_error "Failed to resolve Ente upstream commit from GitHub"
  exit 1
}
msg_ok "Resolved Ente (${TARGET_VERSION:0:12})"

msg_info "Building Ente (${TARGET_VERSION:0:12}) natively"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/ente-io/ente/archive/${TARGET_VERSION}.tar.gz"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Ente archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src" "${build_tmp:-${BUILD_TMP}}/home"
: >"${BUILD_TMP}/home/.npmrc"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

python3 - "${BUILD_TMP}/src" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
main_go = root / "server" / "cmd" / "museum" / "main.go"
text = main_go.read_text(encoding="utf-8")
old_line = 'metricsServer := &http.Server{Addr: ":2112"}'
new_line = 'metricsServer := &http.Server{Addr: "127.0.0.1:2112"}'
if old_line not in text and new_line not in text:
    sys.stderr.write("server/cmd/museum/main.go missing expected metricsServer line\n")
    quit(1)
if old_line in text:
    main_go.write_text(text.replace(old_line, new_line, 1), encoding="utf-8")
PY

RELEASE_DIR="${ENTE_RELEASES_DIR}/${TARGET_VERSION}"
STAGING_DIR="${RELEASE_DIR}.staging"
LIBEXEC_DIR="${STAGING_DIR}/libexec"
rm -rf "$STAGING_DIR"
mkdir -p "${STAGING_DIR}/bin" "${LIBEXEC_DIR}/museum" "${LIBEXEC_DIR}/web/photos" "${LIBEXEC_DIR}/web/albums"

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  export CGO_ENABLED=0
  export GIT_COMMIT="${TARGET_VERSION:0:7}"
  cd "${BUILD_TMP}/src/server"
  $STD go build -ldflags "-s -w" -trimpath -o "${LIBEXEC_DIR}/museum/museum" ./cmd/museum
)
cp -a "${BUILD_TMP}/src/server/configurations" "${LIBEXEC_DIR}/museum/configurations"
cp -a "${BUILD_TMP}/src/server/migrations" "${LIBEXEC_DIR}/museum/migrations"
cp -a "${BUILD_TMP}/src/server/mail-templates" "${LIBEXEC_DIR}/museum/mail-templates"
cp -a "${BUILD_TMP}/src/server/web-templates" "${LIBEXEC_DIR}/museum/web-templates"

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  export CI=true
  export NEXT_TELEMETRY_DISABLED=1
  export NEXT_PUBLIC_ENTE_ENDPOINT="ENTE_API_ORIGIN_PLACEHOLDER"
  cd "${BUILD_TMP}/src/web"
  $STD npm ci --no-audit --no-fund --maxsockets 1 --fetch-retries=5 \
    --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD npm run build:photos
  $STD npm run build:albums
)

if [[ ! -f "${BUILD_TMP}/src/web/apps/photos/out/index.html" ]] || [[ ! -f "${BUILD_TMP}/src/web/apps/albums/out/index.html" ]]; then
  msg_error "Ente web build failed to produce Photos/Albums static exports"
  exit 1
fi
cp -a "${BUILD_TMP}/src/web/apps/photos/out/." "${LIBEXEC_DIR}/web/photos/"
cp -a "${BUILD_TMP}/src/web/apps/albums/out/." "${LIBEXEC_DIR}/web/albums/"

cat >"${LIBEXEC_DIR}/nginx-mime.types" <<'MIME'
types {
    text/html html htm shtml;
    text/css css;
    text/javascript js mjs;
    text/markdown md;
    text/plain txt;
    text/xml xml;
    application/json json;
    application/ld+json jsonld;
    application/manifest+json webmanifest;
    application/pdf pdf;
    application/wasm wasm;
    application/octet-stream bin exe dll deb dmg iso img msi;
    image/gif gif;
    image/jpeg jpeg jpg;
    image/png png;
    image/svg+xml svg;
    image/webp webp;
    image/x-icon ico;
    image/avif avif;
    image/heic heic;
    font/woff woff;
    font/woff2 woff2;
    font/ttf ttf;
    font/otf otf;
    audio/mpeg mp3;
    audio/ogg ogg;
    video/mp4 mp4;
    video/webm webm;
}
MIME

ente_io_write_launcher "${LIBEXEC_DIR}/ente-io" "$TARGET_VERSION" "${TARGET_VERSION:0:7}"
ln -s ../libexec/ente-io "${STAGING_DIR}/bin/ente-io"

rm -rf "$RELEASE_DIR"
mv "$STAGING_DIR" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$ENTE_CURRENT_LINK"
ln -sf "${ENTE_CURRENT_LINK}/bin/ente-io" /usr/local/bin/ente-io
msg_ok "Installed Ente (${TARGET_VERSION:0:12}) ($("${ENTE_CURRENT_LINK}/bin/ente-io" --version 2>/dev/null || printf 'version probe failed'))"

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
  msg_info "Existing ${ENTE_ENV_FILE} preserved; secrets not regenerated"
else
  ente_db_password="$(openssl rand -hex 32)"
  ente_minio_user="ente-$(openssl rand -hex 4)"
  ente_minio_password="$(openssl rand -hex 32)"
  ente_encryption_key="$(openssl rand -base64 32)"
  ente_hash_key="$(openssl rand -base64 64)"
  ente_jwt_secret="$(openssl rand -base64 32 | tr '+/' '-_')"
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
      printf 'ENTE_S3_PROXY_TARGET=http://127.0.0.1:%s\n' "$ENTE_MINIO_PORT"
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
printf '%s\n' "$TARGET_VERSION" >"$ENTE_VERSION_FILE"
msg_ok "Ente health probe passed"

case "$(ente_io_env_host)" in
127.* | localhost)
  msg_info "Note: Ente binds loopback ($(ente_io_env_host):$(ente_io_env_port)) in plain HTTP. For LAN or public use set ENTE_HOST/ENTE_PORT in ${ENTE_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart ente-io. ENTE_API_ORIGIN and ENTE_APPS_PUBLIC_ALBUMS were rewritten into the web bundles on first start; changing them later requires deleting ${ENTE_VAR_DIR}/web or reinstalling."
  ;;
*)
  msg_info "Warning: Ente binds $(ente_io_env_host):$(ente_io_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$ENTE_API_ORIGIN" == "$loopback_api_origin" ]]; then
  msg_info "Note: ENTE_API_ORIGIN is the loopback default ${ENTE_API_ORIGIN}. For LAN/public use preset var_ente_io_api_origin (or ENTE_API_ORIGIN) before creating the container, and var_ente_io_albums_origin for Albums."
fi
msg_info "Note: the other eight upstream web apps (accounts/auth/cast/share/embed/paste/locker/memories) are not bundled. Signup/login OTP codes appear in museum logs (journalctl -u ente-io) until SMTP is configured in ${ENTE_ENV_FILE}. Keep ${ENTE_ENV_FILE} and ${ENTE_CREDS_FILE} backed up: losing ENTE_KEY_ENCRYPTION/ENTE_KEY_HASH makes stored email hashes unrecoverable."

motd_ssh
customize
cleanup_lxc

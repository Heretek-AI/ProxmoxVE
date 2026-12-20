#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Arcadia-Solutions/Dasharr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Dasharr settings. All values can be preset for unattended installs.
#   DASHARR_VERSION       Upstream release tag or "latest" (default: latest)
#   DASHARR_HOST          Listen address written to the env file as
#                         DASHARR_HOST (default: var_dasharr_host from
#                         the ct script, else 127.0.0.1).
#   DASHARR_PORT          Frontend listen port (default: var_dasharr_port
#                         from the ct script, else 18030).
#   DASHARR_BACKEND_PORT  Internal API backend port, loopback only
#                         (default: 18031). Must differ from DASHARR_PORT.
DASHARR_VERSION="${DASHARR_VERSION:-latest}"
DASHARR_HOST="${DASHARR_HOST:-${var_dasharr_host:-127.0.0.1}}"
DASHARR_PORT="${DASHARR_PORT:-${var_dasharr_port:-18030}}"
DASHARR_BACKEND_PORT="${DASHARR_BACKEND_PORT:-18031}"
DASHARR_ROOT="/opt/dasharr"
DASHARR_RELEASES_DIR="${DASHARR_ROOT}/releases"
DASHARR_ENV_FILE="${DASHARR_ROOT}/dasharr.env"
DASHARR_VAR="${DASHARR_ROOT}/var/dasharr"
DASHARR_CURRENT="${DASHARR_ROOT}/current"
DASHARR_LAUNCHER="${DASHARR_CURRENT}/bin/dasharr"
DASHARR_BIN="/usr/local/bin/dasharr"
DASHARR_VERSION_FILE="${DASHARR_ROOT}/.installed_version"
DASHARR_CREDS_FILE="/root/dasharr-credentials.txt"
DASHARR_DB_CREDS_FILE="/root/dasharr-db-credentials.txt"
DASHARR_SERVICE="dasharr"
DASHARR_OK="200"
DASHARR_PROBE_DEADLINE=120
SWAGGER_UI_URL="https://github.com/swagger-api/swagger-ui/archive/refs/tags/v5.17.14.zip"
SWAGGER_UI_SHA256="481244d0812097b11fbaeef79f71d942b171617f9c9f9514e63acbe13e71ccdc"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

dasharr_host_valid() {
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

dasharr_port_valid() {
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

if ! dasharr_port_valid DASHARR_PORT "$DASHARR_PORT"; then
  exit 1
fi
if ! dasharr_port_valid DASHARR_BACKEND_PORT "$DASHARR_BACKEND_PORT"; then
  exit 1
fi
if [[ "$DASHARR_PORT" == "$DASHARR_BACKEND_PORT" ]]; then
  msg_error "DASHARR_PORT (${DASHARR_PORT}) and DASHARR_BACKEND_PORT (${DASHARR_BACKEND_PORT}) must differ."
  exit 1
fi
if ! dasharr_host_valid "$DASHARR_HOST"; then
  msg_error "Invalid DASHARR_HOST value: $DASHARR_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$DASHARR_VERSION" != "latest" && (! "$DASHARR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$DASHARR_VERSION" == *".."*) ]]; then
  msg_error "Invalid DASHARR_VERSION value: $DASHARR_VERSION"
  exit 1
fi

dasharr_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DASHARR_ENV_FILE" 2>/dev/null | tail -n 1
}

dasharr_env_host() {
  local host=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    host="$(dasharr_env_value DASHARR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$DASHARR_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

dasharr_env_port() {
  local port=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    port="$(dasharr_env_value DASHARR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$DASHARR_PORT" ;;
  *) ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$DASHARR_PORT"
  fi
  printf '%s\n' "$port"
}

dasharr_probe_host() {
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

dasharr_probe_url() {
  local host port
  host="$(dasharr_probe_host "$(dasharr_env_host)")"
  port="$(dasharr_env_port)"
  case "$host" in
  127.0.0.1)
    printf '%s\n' "http://127.0.0.1:${port}/"
    ;;
  *)
    printf '%s\n' "${host}:${port}/"
    ;;
  esac
}

dasharr_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "$DASHARR_OK" ]]
}

dasharr_wait_for_http() {
  local probe_url deadline
  probe_url="$(dasharr_probe_url)"
  deadline=$((SECONDS + DASHARR_PROBE_DEADLINE))
  while ((SECONDS < deadline)); do
    if dasharr_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

dasharr_write_env_file() {
  local db_password="$1" api_key="$2"
  mkdir -p "$DASHARR_ROOT"
  (
    umask 077
    {
      printf '# Dasharr service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart dasharr\n'
      printf '# DATABASE_URL and API_KEY are generated at install time and preserved\n'
      printf '# across reinstalls/updates; rotating them breaks the database role or\n'
      printf '# the web UI login secret. API_KEY is sent as the api-key header and\n'
      printf '# used to log in to the web UI; treat it as the Dasharr password.\n'
      printf 'DATABASE_URL=postgresql://dasharr:%s@127.0.0.1:5432/dasharr\n' "$db_password"
      printf 'API_KEY=%s\n' "$api_key"
      printf 'DASHARR_HOST=%s\n' "$DASHARR_HOST"
      printf 'DASHARR_PORT=%s\n' "$DASHARR_PORT"
      printf 'DASHARR_BACKEND_PORT=%s\n' "$DASHARR_BACKEND_PORT"
      printf 'DASHARR_VAR=%s\n' "$DASHARR_VAR"
      printf 'ENV=Docker\n'
    } >"$DASHARR_ENV_FILE"
  )
  chmod 600 "$DASHARR_ENV_FILE"
}

dasharr_seed_env_file() {
  local db_password="$1" api_key="$2"
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    chmod 600 "$DASHARR_ENV_FILE"
    msg_info "Existing ${DASHARR_ENV_FILE} preserved; secrets not regenerated"
    return 0
  fi
  dasharr_write_env_file "$db_password" "$api_key"
  msg_ok "Generated Dasharr secrets into ${DASHARR_ENV_FILE} (mode 0600, never printed)"
}

dasharr_resolve_tag() {
  if [[ "$DASHARR_VERSION" != "latest" ]]; then
    printf '%s\n' "$DASHARR_VERSION"
    return 0
  fi
  local tag=""
  tag="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/Arcadia-Solutions/Dasharr/releases/latest" | jq -r '.tag_name // empty')" || return 1
  if [[ ! "$tag" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,63}$ || "$tag" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$tag"
}

dasharr_write_launcher() {
  local launcher_path="$1" app_version="$2"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

DASHARR_VERSION="__VERSION__"
DASHARR_NGINX="nginx"
DASHARR_VAR_DEFAULT="/opt/dasharr/var/dasharr"

dasharr_usage() {
  cat <<'USAGE'
Usage: dasharr [command]

  (no command)  run the frontend (nginx) and the Rust backend together
  backend       run only the Rust API backend (loopback DASHARR_BACKEND_PORT, default 18031)
  frontend      run only the nginx frontend (DASHARR_HOST/DASHARR_PORT, default 127.0.0.1/18030)
  -h, --help    show this help
  --version     print the installed Dasharr version
USAGE
}

case "${1:-}" in
-h | --help)
  dasharr_usage
  exit 0
  ;;
--version)
  printf 'dasharr %s (upstream Arcadia-Solutions/Dasharr %s)\n' \
    "$DASHARR_VERSION" "$DASHARR_VERSION"
  exit 0
  ;;
"") MODE="all" ;;
backend | frontend) MODE="$1" ;;
*)
  printf 'dasharr: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac

DASHARR_LIBEXEC="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
DASHARR_VAR="${DASHARR_VAR:-$DASHARR_VAR_DEFAULT}"
DASHARR_HOST="${DASHARR_HOST:-127.0.0.1}"
DASHARR_PORT="${DASHARR_PORT:-18030}"
DASHARR_BACKEND_PORT="${DASHARR_BACKEND_PORT:-18031}"

if [[ ! "$DASHARR_BACKEND_PORT" =~ ^[0-9]+$ ]] \
  || [[ ! "$DASHARR_PORT" =~ ^[0-9]+$ ]] \
  || [[ ! "$DASHARR_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'dasharr: error: invalid DASHARR_HOST/DASHARR_PORT/DASHARR_BACKEND_PORT\n' >&2
  exit 1
fi

if [[ "$MODE" != "frontend" ]]; then
  export ENV="${ENV:-Docker}"
  export WEB_SERVER_PORT="$DASHARR_BACKEND_PORT"
fi

dasharr_start_backend() {
  exec "$DASHARR_LIBEXEC/dasharr-backend"
}

dasharr_start_frontend() {
  set -e
  local run_dir="$DASHARR_VAR/run/nginx"
  mkdir -p "$run_dir/logs" "$run_dir/tmp/client_body" \
    "$run_dir/tmp/proxy" "$run_dir/tmp/fastcgi" \
    "$run_dir/tmp/uwsgi" "$run_dir/tmp/scgi"
  run_dir="$(cd -- "$run_dir" && pwd -P)"
  cp "$DASHARR_LIBEXEC/nginx-mime.types" "$run_dir/mime.types"
  cat >"$run_dir/nginx.conf" <<EOF
pid "$run_dir/nginx.pid";
error_log "$run_dir/logs/error.log";
worker_processes 1;
events { worker_connections 1024; }
http {
    access_log "$run_dir/logs/access.log";
    client_body_temp_path "$run_dir/tmp/client_body";
    proxy_temp_path "$run_dir/tmp/proxy";
    fastcgi_temp_path "$run_dir/tmp/fastcgi";
    uwsgi_temp_path "$run_dir/tmp/uwsgi";
    scgi_temp_path "$run_dir/tmp/scgi";
    include "$run_dir/mime.types";
    default_type application/octet-stream;
    sendfile on;
    server {
        listen ${DASHARR_HOST}:${DASHARR_PORT};
        server_name localhost;
        root "$DASHARR_LIBEXEC/frontend";
        index index.html;
        location / { try_files \$uri /index.html; }
        location /api/ {
            proxy_pass http://127.0.0.1:${DASHARR_BACKEND_PORT};
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
        }
        location ~ \.css\$ { add_header Content-Type text/css; }
        location ~ \.js\$ { add_header Content-Type application/javascript; }
        location ~* \.(?:ico|css|js|gif|jpe?g|png|woff2?|eot|ttf|svg)\$ {
            expires 6M;
            access_log off;
            add_header Cache-Control "public";
        }
    }
}
EOF
  exec "$DASHARR_NGINX" -c "$run_dir/nginx.conf" -p "$run_dir" -g 'daemon off;'
}

case "$MODE" in
backend) dasharr_start_backend ;;
frontend) dasharr_start_frontend ;;
all)
  backend_pid=""
  frontend_pid=""
  done_dir="$(mktemp -d "${TMPDIR:-/tmp}/dasharr-done.XXXXXX")" || exit 1
  done_fifo="$done_dir/fifo"
  mkfifo "$done_fifo" || exit 1
  # shellcheck disable=SC2329
  dasharr_cleanup() {
    local pid job_pids pids=""
    job_pids="$(jobs -p)"
    # shellcheck disable=SC2086
    for pid in "$backend_pid" "$frontend_pid" $job_pids; do
      [[ -n "$pid" ]] || continue
      case " $pids " in
      *" $pid "*) continue ;;
      *) ;;
      esac
      pids="${pids:+$pids }$pid"
      kill "$pid" 2>/dev/null || true
    done
    for pid in $pids; do
      wait "$pid" 2>/dev/null || true
    done
    if [[ -n "${done_dir:-}" ]]; then
      rm -f -- "$done_dir/fifo" 2>/dev/null || true
      rmdir -- "$done_dir" 2>/dev/null || true
    fi
  }
  trap dasharr_cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  # shellcheck disable=SC2329
  dasharr_watcher_cleanup() {
    local pid job_pids pids=""
    job_pids="$(jobs -p)"
    # shellcheck disable=SC2086
    for pid in "${dasharr_comp:-}" $job_pids; do
      [[ -n "$pid" ]] || continue
      case " $pids " in
      *" $pid "*) continue ;;
      *) ;;
      esac
      pids="${pids:+$pids }$pid"
      kill "$pid" 2>/dev/null || true
    done
    for pid in $pids; do
      wait "$pid" 2>/dev/null || true
    done
  }
  set +e
  (
    trap dasharr_watcher_cleanup EXIT
    dasharr_start_backend &
    dasharr_comp=$!
    wait "$dasharr_comp"
    rc=$?
    dasharr_comp=""
    echo "backend $rc" >"$done_fifo"
  ) &
  backend_pid=$!
  (
    trap dasharr_watcher_cleanup EXIT
    dasharr_start_frontend &
    dasharr_comp=$!
    wait "$dasharr_comp"
    rc=$?
    dasharr_comp=""
    echo "frontend $rc" >"$done_fifo"
  ) &
  frontend_pid=$!
  first_kind=""
  first_rc=""
  read -r first_kind first_rc <"$done_fifo"
  case "$first_rc" in
  '' | *[!0-9]*) first_rc=1 ;;
  *) ;;
  esac
  kill "$backend_pid" "$frontend_pid" 2>/dev/null || true
  wait "$backend_pid" 2>/dev/null || true
  wait "$frontend_pid" 2>/dev/null || true
  set -e
  rm -f -- "$done_fifo"
  rmdir -- "$done_dir" 2>/dev/null || true
  trap - EXIT INT TERM
  exit "$first_rc"
  ;;
*)
  exit 2
  ;;
esac
EOS
  sed -i "s|__VERSION__|${app_version}|g" "$launcher_path"
  chmod 0755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  jq \
  libssl-dev \
  libssl3t64 \
  nginx \
  openssl \
  pkg-config \
  python3 \
  unzip
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install"
  exit 1
fi
msg_ok "Installed Dependencies"

msg_info "Installing Node.js and Rust build toolchains"
NODE_VERSION="24" setup_nodejs
setup_rust
export PATH="/root/.cargo/bin:${PATH}"
msg_ok "Installed Node.js ($(node -v)) and Rust ($(rustc --version | awk '{print $2}'))"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Resolving Dasharr release version"
TARGET_TAG="$(dasharr_resolve_tag)" || {
  msg_error "Failed to resolve Dasharr release version"
  exit 1
}
TARGET_VERSION="${TARGET_TAG#v}"
msg_ok "Resolved Dasharr ${TARGET_TAG}"

msg_info "Building Dasharr ${TARGET_TAG} natively"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/Arcadia-Solutions/Dasharr/archive/refs/tags/${TARGET_TAG}.tar.gz"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Dasharr source from ${ARCHIVE_URL}"
  exit 1
}
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/swagger-ui.zip" "$SWAGGER_UI_URL" || {
  msg_error "Failed to download Swagger UI archive"
  exit 1
}
if ! printf '%s  %s\n' "$SWAGGER_UI_SHA256" "${BUILD_TMP}/swagger-ui.zip" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Swagger UI archive checksum mismatch"
  exit 1
fi

mkdir -p "${BUILD_TMP}/src" "${BUILD_TMP}/home" "${BUILD_TMP}/cargo-root"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

RELEASE_DIR="${DASHARR_RELEASES_DIR}/${TARGET_VERSION}"
STAGING_DIR="${RELEASE_DIR}.staging"
LIBEXEC_DIR="${STAGING_DIR}/libexec"
rm -rf "$STAGING_DIR"
mkdir -p "${STAGING_DIR}/bin" "${LIBEXEC_DIR}/frontend"

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  export CI=true
  cd "${BUILD_TMP}/src/frontend"
  $STD npm ci --no-audit --no-fund --maxsockets 1 --fetch-retries=5 \
    --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD npx vite build
)
cp -a "${BUILD_TMP}/src/frontend/dist/." "${LIBEXEC_DIR}/frontend/"

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  export SQLX_OFFLINE=true
  export SWAGGER_UI_DOWNLOAD_URL="file://${BUILD_TMP}/swagger-ui.zip"
  cd "${BUILD_TMP}/src"
  $STD cargo install --locked --root "${BUILD_TMP}/cargo-root" --path backend
)
if [[ ! -x "${BUILD_TMP}/cargo-root/bin/dasharr" ]]; then
  msg_error "Dasharr backend binary missing after cargo install"
  exit 1
fi
install -m 0755 "${BUILD_TMP}/cargo-root/bin/dasharr" "${LIBEXEC_DIR}/dasharr-backend"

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
    application/pdf pdf;
    application/octet-stream bin exe dll deb dmg iso img msi;
    image/gif gif;
    image/jpeg jpeg jpg;
    image/png png;
    image/svg+xml svg;
    image/webp webp;
    image/x-icon ico;
    image/avif avif;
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

dasharr_write_launcher "${LIBEXEC_DIR}/dasharr" "$TARGET_VERSION"
ln -s ../libexec/dasharr "${STAGING_DIR}/bin/dasharr"

rm -rf "$RELEASE_DIR"
mv "$STAGING_DIR" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$DASHARR_CURRENT"
ln -sf "$DASHARR_LAUNCHER" "$DASHARR_BIN"
msg_ok "Installed Dasharr ${TARGET_VERSION} ($("$DASHARR_BIN" --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Dasharr state directory"
mkdir -p "$DASHARR_VAR"
chmod 700 "$DASHARR_VAR"
msg_ok "Created state directory"

msg_info "Seeding Dasharr service environment and PostgreSQL database"
if [[ -s "$DASHARR_ENV_FILE" ]]; then
  dasharr_seed_env_file "" ""
else
  dasharr_db_password="$(openssl rand -hex 32)"
  dasharr_api_key="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$DASHARR_DB_CREDS_FILE"
  )
  PG_DB_NAME="dasharr" PG_DB_USER="dasharr" PG_DB_PASS="$dasharr_db_password" PG_DB_CREDS_FILE="$DASHARR_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$DASHARR_DB_CREDS_FILE"
  dasharr_seed_env_file "$dasharr_db_password" "$dasharr_api_key"
  unset dasharr_db_password dasharr_api_key
fi
chmod 600 "$DASHARR_ENV_FILE"

if [[ ! -s "$DASHARR_CREDS_FILE" ]]; then
  (
    umask 077
    : >"$DASHARR_CREDS_FILE"
  )
fi
if ! grep -q '^API_KEY=' "$DASHARR_CREDS_FILE" 2>/dev/null; then
  ops_database_url="$(dasharr_env_value DATABASE_URL)"
  ops_api_key="$(dasharr_env_value API_KEY)"
  (
    umask 077
    {
      printf '# Dasharr operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: API_KEY is the web UI login password.\n'
      printf '# The same values live in %s (mode 0600).\n' "$DASHARR_ENV_FILE"
      printf 'DATABASE_URL=%s\n' "$ops_database_url"
      printf 'API_KEY=%s\n' "$ops_api_key"
    } >>"$DASHARR_CREDS_FILE"
  )
  unset ops_database_url ops_api_key
  msg_ok "Wrote operator credentials to ${DASHARR_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$DASHARR_CREDS_FILE"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/dasharr.service
[Unit]
Description=Dasharr private tracker usage dashboard (nginx + Rust backend)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
EnvironmentFile=${DASHARR_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${DASHARR_BIN}
WorkingDirectory=${DASHARR_ROOT}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q "$DASHARR_SERVICE"
systemctl restart "$DASHARR_SERVICE"
msg_ok "Created Service"

msg_info "Waiting for Dasharr health probe"
if ! dasharr_wait_for_http; then
  msg_error "Dasharr did not pass the HTTP probe within ${DASHARR_PROBE_DEADLINE} seconds on $(dasharr_env_host):$(dasharr_env_port). Check: journalctl -u ${DASHARR_SERVICE}"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$DASHARR_VERSION_FILE"
msg_ok "Dasharr health probe passed"

case "$(dasharr_env_host)" in
127.* | localhost)
  msg_info "Note: Dasharr binds loopback ($(dasharr_env_host):$(dasharr_env_port)) in plain HTTP. For LAN or public use set DASHARR_HOST/DASHARR_PORT in ${DASHARR_ENV_FILE}, put a TLS reverse proxy on your public hostname in front, and restart: systemctl restart ${DASHARR_SERVICE}. Do not expose the plain-HTTP bind raw to the internet."
  ;;
*)
  msg_info "Warning: Dasharr binds $(dasharr_env_host):$(dasharr_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: API_KEY is the web UI login secret (sent as the api-key header) and there are no default credentials; read the generated API_KEY from ${DASHARR_CREDS_FILE} or ${DASHARR_ENV_FILE}, then add your private trackers and indexer credentials in the web UI after first start (stored in PostgreSQL)."

motd_ssh
customize
cleanup_lxc

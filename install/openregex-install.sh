#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SunneV/OpenRegex

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenRegex settings. All values can be preset for unattended installs.
#   OPENREGEX_VERSION       Commit SHA, branch, or "latest" on
#                           SunneV/OpenRegex (default: latest on main)
#   OPENREGEX_HOST          Frontend bind written to the env file
#                           (default: var_openregex_host from the ct
#                           script, else 127.0.0.1. Set 0.0.0.0 or a LAN
#                           address only behind a TLS reverse proxy: the
#                           frontend speaks plain HTTP.)
#   OPENREGEX_PORT          Frontend listen port (default:
#                           var_openregex_port from the ct script, else
#                           18021; upstream Docker default is 5000)
#   OPENREGEX_BACKEND_PORT  Internal loopback backend port the nginx
#                           frontend proxies /api to (default: 18022;
#                           the launcher always binds backend to 127.0.0.1)
#   OPENREGEX_REDIS_PORT    Loopback port for the in-container Redis
#                           (default: 6379; bound to 127.0.0.1 only)
# Installs SunneV/OpenRegex natively from GitHub: builds the Vite/React
# frontend with Node.js 24, provisions CPython 3.14 and backend/worker
# dependencies via uv, installs nginx and loopback-only redis-server via apt
# (with a generated requirepass stored mode 0600 in openregex.env and
# /etc/redis/redis.conf), and runs the native /usr/local/bin/openregex
# launcher under systemd. Only the Python regex worker (python3.14_re and
# python3.14_regex) is bundled; the other upstream workers remain external
# container images that can register on REDIS_URL.
OPENREGEX_VERSION="${OPENREGEX_VERSION:-latest}"
OPENREGEX_HOST="${OPENREGEX_HOST:-${var_openregex_host:-127.0.0.1}}"
OPENREGEX_PORT="${OPENREGEX_PORT:-${var_openregex_port:-18021}}"
OPENREGEX_BACKEND_PORT="${OPENREGEX_BACKEND_PORT:-18022}"
OPENREGEX_REDIS_PORT="${OPENREGEX_REDIS_PORT:-6379}"
OPENREGEX_BRANCH="main"
OPENREGEX_FALLBACK_COMMIT="65d5233ce59aec6eb501457a105b413ba1ad4922"
OPENREGEX_FALLBACK_SHA256="ddc9dd367622ef38bb1cdc6af76fab0fc4b2f37bc646038f1d6615535e92e6fb"
OPENREGEX_DIR="/opt/openregex"
OPENREGEX_APP_DIR="/opt/openregex/app"
OPENREGEX_VAR_DIR="/opt/openregex/var/openregex"
OPENREGEX_ENV_FILE="/opt/openregex/openregex.env"
OPENREGEX_VERSION_FILE="/opt/openregex/.version"
OPENREGEX_REDIS_CONF="/etc/redis/redis.conf"

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

openregex_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *) ;;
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

openregex_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! openregex_port_valid OPENREGEX_PORT "$OPENREGEX_PORT"; then
  exit 1
fi
if ! openregex_port_valid OPENREGEX_BACKEND_PORT "$OPENREGEX_BACKEND_PORT"; then
  exit 1
fi
if ! openregex_port_valid OPENREGEX_REDIS_PORT "$OPENREGEX_REDIS_PORT"; then
  exit 1
fi
if ((OPENREGEX_PORT == OPENREGEX_BACKEND_PORT || OPENREGEX_PORT == OPENREGEX_REDIS_PORT || OPENREGEX_BACKEND_PORT == OPENREGEX_REDIS_PORT)); then
  msg_error "OPENREGEX_PORT, OPENREGEX_BACKEND_PORT, and OPENREGEX_REDIS_PORT must all differ (got frontend $OPENREGEX_PORT, backend $OPENREGEX_BACKEND_PORT, redis $OPENREGEX_REDIS_PORT)"
  exit 1
fi
if ! openregex_host_valid "$OPENREGEX_HOST"; then
  msg_error "Invalid OPENREGEX_HOST value: $OPENREGEX_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ -z "$OPENREGEX_VERSION" || ! "$OPENREGEX_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$OPENREGEX_VERSION" == *".."* ]]; then
  msg_error "Invalid OPENREGEX_VERSION value: $OPENREGEX_VERSION"
  exit 1
fi

openregex_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENREGEX_ENV_FILE" 2>/dev/null | tail -n 1
}

openregex_redis_password_from_url() {
  local url="$1"
  printf '%s' "$url" | sed -n 's|^redis://:\([0-9a-f]\{64\}\)@127\.0\.0\.1:[0-9]*\/0$|\1|p'
}

openregex_env_port() {
  local port=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    port="$(openregex_env_value OPENREGEX_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OPENREGEX_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$OPENREGEX_PORT"
  fi
  printf '%s\n' "$port"
}

openregex_env_host() {
  local host=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    host="$(openregex_env_value OPENREGEX_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$OPENREGEX_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

openregex_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

openregex_wait_for_health() {
  local probe_host port deadline body engines
  probe_host="$(openregex_probe_host "$(openregex_env_host)")"
  port="$(openregex_env_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    body="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/health" 2>/dev/null || true)"
    case "$body" in
    *'"status": "healthy"'* | *'"status":"healthy"'*)
      engines="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/engines" 2>/dev/null || true)"
      case "$engines" in
      *python3.14_re*) return 0 ;;
      *) ;;
      esac
      ;;
    *) ;;
    esac
    sleep 3
  done
  return 1
}

openregex_wait_for_redis() {
  local password="$1" deadline pong
  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    pong="$(REDISCLI_AUTH="$password" redis-cli -h 127.0.0.1 -p "$OPENREGEX_REDIS_PORT" ping 2>/dev/null || true)"
    if [[ "$pong" == *"PONG"* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

openregex_configure_redis() {
  local password="$1"
  if [[ ! -s "$OPENREGEX_REDIS_CONF" ]]; then
    msg_error "Redis config not found at ${OPENREGEX_REDIS_CONF}; refusing to guess its layout."
    return 1
  fi
  sed -i \
    -e '/^[[:space:]]*bind[[:space:]]/d' \
    -e '/^[[:space:]]*port[[:space:]]/d' \
    -e '/^[[:space:]]*protected-mode[[:space:]]/d' \
    -e '/^[[:space:]]*requirepass[[:space:]]/d' \
    "$OPENREGEX_REDIS_CONF"
  {
    printf 'bind 127.0.0.1\n'
    printf 'port %s\n' "$OPENREGEX_REDIS_PORT"
    printf 'protected-mode yes\n'
    printf 'requirepass %s\n' "$password"
  } >>"$OPENREGEX_REDIS_CONF"
  chown redis:redis "$OPENREGEX_REDIS_CONF"
  chmod 600 "$OPENREGEX_REDIS_CONF"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  openssl \
  redis-server
msg_ok "Installed Dependencies"

# Disable Debian's default nginx site so only the OpenRegex frontend binds.
systemctl disable --now nginx >/dev/null 2>&1 || true

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
msg_ok "Installed Node.js 24 ($(node -v))"

msg_info "Installing CPython 3.14 via uv"
PYTHON_VERSION="3.14" setup_uv
openregex_python_bin="$(uv python find 3.14 2>/dev/null || true)"
if [[ -z "$openregex_python_bin" || ! -x "$openregex_python_bin" ]]; then
  msg_error "CPython 3.14 not found after setup_uv (uv python find 3.14 returned: ${openregex_python_bin:-empty})."
  exit 1
fi
ln -sf "$openregex_python_bin" /usr/local/bin/python3.14
unset openregex_python_bin
openregex_python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$openregex_python_minor" != "3.14" ]]; then
  msg_error "OpenRegex requires CPython 3.14.x (found: ${openregex_python_minor:-none})."
  exit 1
fi
unset openregex_python_minor
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install."
  exit 1
fi
msg_ok "Installed CPython 3.14 ($(python3.14 --version 2>/dev/null)) and nginx"

msg_info "Downloading and building OpenRegex from SunneV/OpenRegex"
openregex_ref="$OPENREGEX_VERSION"
if [[ "$openregex_ref" == "latest" ]]; then
  openregex_ref="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/SunneV/OpenRegex/commits/${OPENREGEX_BRANCH}" | jq -r '.sha // empty' || true)"
  if [[ -z "$openregex_ref" ]]; then
    openregex_ref="$OPENREGEX_FALLBACK_COMMIT"
  fi
fi
openregex_tmpdir="$(mktemp -d)"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 120 \
  -o "${openregex_tmpdir}/openregex.tar.gz" "https://github.com/SunneV/OpenRegex/archive/${openregex_ref}.tar.gz"; then
  rm -rf "$openregex_tmpdir"
  msg_error "Failed to download SunneV/OpenRegex (${openregex_ref})."
  exit 1
fi
if [[ "$openregex_ref" == "$OPENREGEX_FALLBACK_COMMIT" ]]; then
  openregex_got_sha="$(sha256sum "${openregex_tmpdir}/openregex.tar.gz" | awk '{print $1}')"
  if [[ "$openregex_got_sha" != "$OPENREGEX_FALLBACK_SHA256" ]]; then
    rm -rf "$openregex_tmpdir"
    msg_error "SHA256 mismatch for SunneV/OpenRegex ${openregex_ref}."
    exit 1
  fi
  unset openregex_got_sha
fi
mkdir -p "${openregex_tmpdir}/src"
if ! tar -xzf "${openregex_tmpdir}/openregex.tar.gz" --strip-components=1 -C "${openregex_tmpdir}/src"; then
  rm -rf "$openregex_tmpdir"
  msg_error "Failed to extract SunneV/OpenRegex archive."
  exit 1
fi

openregex_frontend_src="${openregex_tmpdir}/src/apps/openregex-frontend"
if [[ ! -d "$openregex_frontend_src" || ! -d "${openregex_tmpdir}/src/apps/openregex-backend/src" ]]; then
  rm -rf "$openregex_tmpdir"
  msg_error "Downloaded SunneV/OpenRegex archive is missing expected apps/ directories."
  exit 1
fi
for openregex_doc in TERMS.md NOTICE LICENSE THIRD-PARTY-LICENSES.md; do
  if [[ -f "${openregex_tmpdir}/src/${openregex_doc}" ]]; then
    mkdir -p "${openregex_frontend_src}/public"
    cp -f "${openregex_tmpdir}/src/${openregex_doc}" "${openregex_frontend_src}/public/${openregex_doc}"
  fi
done
unset openregex_doc

openregex_fe_ver="$(jq -r '.version // "2.3.0"' "${openregex_frontend_src}/package.json" 2>/dev/null || printf '2.3.0')"
openregex_be_ver="$(sed -n 's/^version = "\(.*\)"/\1/p' "${openregex_tmpdir}/src/apps/openregex-backend/pyproject.toml" 2>/dev/null | head -n 1 || printf '2.3.1')"
openregex_wp_ver="$(sed -n 's/^version = "\(.*\)"/\1/p' "${openregex_tmpdir}/src/workers/worker-python/pyproject.toml" 2>/dev/null | head -n 1 || printf '1.2.0')"

(
  cd "$openregex_frontend_src"
  export VITE_APP_VERSION="$openregex_fe_ver"
  export VITE_APP_RELEASE_DATE="Unreleased"
  export VITE_APP_TERMS=""
  export ROBOTS_META="noindex, nofollow"
  $STD npm install --no-audit --no-fund
  $STD npm run build
)
if [[ ! -f "${openregex_frontend_src}/dist/index.html" ]]; then
  rm -rf "$openregex_tmpdir"
  msg_error "OpenRegex frontend build failed (dist/index.html missing)."
  exit 1
fi

install -d -m 0755 "$OPENREGEX_DIR"
rm -rf "$OPENREGEX_APP_DIR"
install -d -m 0755 "${OPENREGEX_APP_DIR}/frontend" "${OPENREGEX_APP_DIR}/backend" "${OPENREGEX_APP_DIR}/libs" "${OPENREGEX_APP_DIR}/worker-python"
cp -r "${openregex_frontend_src}/dist/." "${OPENREGEX_APP_DIR}/frontend/"
cp -r "${openregex_tmpdir}/src/apps/openregex-backend/src/." "${OPENREGEX_APP_DIR}/backend/"
cp -r "${openregex_tmpdir}/src/libs/python-shared/src/." "${OPENREGEX_APP_DIR}/libs/"
cp -r "${openregex_tmpdir}/src/workers/worker-python/src/." "${OPENREGEX_APP_DIR}/worker-python/"

$STD uv venv --python /usr/local/bin/python3.14 --clear "${OPENREGEX_APP_DIR}/venv"
$STD uv pip install --python "${OPENREGEX_APP_DIR}/venv/bin/python" \
  fastapi uvicorn redis "pydantic>=2.0.0" regex

cat <<EOF >"${OPENREGEX_APP_DIR}/versions.env"
OPENREGEX_BACKEND_VERSION=${openregex_be_ver}
OPENREGEX_FRONTEND_VERSION=${openregex_fe_ver}
OPENREGEX_WORKER_PYTHON_VERSION=${openregex_wp_ver}
EOF
rm -rf "$openregex_tmpdir"
printf '%s\n' "$openregex_ref" >"$OPENREGEX_VERSION_FILE"
unset openregex_tmpdir openregex_frontend_src openregex_fe_ver openregex_be_ver openregex_wp_ver
msg_ok "Built and installed OpenRegex (${openregex_ref:0:12})"

cat <<'MIME' >"${OPENREGEX_DIR}/nginx-mime.types"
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

msg_info "Installing native OpenRegex launcher"
cat <<'LAUNCHER' >/usr/local/bin/openregex
#!/usr/bin/env bash
set -euo pipefail

OPENREGEX_DIR="/opt/openregex"
OPENREGEX_APP_DIR="/opt/openregex/app"
OPENREGEX_PYTHON="${OPENREGEX_APP_DIR}/venv/bin/python"
OPENREGEX_NGINX="nginx"
OPENREGEX_VAR="${OPENREGEX_VAR:-/opt/openregex/var/openregex}"
OPENREGEX_VERSION_FILE="/opt/openregex/.version"

if [[ -f "${OPENREGEX_APP_DIR}/versions.env" ]]; then
  # shellcheck disable=SC1091
  source "${OPENREGEX_APP_DIR}/versions.env"
fi
OPENREGEX_BACKEND_VERSION="${OPENREGEX_BACKEND_VERSION:-2.3.1}"
OPENREGEX_FRONTEND_VERSION="${OPENREGEX_FRONTEND_VERSION:-2.3.0}"
OPENREGEX_WORKER_PYTHON_VERSION="${OPENREGEX_WORKER_PYTHON_VERSION:-1.2.0}"

openregex_usage() {
  cat <<'USAGE'
Usage: openregex [command]

  (no command)  run the frontend (nginx), backend, and Python worker together
  backend       run only the FastAPI backend (uvicorn)
  worker        run only the Python regex worker (python3.14_re and python3.14_regex)
  frontend      run only the nginx frontend (serves the UI and proxies /api)
USAGE
}

case "${1:-}" in
-h | --help)
  openregex_usage
  exit 0
  ;;
--version)
  ver="$(cat "$OPENREGEX_VERSION_FILE" 2>/dev/null || printf 'unknown')"
  printf 'openregex %s (backend %s, frontend %s, worker-python %s)\n' \
    "$ver" "$OPENREGEX_BACKEND_VERSION" "$OPENREGEX_FRONTEND_VERSION" "$OPENREGEX_WORKER_PYTHON_VERSION"
  exit 0
  ;;
"") MODE="all" ;;
backend | worker | frontend) MODE="$1" ;;
*)
  printf 'openregex: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac

if [[ "$MODE" != "frontend" ]]; then
  OPENREGEX_PYTHON_VERSION="$("$OPENREGEX_PYTHON" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  if [[ "$OPENREGEX_PYTHON_VERSION" != "3.14" ]]; then
    printf 'openregex: error: requires CPython 3.14; found %s (%s).\n' \
      "${OPENREGEX_PYTHON_VERSION:-none}" "$OPENREGEX_PYTHON" >&2
    exit 1
  fi
  export PYTHONPATH="${OPENREGEX_APP_DIR}/backend:${OPENREGEX_APP_DIR}/libs:${OPENREGEX_APP_DIR}/worker-python${PYTHONPATH:+:$PYTHONPATH}"
  export APP_VERSION="${APP_VERSION:-$OPENREGEX_BACKEND_VERSION}"
  export APP_RELEASE_DATE="${APP_RELEASE_DATE:-Unreleased}"
  export WORKER_VERSION="${WORKER_VERSION:-$OPENREGEX_WORKER_PYTHON_VERSION}"
  export WORKER_RELEASE_DATE="${WORKER_RELEASE_DATE:-Unreleased}"
  export REDIS_URL="${REDIS_URL:-redis://127.0.0.1:6379}"
fi

OPENREGEX_BACKEND_PORT="${OPENREGEX_BACKEND_PORT:-18022}"
OPENREGEX_PORT="${OPENREGEX_PORT:-18021}"
OPENREGEX_HOST="${OPENREGEX_HOST:-127.0.0.1}"
if [[ ! "$OPENREGEX_BACKEND_PORT" =~ ^[0-9]+$ ]] ||
  [[ ! "$OPENREGEX_PORT" =~ ^[0-9]+$ ]] ||
  [[ ! "$OPENREGEX_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'openregex: error: invalid OPENREGEX_HOST/OPENREGEX_PORT/OPENREGEX_BACKEND_PORT\n' >&2
  exit 1
fi

openregex_start_backend() {
  exec "$OPENREGEX_PYTHON" -m uvicorn backend_runner:app \
    --host 127.0.0.1 --port "$OPENREGEX_BACKEND_PORT"
}

openregex_start_worker() {
  cd "${OPENREGEX_APP_DIR}/worker-python"
  exec "$OPENREGEX_PYTHON" worker_runner.py
}

openregex_start_frontend() {
  local run_dir="$OPENREGEX_VAR/run/nginx"
  mkdir -p "$run_dir/logs" "$run_dir/tmp/client_body" \
    "$run_dir/tmp/proxy" "$run_dir/tmp/fastcgi" \
    "$run_dir/tmp/uwsgi" "$run_dir/tmp/scgi"
  cp "${OPENREGEX_DIR}/nginx-mime.types" "$run_dir/mime.types"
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
        listen ${OPENREGEX_HOST}:${OPENREGEX_PORT};
        server_name localhost;
        root "${OPENREGEX_APP_DIR}/frontend";
        index index.html;
        location / { try_files \$uri \$uri/ /index.html; }
        location /api {
            proxy_pass http://127.0.0.1:${OPENREGEX_BACKEND_PORT};
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_read_timeout 600s;
            proxy_connect_timeout 600s;
            proxy_send_timeout 600s;
        }
        error_page 500 502 503 504 /50x.html;
        location = /50x.html { root "${OPENREGEX_APP_DIR}/frontend"; }
    }
}
EOF
  exec "$OPENREGEX_NGINX" -c "$run_dir/nginx.conf" -p "$run_dir" -g 'daemon off;'
}

case "$MODE" in
backend) openregex_start_backend ;;
worker) openregex_start_worker ;;
frontend) openregex_start_frontend ;;
all)
  backend_pid=""
  worker_pid=""
  frontend_pid=""
  # shellcheck disable=SC2329
  openregex_cleanup() {
    local pid job_pids
    job_pids="$(jobs -p)"
    # shellcheck disable=SC2086
    for pid in "$backend_pid" "$worker_pid" "$frontend_pid" $job_pids; do
      [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    done
  }
  trap openregex_cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  openregex_start_backend &
  backend_pid=$!
  openregex_start_worker &
  worker_pid=$!
  openregex_start_frontend &
  frontend_pid=$!
  set +e
  wait -n "$backend_pid" "$worker_pid" "$frontend_pid"
  rc=$?
  set -e
  kill "$backend_pid" "$worker_pid" "$frontend_pid" 2>/dev/null || true
  wait "$backend_pid" 2>/dev/null || true
  wait "$worker_pid" 2>/dev/null || true
  wait "$frontend_pid" 2>/dev/null || true
  trap - EXIT INT TERM
  exit "$rc"
  ;;
*)
  exit 2
  ;;
esac
LAUNCHER
chmod 0755 /usr/local/bin/openregex
msg_ok "Installed native OpenRegex launcher ($(/usr/local/bin/openregex --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating OpenRegex state directory"
mkdir -p "$OPENREGEX_VAR_DIR"
chmod 700 "$OPENREGEX_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding OpenRegex service environment"
if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
  openregex_redis_password="$(openregex_redis_password_from_url "$(openregex_env_value REDIS_URL)")"
  if [[ ! "$openregex_redis_password" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Existing ${OPENREGEX_ENV_FILE} has a REDIS_URL that does not match the generated-password shape this installer manages; fix REDIS_URL or remove the env file to re-seed."
    exit 1
  fi
  msg_info "Existing ${OPENREGEX_ENV_FILE} preserved; Redis password not regenerated"
else
  openregex_redis_password="$(openssl rand -hex 32)"
  (
    umask 077
    {
      printf 'OPENREGEX_HOST=%s\n' "$OPENREGEX_HOST"
      printf 'OPENREGEX_PORT=%s\n' "$OPENREGEX_PORT"
      printf 'OPENREGEX_BACKEND_PORT=%s\n' "$OPENREGEX_BACKEND_PORT"
      printf 'OPENREGEX_VAR=%s\n' "$OPENREGEX_VAR_DIR"
      printf 'REDIS_URL=redis://:%s@127.0.0.1:%s/0\n' "$openregex_redis_password" "$OPENREGEX_REDIS_PORT"
    } >"$OPENREGEX_ENV_FILE"
  )
  msg_ok "Generated Redis password into ${OPENREGEX_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OPENREGEX_ENV_FILE"

msg_info "Configuring loopback-only Redis"
openregex_configure_redis "$openregex_redis_password"
systemctl enable -q redis-server
systemctl restart redis-server
if ! openregex_wait_for_redis "$openregex_redis_password"; then
  msg_error "Redis did not answer PING within 60 seconds on 127.0.0.1:${OPENREGEX_REDIS_PORT}. Check: journalctl -u redis-server"
  unset openregex_redis_password
  exit 1
fi
unset openregex_redis_password
msg_ok "Redis is serving on loopback with the generated requirepass"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/openregex.service
[Unit]
Description=OpenRegex regex testing platform (frontend, backend, Python worker)
After=network-online.target redis-server.service
Wants=network-online.target redis-server.service

[Service]
Type=simple
EnvironmentFile=${OPENREGEX_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/openregex
WorkingDirectory=/opt/openregex
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q openregex
systemctl restart openregex
msg_ok "Created Service"

msg_info "Waiting for OpenRegex health probe"
if ! openregex_wait_for_health; then
  msg_error "OpenRegex did not pass the /api/health + /api/engines probe within 120 seconds on $(openregex_env_host):$(openregex_env_port). Check: journalctl -u openregex"
  exit 1
fi
msg_ok "OpenRegex health probe passed (backend healthy, Python worker registered)"

case "$(openregex_env_host)" in
127.* | localhost)
  msg_info "Note: the frontend binds loopback ($(openregex_env_host):$(openregex_env_port)). For LAN use set OPENREGEX_HOST/OPENREGEX_PORT in ${OPENREGEX_ENV_FILE}, put a TLS reverse proxy in front (the frontend has no TLS listener), and restart: systemctl restart openregex. The backend port stays loopback-only regardless."
  ;;
*)
  msg_info "Warning: the frontend binds $(openregex_env_host):$(openregex_env_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network. The backend port stays loopback-only regardless."
  ;;
esac
msg_info "Note: only the Python worker (python3.14_re, python3.14_regex) is bundled. The other twelve upstream regex workers, the PostgreSQL/MySQL-backed workers, and the optional AI worker are external sunnev/openregex-worker-* images that self-register on the same REDIS_URL."
msg_info "Note: the AI assistant endpoint stays disabled (upstream default). Enabling it also requires the external worker-ai image behind an LLM proxy; never put a real LLM_API_KEY in ${OPENREGEX_ENV_FILE}."

motd_ssh
customize
cleanup_lxc

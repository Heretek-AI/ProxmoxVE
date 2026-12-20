#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/WebODM/WebODM

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

WEBODM_DEFAULT_HOST="127.0.0.1"
WEBODM_DEFAULT_PORT="18145"
WEBODM_DEFAULT_VERSION="4.1.1"
WEBODM_ROOT="/opt/web-opendronemap"
WEBODM_ENV_FILE="${WEBODM_ROOT}/web-opendronemap.env"
WEBODM_VAR_DIR="${WEBODM_ROOT}/var"
WEBODM_DB_CREDS_FILE="/root/web-opendronemap-db-credentials.txt"
WEBODM_GITHUB_REPO="WebODM/WebODM"

webodm_host_valid() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  case "$host" in
    localhost|0.0.0.0) return 0 ;;
    *) ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    local IFS='.'
    local -a octets
    read -ra octets <<< "$host"
    local o
    for o in "${octets[@]}"; do
      [[ "$o" =~ ^[0-9]+$ ]] && (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
  fi
  return 1
}

webodm_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

webodm_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

webodm_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$WEBODM_ENV_FILE" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    local lhs="${line%%=*}"
    lhs="${lhs%"${lhs##*[![:space:]]}"}"
    [[ "$lhs" == "$key" ]] || continue
    local val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    found="$val"
  done < "$WEBODM_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

webodm_env_host() {
  local val
  val="$(webodm_env_value "WEBODM_HOST" || true)"
  if [[ -n "$val" ]] && webodm_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${WEBODM_HOST:-$WEBODM_DEFAULT_HOST}"
  fi
}

webodm_env_port() {
  local val
  val="$(webodm_env_value "WEBODM_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${WEBODM_PORT:-$WEBODM_DEFAULT_PORT}"
  fi
}

webodm_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|"") printf '127.0.0.1\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

webodm_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" =~ ^[23][0-9]{2}$ ]]
}

webodm_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(webodm_env_host)"
  port="$(webodm_env_port)"
  probe_host="$(webodm_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if webodm_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  WEBODM_HOST="${WEBODM_HOST:-${var_web_opendronemap_host:-$WEBODM_DEFAULT_HOST}}"
  WEBODM_PORT="${WEBODM_PORT:-${var_web_opendronemap_port:-$WEBODM_DEFAULT_PORT}}"
  WEBODM_VERSION="${WEBODM_VERSION:-$WEBODM_DEFAULT_VERSION}"

  if ! webodm_host_valid "$WEBODM_HOST"; then
    msg_error "Invalid WEBODM_HOST '${WEBODM_HOST}'"
    exit 1
  fi
  webodm_port_valid "WEBODM_PORT" "$WEBODM_PORT" || exit 1
  if ! webodm_version_valid "$WEBODM_VERSION"; then
    msg_error "Invalid WEBODM_VERSION '${WEBODM_VERSION}'"
    exit 1
  fi
  WEBODM_VERSION="${WEBODM_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    build-essential \
    ca-certificates \
    curl \
    ffmpeg \
    gdal-bin \
    gettext \
    jq \
    libgdal-dev \
    libimage-exiftool-perl \
    libproj-dev \
    nginx \
    openssl \
    pkg-config \
    proj-data \
    redis-server \
    zstd
  systemctl disable --now nginx.service >/dev/null 2>&1 || true
  msg_ok "Installed System Dependencies"

  NODE_VERSION="24" setup_nodejs
  PYTHON_VERSION="3.14" setup_uv

  msg_info "Installing PostgreSQL 18"
  PG_VERSION="18" setup_postgresql
  msg_ok "Installed PostgreSQL 18"

  msg_info "Seeding WebODM Secrets and Environment"
  install -d -m 0755 "$WEBODM_ROOT" "${WEBODM_ROOT}/app" "${WEBODM_ROOT}/bin"
  install -d -m 0700 "$WEBODM_VAR_DIR" "${WEBODM_VAR_DIR}/media" "${WEBODM_VAR_DIR}/web-opendronemap"
  if [[ -s "$WEBODM_ENV_FILE" ]]; then
    chmod 600 "$WEBODM_ENV_FILE"
    redis_pw="$(webodm_env_value "WO_REDIS_PASSWORD" || true)"
    msg_ok "Existing ${WEBODM_ENV_FILE} preserved; secrets not regenerated"
  else
    db_pw="$(openssl rand -hex 32)"
    secret_key="$(openssl rand -hex 32)"
    redis_pw="$(openssl rand -hex 32)"
    (
      umask 077
      : >"$WEBODM_DB_CREDS_FILE"
    )
    PG_DB_NAME="webodm" PG_DB_USER="webodm" PG_DB_PASS="$db_pw" PG_DB_CREDS_FILE="$WEBODM_DB_CREDS_FILE" setup_postgresql_db
    chmod 600 "$WEBODM_DB_CREDS_FILE"
    (
      umask 077
      cat >"$WEBODM_ENV_FILE" <<EOF
WEBODM_HOST=${WEBODM_HOST}
WEBODM_PORT=${WEBODM_PORT}
WEBODM_VAR=${WEBODM_VAR_DIR}
WEBODM_MEDIA_ROOT=${WEBODM_VAR_DIR}/media
WO_SECRET_KEY=${secret_key}
WO_DATABASE_HOST=127.0.0.1
WO_DATABASE_PORT=5432
WO_DATABASE_NAME=webodm
WO_DATABASE_USER=webodm
WO_DATABASE_PASSWORD=${db_pw}
WO_REDIS_PASSWORD=${redis_pw}
WO_BROKER=redis://:${redis_pw}@127.0.0.1:6379/0
WO_DEFAULT_NODES=0
WO_DEBUG=NO
EOF
    )
    chmod 600 "$WEBODM_ENV_FILE"
    msg_ok "Seeded ${WEBODM_ENV_FILE} and PostgreSQL 18 database"
  fi

  if [[ -n "${redis_pw:-}" ]]; then
    cat >/etc/redis/redis.conf.d-webodm.conf <<EOF
bind 127.0.0.1
port 6379
requirepass ${redis_pw}
EOF
    chmod 0640 /etc/redis/redis.conf.d-webodm.conf
    chown root:redis /etc/redis/redis.conf.d-webodm.conf 2>/dev/null || true
    if ! grep -q "redis.conf.d-webodm.conf" /etc/redis/redis.conf 2>/dev/null; then
      printf '\ninclude /etc/redis/redis.conf.d-webodm.conf\n' >> /etc/redis/redis.conf
    fi
  fi
  systemctl enable -q --now redis-server
  systemctl restart redis-server

  msg_info "Downloading WebODM ${WEBODM_VERSION}"
  tmp_tar="$(mktemp /tmp/webodm.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
    "https://github.com/${WEBODM_GITHUB_REPO}/archive/refs/tags/v${WEBODM_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 120 \
      "https://github.com/${WEBODM_GITHUB_REPO}/archive/refs/tags/${WEBODM_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${WEBODM_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded WebODM ${WEBODM_VERSION}"

  if [[ -f "${WEBODM_ROOT}/app/package.json" ]]; then
    msg_info "Building WebODM Frontend Assets"
    if ! (
      cd "${WEBODM_ROOT}/app"
      $STD npm install --no-audit --no-fund
      $STD npm install -g webpack@5.89.0 webpack-cli@5.1.4
      $STD webpack --mode production
    ); then
      msg_error "Failed to build WebODM frontend assets"
      exit 1
    fi
    msg_ok "Built Frontend Assets"
  fi

  msg_info "Creating Python 3.14 Virtual Environment"
  gdal_ver="$(gdal-config --version 2>/dev/null | cut -d. -f1-2 || true)"
  $STD uv venv --python 3.14 "${WEBODM_ROOT}/.venv"
  $STD uv pip install --python "${WEBODM_ROOT}/.venv/bin/python" \
    --no-binary rasterio,pyproj \
    -r "${WEBODM_ROOT}/app/requirements.txt" \
    ${gdal_ver:+"gdal[numpy]==${gdal_ver}.*"}
  msg_ok "Installed Python Dependencies"

  msg_info "Installing WebODM Launcher"
  cat >"${WEBODM_ROOT}/bin/web-opendronemap" <<EOF
#!/usr/bin/env bash
set -euo pipefail
WEBODM_ROOT="${WEBODM_ROOT}"
WEBODM_ENV_FILE="${WEBODM_ENV_FILE}"
WEBODM_DEFAULT_VAR="${WEBODM_VAR_DIR}"
EOF
  cat >>"${WEBODM_ROOT}/bin/web-opendronemap" <<'EOF'
if [[ -r "$WEBODM_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$WEBODM_ENV_FILE"
  set +a
fi

WEBODM_VAR="${WEBODM_VAR:-$WEBODM_DEFAULT_VAR}"
WEBODM_HOST="${WEBODM_HOST:-127.0.0.1}"
WEBODM_PORT="${WEBODM_PORT:-18145}"
export WO_MEDIA_ROOT="${WEBODM_MEDIA_ROOT:-${WEBODM_VAR}/media}"
export PATH="${WEBODM_ROOT}/.venv/bin:${PATH}"
install -d -m 0755 /run/web-opendronemap
install -d -m 0755 "$WEBODM_VAR" "$WO_MEDIA_ROOT"
install -d -m 0700 "${WEBODM_VAR}/web-opendronemap"
install -d -m 0755 "${WEBODM_ROOT}/app/app"
rm -rf "${WEBODM_ROOT}/app/app/media"
ln -sfn "$WO_MEDIA_ROOT" "${WEBODM_ROOT}/app/app/media"

PY="${WEBODM_ROOT}/.venv/bin/python"
cd "${WEBODM_ROOT}/app"

cmd="${1:-start}"
shift || true
case "$cmd" in
  migrate)
    "$PY" manage.py migrate --noinput
    "$PY" manage.py collectstatic --noinput
    ;;
  addnode)
    exec "$PY" manage.py addnode "$@"
    ;;
  start)
    "$PY" manage.py migrate --noinput
    "$PY" manage.py collectstatic --noinput
    cat >/run/web-opendronemap/nginx.conf <<NGINX
worker_processes auto;
pid /run/web-opendronemap/nginx.pid;
events { worker_connections 1024; }
http {
  include /etc/nginx/mime.types;
  default_type application/octet-stream;
  client_max_body_size 0;
  server {
    listen ${WEBODM_HOST}:${WEBODM_PORT};
    location /static/ { alias ${WEBODM_ROOT}/app/build/static/; }
    location /media/ { alias ${WO_MEDIA_ROOT}/; }
    location / {
      proxy_pass http://unix:/run/web-opendronemap/webodm.sock;
      proxy_set_header Host \$http_host;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
    }
  }
}
NGINX
    "${WEBODM_ROOT}/.venv/bin/celery" -A worker worker -l info &
    "${WEBODM_ROOT}/.venv/bin/celery" -A worker beat -l info &
    "$PY" manage.py syncgrids --watch &
    "${WEBODM_ROOT}/.venv/bin/gunicorn" --bind unix:/run/web-opendronemap/webodm.sock --workers 2 --timeout 120 webodm.wsgi:application &
    exec nginx -c /run/web-opendronemap/nginx.conf -g "daemon off;"
    ;;
  *)
    echo "Usage: web-opendronemap {start|migrate|addnode ...}" >&2
    exit 2
    ;;
esac
EOF
  chmod 0755 "${WEBODM_ROOT}/bin/web-opendronemap"
  ln -sf "${WEBODM_ROOT}/bin/web-opendronemap" /usr/local/bin/web-opendronemap
  /usr/local/bin/web-opendronemap migrate
  printf '%s\n' "$WEBODM_VERSION" > "${WEBODM_ROOT}/version.txt"
  msg_ok "Installed WebODM Launcher and ran initial migrations"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/web-opendronemap.service
[Unit]
Description=Web OpenDroneMap (WebODM)
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
EnvironmentFile=${WEBODM_ENV_FILE}
ExecStart=/usr/local/bin/web-opendronemap start
Restart=on-failure
RestartSec=5
UMask=0022

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q web-opendronemap
  systemctl restart web-opendronemap
  msg_ok "Created Systemd Service"

  msg_info "Waiting for WebODM Web UI"
  if ! webodm_wait_for_health; then
    msg_error "WebODM failed GET / probe within 180s"
    exit 1
  fi
  msg_ok "WebODM is healthy"

  motd_ssh
  customize
fi

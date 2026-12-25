#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OCSInventory-NG/OCSInventory-Server-Backend-Rework

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

OCS_INVENTORY_NG_BACKEND_REPO="OCSInventory-NG/OCSInventory-Server-Backend-Rework"
OCS_INVENTORY_NG_FRONTEND_REPO="OCSInventory-NG/OCSInventory-Server-Frontend-Rework"
OCS_INVENTORY_NG_VERSION="${OCS_INVENTORY_NG_VERSION:-latest}"
OCS_INVENTORY_NG_HOST="${OCS_INVENTORY_NG_HOST:-${var_ocs_inventory_ng_host:-127.0.0.1}}"
OCS_INVENTORY_NG_PORT="${OCS_INVENTORY_NG_PORT:-${var_ocs_inventory_ng_port:-18120}}"
OCS_INVENTORY_NG_PUBLIC_URL="${OCS_INVENTORY_NG_PUBLIC_URL:-}"
OCS_INVENTORY_NG_ENV_FILE="/opt/ocs-inventory-ng/ocs-inventory-ng.env"
OCS_INVENTORY_NG_VAR_DIR="/opt/ocs-inventory-ng/var"
OCS_INVENTORY_NG_APP_DIR="/opt/ocs-inventory-ng/app"
OCS_INVENTORY_NG_MIME_FILE="/opt/ocs-inventory-ng/nginx-mime.types"
OCS_INVENTORY_NG_VERSION_FILE="/opt/ocs-inventory-ng/version"
OCS_INVENTORY_NG_CREDS_FILE="/root/ocs-inventory-ng-credentials.txt"
OCS_INVENTORY_NG_SERVICE="ocs-inventory-ng"

ocs_inventory_ng_host_valid() {
  local host="$1" o1 o2 o3 o4 oct
  [[ "$host" == "localhost" || "$host" == "::1" ]] && return 0
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for oct in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$oct > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

ocs_inventory_ng_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: ${port}"
    return 1
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): ${port}"
    return 1
  fi
  return 0
}

if ! ocs_inventory_ng_port_valid OCS_INVENTORY_NG_PORT "$OCS_INVENTORY_NG_PORT"; then
  exit 1
fi
if ! ocs_inventory_ng_host_valid "$OCS_INVENTORY_NG_HOST"; then
  msg_error "Invalid OCS_INVENTORY_NG_HOST value: $OCS_INVENTORY_NG_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, localhost, or ::1)"
  exit 1
fi
if [[ "$OCS_INVENTORY_NG_VERSION" != "latest" && (! "$OCS_INVENTORY_NG_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$OCS_INVENTORY_NG_VERSION" == *".."*) ]]; then
  msg_error "Invalid OCS_INVENTORY_NG_VERSION value: $OCS_INVENTORY_NG_VERSION"
  exit 1
fi

if [[ -z "$OCS_INVENTORY_NG_PUBLIC_URL" ]]; then
  OCS_INVENTORY_NG_PUBLIC_URL="http://127.0.0.1:${OCS_INVENTORY_NG_PORT}"
fi
if [[ ! "$OCS_INVENTORY_NG_PUBLIC_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid OCS_INVENTORY_NG_PUBLIC_URL value: $OCS_INVENTORY_NG_PUBLIC_URL (expected a bare http(s) origin such as https://inventory.example.com, no path or trailing slash)"
  exit 1
fi

ocs_inventory_ng_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OCS_INVENTORY_NG_ENV_FILE" 2>/dev/null | tail -n 1
}

ocs_inventory_ng_env_host() {
  local host=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    host="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$OCS_INVENTORY_NG_HOST" ;;
  *)
    if [[ ! "$host" =~ ^(0\.0\.0\.0|localhost|::1|([0-9]{1,3}\.){3}[0-9]{1,3})$ ]]; then
      host="$OCS_INVENTORY_NG_HOST"
    fi
    ;;
  esac
  printf '%s\n' "$host"
}

ocs_inventory_ng_env_port() {
  local port=""
  if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    port="$(ocs_inventory_ng_env_value OCS_INVENTORY_NG_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$OCS_INVENTORY_NG_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$OCS_INVENTORY_NG_PORT"
  fi
  printf '%s\n' "$port"
}

ocs_inventory_ng_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

ocs_inventory_ng_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"API is online!"* ]]
}

ocs_inventory_ng_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(ocs_inventory_ng_probe_host "$(ocs_inventory_ng_env_host)")"
  port="$(ocs_inventory_ng_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api-check/"
    ;;
  *)
    probe_url="${probe_host}:${port}/api-check/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if ocs_inventory_ng_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

ocs_inventory_ng_patch_backend() {
  local backend_dir="$1"
  python3 - "$backend_dir" <<'PY'
import sys
from pathlib import Path

backend = Path(sys.argv[1])
settings_path = backend / "ocsinventory_backend" / "settings.py"
settings = settings_path.read_text(encoding="utf-8")
old_base = "BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))"
new_base = (
    old_base
    + "\nDATA_DIR = os.getenv(\"OCS_INVENTORY_NG_DATA_DIR\", BASE_DIR)"
)
if old_base in settings and "OCS_INVENTORY_NG_DATA_DIR" not in settings:
    settings = settings.replace(old_base, new_base, 1)
settings = settings.replace('f"{BASE_DIR}/logs/', 'f"{DATA_DIR}/logs/')
settings = settings.replace(
    'MEDIA_ROOT = os.path.join(BASE_DIR, "media")',
    'MEDIA_ROOT = os.path.join(DATA_DIR, "media")',
)
settings = settings.replace(
    'EXTENSIONS_DIR = Path(BASE_DIR) / "extensions"',
    'EXTENSIONS_DIR = Path(DATA_DIR) / "extensions"',
)
settings_path.write_text(settings, encoding="utf-8")

sync_path = backend / "extension" / "sync.py"
if sync_path.exists():
    sync = sync_path.read_text(encoding="utf-8")
    sync = sync.replace(
        'root = Path(settings.BASE_DIR) / "extensions"',
        "root = Path(settings.EXTENSIONS_DIR)",
    )
    sync_path.write_text(sync, encoding="utf-8")
PY
}

ocs_inventory_ng_write_mime_types() {
  local mime_file="$1"
  mkdir -p "$(dirname "$mime_file")"
  cat >"$mime_file" <<'MIME'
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
}

ocs_inventory_ng_write_launcher() {
  local launcher_path="$1" app_dir="$2" mime_file="$3" var_default="$4" env_default="$5" be_ver="$6" fe_ver="$7"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

OCS_INVENTORY_NG_VERSION="__BE_VERSION__"
OCS_INVENTORY_NG_BACKEND_VERSION="__BE_VERSION__"
OCS_INVENTORY_NG_FRONTEND_VERSION="__FE_VERSION__"
OCS_INVENTORY_NG_APP="__APP_DIR__"
OCS_INVENTORY_NG_MIME_FILE="__MIME_FILE__"
OCS_INVENTORY_NG_NGINX="nginx"
OCS_INVENTORY_NG_VAR_DEFAULT="__VAR__"
OCS_INVENTORY_NG_ENV_DEFAULT="__ENV__"

ocs_inventory_ng_usage() {
  cat <<'USAGE'
Usage: ocs-inventory-ng [all|backend|frontend|migrate|automation|manage ...|--help|--version]

Serves OCS Inventory NG (Django gunicorn backend + nginx Vue console) on
OCS_INVENTORY_NG_HOST:OCS_INVENTORY_NG_PORT (default 127.0.0.1:18120).
USAGE
}

case "${1:-}" in
  -h|--help)
    ocs_inventory_ng_usage
    exit 0
    ;;
  --version)
    printf 'ocs-inventory-ng %s (upstream backend %s, frontend %s)\n' \
      "$OCS_INVENTORY_NG_VERSION" "$OCS_INVENTORY_NG_BACKEND_VERSION" "$OCS_INVENTORY_NG_FRONTEND_VERSION"
    exit 0
    ;;
  "") MODE="all" ;;
  all|backend|frontend|migrate|automation) MODE="$1" ;;
  manage)
    shift
    MODE="manage"
    ;;
  *)
    printf 'ocs-inventory-ng: unknown command: %s\n' "$1" >&2
    exit 2
    ;;
esac

OCS_INVENTORY_NG_BACKEND="$OCS_INVENTORY_NG_APP/backend"
OCS_INVENTORY_NG_FRONTEND_DIR="$OCS_INVENTORY_NG_APP/frontend"
OCS_INVENTORY_NG_PYTHON="$OCS_INVENTORY_NG_APP/venv/bin/python"

ocs_inventory_ng_load_env() {
  local line key value
  [[ -f "$OCS_INVENTORY_NG_ENV_FILE" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in
      '' | '#'*) continue ;;
      *) ;;
    esac
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    value="${line#*=}"
    case "$value" in
      \'*\') value="${value:1:${#value}-2}" ;;
      \"*\") value="${value:1:${#value}-2}" ;;
      *) ;;
    esac
    export "$key=$value"
  done <"$OCS_INVENTORY_NG_ENV_FILE"
}

OCS_INVENTORY_NG_VAR="${OCS_INVENTORY_NG_VAR:-$OCS_INVENTORY_NG_VAR_DEFAULT}"
OCS_INVENTORY_NG_ENV_FILE="${OCS_INVENTORY_NG_ENV_FILE:-$OCS_INVENTORY_NG_ENV_DEFAULT}"
ocs_inventory_ng_load_env
OCS_INVENTORY_NG_VAR="${OCS_INVENTORY_NG_VAR:-$OCS_INVENTORY_NG_VAR_DEFAULT}"

ocs_inventory_ng_require_env() {
  local missing=0 var
  for var in "$@"; do
    if [[ -z "${!var:-}" ]]; then
      printf 'ocs-inventory-ng: %s is not set (%s)\n' "$var" "$OCS_INVENTORY_NG_ENV_FILE" >&2
      missing=1
    fi
  done
  if (( missing )); then
    exit 1
  fi
  return 0
}

ocs_inventory_ng_require_backend_env() {
  export DEBUG="${DEBUG:-False}"
  export TOKEN_TTL="${TOKEN_TTL:-10}"
  export TOKEN_AUTO_REFRESH="${TOKEN_AUTO_REFRESH:-True}"
  export DB_ENGINE="${DB_ENGINE:-django.db.backends.postgresql}"
  export FRONTEND_REDIRECT="${FRONTEND_REDIRECT:-http://127.0.0.1:18120}"
  ocs_inventory_ng_require_env DB_NAME DB_USER DB_PASSWORD DB_HOST DB_PORT SECRET_KEY FIELD_ENCRYPTION_KEY
}

ocs_inventory_ng_require_python() {
  if [[ ! -x "$OCS_INVENTORY_NG_PYTHON" ]]; then
    printf 'ocs-inventory-ng: Python venv runtime not found (%s)\n' "$OCS_INVENTORY_NG_PYTHON" >&2
    exit 1
  fi
}

ocs_inventory_ng_resolve_nginx() {
  if command -v "$OCS_INVENTORY_NG_NGINX" >/dev/null 2>&1; then
    command -v "$OCS_INVENTORY_NG_NGINX"
    return 0
  fi
  for dir in /usr/sbin /usr/local/sbin /sbin; do
    if [[ -x "$dir/$OCS_INVENTORY_NG_NGINX" ]]; then
      printf '%s\n' "$dir/$OCS_INVENTORY_NG_NGINX"
      return 0
    fi
  done
  return 1
}

ocs_inventory_ng_prepare_state() {
  mkdir -p "$OCS_INVENTORY_NG_VAR/logs" \
    "$OCS_INVENTORY_NG_VAR/media" \
    "$OCS_INVENTORY_NG_VAR/extensions" \
    "$OCS_INVENTORY_NG_VAR/run"
  export OCS_INVENTORY_NG_DATA_DIR="$OCS_INVENTORY_NG_VAR"
}

ocs_inventory_ng_export_python() {
  export OCS_INVENTORY_NG_DATA_DIR="$OCS_INVENTORY_NG_VAR"
  export PYTHONPATH="$OCS_INVENTORY_NG_BACKEND:$OCS_INVENTORY_NG_DATA_DIR${PYTHONPATH:+:$PYTHONPATH}"
}

ocs_inventory_ng_validate_bind() {
  local host="${OCS_INVENTORY_NG_HOST:-127.0.0.1}"
  local port="${OCS_INVENTORY_NG_PORT:-18120}"
  case "$host" in
    '' | *[!A-Za-z0-9.:-]*)
      printf 'ocs-inventory-ng: invalid OCS_INVENTORY_NG_HOST: %s\n' "$host" >&2
      exit 1
      ;;
    *) ;;
  esac
  case "$port" in
    '' | *[!0-9]*)
      printf 'ocs-inventory-ng: invalid OCS_INVENTORY_NG_PORT: %s\n' "$port" >&2
      exit 1
      ;;
    *) ;;
  esac
  (( port >= 1 && port <= 65535 )) || {
    printf 'ocs-inventory-ng: OCS_INVENTORY_NG_PORT out of range: %s\n' "$port" >&2
    exit 1
  }
}

ocs_inventory_ng_render_nginx() {
  local host="${OCS_INVENTORY_NG_HOST:-127.0.0.1}"
  local port="${OCS_INVENTORY_NG_PORT:-18120}"
  local listen_host="$host"
  local upstream_scheme="http"
  case "$host" in
    *:*)
      case "$host" in
        \[*\]) ;;
        *) listen_host="[$host]" ;;
      esac
      ;;
    *) ;;
  esac
  local run_dir="$OCS_INVENTORY_NG_VAR/run/nginx"
  local socket_path="$OCS_INVENTORY_NG_VAR/run/gunicorn.sock"
  mkdir -p "$run_dir/logs" \
    "$run_dir/tmp/client_body" "$run_dir/tmp/proxy" \
    "$run_dir/tmp/fastcgi" "$run_dir/tmp/uwsgi" \
    "$run_dir/tmp/scgi" "$OCS_INVENTORY_NG_VAR/log/nginx"
  cp "$OCS_INVENTORY_NG_MIME_FILE" "$run_dir/mime.types"
  cat >"$run_dir/nginx.conf" <<EOF
user root;
pid "$run_dir/nginx.pid";
error_log "$OCS_INVENTORY_NG_VAR/log/nginx/error.log";
worker_processes 1;
events { worker_connections 1024; }
http {
    include "$run_dir/mime.types";
    default_type application/octet-stream;
    sendfile on;
    access_log "$OCS_INVENTORY_NG_VAR/log/nginx/access.log";
    client_body_temp_path "$run_dir/tmp/client_body";
    proxy_temp_path "$run_dir/tmp/proxy";
    fastcgi_temp_path "$run_dir/tmp/fastcgi";
    uwsgi_temp_path "$run_dir/tmp/uwsgi";
    scgi_temp_path "$run_dir/tmp/scgi";
    client_max_body_size 10m;
    server {
        listen ${listen_host}:${port};
        server_name _;
        root "$OCS_INVENTORY_NG_FRONTEND_DIR";
        index index.html;
        location = /config/config.json {
            default_type application/json;
            return 200 '{"BACKEND_API_ROUTE":"/"}';
        }
        location = /favicon.ico {
            try_files /favicon.ico =404;
        }
        location /assets/ {
            try_files \$uri =404;
        }
        location /config/ {
            try_files \$uri =404;
        }
        location /extensions/enabled/ {
            proxy_pass ${upstream_scheme}://unix:${socket_path};
            proxy_http_version 1.1;
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$remote_addr;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_read_timeout 600s;
            proxy_connect_timeout 600s;
            proxy_send_timeout 600s;
        }
        location /extensions/ {
            try_files \$uri =404;
        }
        location /static/ {
            alias "$OCS_INVENTORY_NG_BACKEND/static/";
        }
        location /media/ {
            alias "$OCS_INVENTORY_NG_VAR/media/";
        }
        location = / {
            try_files /index.html =404;
        }
        location = /ocsreports {
            try_files /index.html =404;
        }
        location /ocsreports/ {
            try_files \$uri \$uri/ /index.html;
        }
        location / {
            proxy_pass ${upstream_scheme}://unix:${socket_path};
            proxy_http_version 1.1;
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$remote_addr;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_read_timeout 600s;
            proxy_connect_timeout 600s;
            proxy_send_timeout 600s;
        }
    }
}
EOF
}

ocs_inventory_ng_start_backend() {
  ocs_inventory_ng_require_python
  ocs_inventory_ng_export_python
  mkdir -p "$OCS_INVENTORY_NG_VAR/run"
  local socket_path="$OCS_INVENTORY_NG_VAR/run/gunicorn.sock"
  rm -f -- "$socket_path"
  cd "$OCS_INVENTORY_NG_BACKEND"
  exec "$OCS_INVENTORY_NG_PYTHON" -m gunicorn ocsinventory_backend.wsgi:application \
    --bind "unix:$socket_path" \
    --chdir "$OCS_INVENTORY_NG_BACKEND" \
    --workers "${OCS_INVENTORY_NG_WORKERS:-2}" \
    --timeout 120 \
    --log-level "${OCS_INVENTORY_NG_LOG_LEVEL:-info}"
}

ocs_inventory_ng_start_frontend() {
  local nginx_bin
  nginx_bin="$(ocs_inventory_ng_resolve_nginx)" || {
    printf 'ocs-inventory-ng: nginx runtime not found\n' >&2
    exit 1
  }
  ocs_inventory_ng_validate_bind
  ocs_inventory_ng_render_nginx
  local run_dir="$OCS_INVENTORY_NG_VAR/run/nginx"
  exec "$nginx_bin" -c "$run_dir/nginx.conf" -p "$run_dir" -g 'daemon off;'
}

ocs_inventory_ng_run_manage() {
  ocs_inventory_ng_require_env DB_NAME DB_USER DB_PASSWORD DB_HOST DB_PORT SECRET_KEY FIELD_ENCRYPTION_KEY
  ocs_inventory_ng_require_python
  ocs_inventory_ng_export_python
  cd "$OCS_INVENTORY_NG_BACKEND"
  exec "$OCS_INVENTORY_NG_PYTHON" manage.py "$@"
}

case "$MODE" in
  migrate)
    ocs_inventory_ng_require_backend_env
    ocs_inventory_ng_prepare_state
    ocs_inventory_ng_run_manage migrate --noinput
    ;;
  automation)
    ocs_inventory_ng_require_backend_env
    ocs_inventory_ng_prepare_state
    ocs_inventory_ng_run_manage automation
    ;;
  manage)
    ocs_inventory_ng_require_backend_env
    ocs_inventory_ng_prepare_state
    ocs_inventory_ng_require_python
    ocs_inventory_ng_export_python
    cd "$OCS_INVENTORY_NG_BACKEND"
    exec "$OCS_INVENTORY_NG_PYTHON" manage.py "$@"
    ;;
  backend)
    ocs_inventory_ng_require_backend_env
    ocs_inventory_ng_prepare_state
    ocs_inventory_ng_start_backend
    ;;
  frontend)
    ocs_inventory_ng_prepare_state
    ocs_inventory_ng_start_frontend
    ;;
  all)
    ocs_inventory_ng_require_backend_env
    ocs_inventory_ng_prepare_state
    ocs_inventory_ng_resolve_nginx >/dev/null || {
      printf 'ocs-inventory-ng: nginx runtime not found\n' >&2
      exit 1
    }
    ocs_inventory_ng_validate_bind
    gunicorn_pid=""
    nginx_pid=""
    ocs_inventory_ng_cleanup() {
      trap - EXIT INT TERM
      local pid
      for pid in "$gunicorn_pid" "$nginx_pid"; do
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
      done
      for pid in "$gunicorn_pid" "$nginx_pid"; do
        [[ -n "$pid" ]] && wait "$pid" 2>/dev/null || true
      done
    }
    trap ocs_inventory_ng_cleanup EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    socket_path="$OCS_INVENTORY_NG_VAR/run/gunicorn.sock"
    rm -f -- "$socket_path"
    ocs_inventory_ng_start_backend &
    gunicorn_pid=$!
    socket_wait=0
    while (( socket_wait < 150 )); do
      [[ -S "$socket_path" ]] && break
      if ! kill -0 "$gunicorn_pid" 2>/dev/null; then
        printf 'ocs-inventory-ng: backend exited before creating %s\n' "$socket_path" >&2
        exit 1
      fi
      sleep 0.2
      socket_wait=$(( socket_wait + 1 ))
    done
    if [[ ! -S "$socket_path" ]]; then
      printf 'ocs-inventory-ng: backend did not create %s within 30s\n' "$socket_path" >&2
      exit 1
    fi
    ocs_inventory_ng_start_frontend &
    nginx_pid=$!
    while kill -0 "$gunicorn_pid" 2>/dev/null && kill -0 "$nginx_pid" 2>/dev/null; do
      sleep 1
    done
    exit 1
    ;;
  *) ;;
esac
EOS
  sed -i \
    -e "s|__BE_VERSION__|${be_ver}|g" \
    -e "s|__FE_VERSION__|${fe_ver}|g" \
    -e "s|__APP_DIR__|${app_dir}|g" \
    -e "s|__MIME_FILE__|${mime_file}|g" \
    -e "s|__VAR__|${var_default}|g" \
    -e "s|__ENV__|${env_default}|g" \
    "$launcher_path"
  chmod 755 "$launcher_path"
}

ocs_inventory_ng_run_migrate() {
  if [[ ! -x /usr/local/bin/ocs-inventory-ng ]]; then
    msg_error "OCS Inventory NG launcher not found at /usr/local/bin/ocs-inventory-ng."
    return 1
  fi
  if [[ ! -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
    msg_error "OCS Inventory NG env file ${OCS_INVENTORY_NG_ENV_FILE} not found; reinstall the container."
    return 1
  fi
  OCS_INVENTORY_NG_VAR="$OCS_INVENTORY_NG_VAR_DIR" \
    OCS_INVENTORY_NG_ENV_FILE="$OCS_INVENTORY_NG_ENV_FILE" \
    /usr/local/bin/ocs-inventory-ng migrate
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  curl \
  fping \
  jq \
  libldap-dev \
  libldap2 \
  libpq-dev \
  libsasl2-2 \
  libsasl2-dev \
  nginx \
  nmap \
  openssl \
  python3 \
  python3-dev \
  python3-venv \
  python3.13 \
  python3.13-dev \
  python3.13-venv \
  tar
msg_ok "Installed Dependencies"
systemctl disable -q --now nginx 2>/dev/null || true

if ! command -v python3.13 >/dev/null 2>&1; then
  msg_error "CPython 3.13 (python3.13) was not provisioned."
  exit 1
fi
msg_ok "Verified CPython 3.13 ($(python3.13 --version 2>&1))"

msg_info "Installing PostgreSQL 15"
PG_VERSION="15" setup_postgresql
msg_ok "Installed PostgreSQL 15"

msg_info "Fetching and building OCS Inventory NG from GitHub"
if [[ "$OCS_INVENTORY_NG_VERSION" == "latest" ]]; then
  be_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${OCS_INVENTORY_NG_BACKEND_REPO}/releases/latest")"
  fe_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${OCS_INVENTORY_NG_FRONTEND_REPO}/releases/latest")"
  be_ver="$(jq -r '.tag_name // empty' <<<"$be_json")"
  fe_ver="$(jq -r '.tag_name // empty' <<<"$fe_json")"
  be_ver="${be_ver#v}"
  fe_ver="${fe_ver#v}"
  be_url="$(jq -r '(.assets[]? | select(.name | test("backend.*\\.tar\\.gz$")) | .browser_download_url) // .tarball_url // empty' <<<"$be_json" | head -n 1)"
  fe_url="$(jq -r '(.assets[]? | select(.name | test("frontend.*\\.tar\\.gz$")) | .browser_download_url) // .tarball_url // empty' <<<"$fe_json" | head -n 1)"
else
  be_ver="$OCS_INVENTORY_NG_VERSION"
  fe_ver="$OCS_INVENTORY_NG_VERSION"
  be_url="https://github.com/${OCS_INVENTORY_NG_BACKEND_REPO}/releases/download/${be_ver}/ocsinventory-backend-${be_ver}.tar.gz"
  fe_url="https://github.com/${OCS_INVENTORY_NG_FRONTEND_REPO}/releases/download/${fe_ver}/ocsinventory-frontend-${fe_ver}.tar.gz"
fi
if [[ -z "$be_ver" || -z "$fe_ver" || -z "$be_url" || -z "$fe_url" ]]; then
  msg_error "Failed to resolve OCS Inventory NG release URLs."
  exit 1
fi

build_work="$(mktemp -d)"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${build_work}/backend.tar.gz" "$be_url" \
  || ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${build_work}/frontend.tar.gz" "$fe_url"; then
  rm -rf "$build_work"
  msg_error "Failed to download OCS Inventory NG backend/frontend archives."
  exit 1
fi
rm -rf "$OCS_INVENTORY_NG_APP_DIR"
mkdir -p "${OCS_INVENTORY_NG_APP_DIR}/backend" "${OCS_INVENTORY_NG_APP_DIR}/frontend"
tar -xzf "${build_work}/backend.tar.gz" -C "${OCS_INVENTORY_NG_APP_DIR}/backend" --strip-components=1
tar -xzf "${build_work}/frontend.tar.gz" -C "${OCS_INVENTORY_NG_APP_DIR}/frontend" --strip-components=1
rm -rf "$build_work"

if [[ ! -f "${OCS_INVENTORY_NG_APP_DIR}/backend/manage.py" || ! -f "${OCS_INVENTORY_NG_APP_DIR}/frontend/index.html" ]]; then
  msg_error "Extracted OCS Inventory NG archives are missing manage.py or frontend/index.html."
  exit 1
fi

ocs_inventory_ng_patch_backend "${OCS_INVENTORY_NG_APP_DIR}/backend"
python3.13 -m venv --clear "${OCS_INVENTORY_NG_APP_DIR}/venv"
"${OCS_INVENTORY_NG_APP_DIR}/venv/bin/pip" install --no-cache-dir \
  -r "${OCS_INVENTORY_NG_APP_DIR}/backend/requirements.txt" \
  -r "${OCS_INVENTORY_NG_APP_DIR}/backend/requirements_psql.txt" \
  "python-nmap==0.7.1" gunicorn

ocs_inventory_ng_write_mime_types "$OCS_INVENTORY_NG_MIME_FILE"
ocs_inventory_ng_write_launcher /usr/local/bin/ocs-inventory-ng "$OCS_INVENTORY_NG_APP_DIR" "$OCS_INVENTORY_NG_MIME_FILE" "$OCS_INVENTORY_NG_VAR_DIR" "$OCS_INVENTORY_NG_ENV_FILE" "$be_ver" "$fe_ver"
chmod -R a+rX "$OCS_INVENTORY_NG_APP_DIR"
printf '%s+%s\n' "$be_ver" "$fe_ver" >"$OCS_INVENTORY_NG_VERSION_FILE"
msg_ok "Installed OCS Inventory NG (${be_ver}+${fe_ver})"

msg_info "Creating OCS Inventory NG state directory"
mkdir -p "$OCS_INVENTORY_NG_VAR_DIR"
chmod 700 "$OCS_INVENTORY_NG_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding OCS Inventory NG configuration and PostgreSQL database"
ocs_inventory_ng_fresh_env=0
if [[ -s "$OCS_INVENTORY_NG_ENV_FILE" ]]; then
  msg_info "Existing ${OCS_INVENTORY_NG_ENV_FILE} preserved; secrets not regenerated"
else
  ocs_inventory_ng_fresh_env=1
  ocs_db_password="$(openssl rand -hex 32)"
  ocs_secret_key="$(openssl rand -hex 32)"
  ocs_field_encryption_key="$(python3 -c 'import base64, os; print(base64.urlsafe_b64encode(os.urandom(32)).decode())')"
  ocs_admin_password="$(openssl rand -hex 24)"
  (
    umask 077
    : >"$OCS_INVENTORY_NG_CREDS_FILE"
  )
  PG_DB_NAME="ocsdb" PG_DB_USER="ocsuser" PG_DB_PASS="$ocs_db_password" PG_DB_CREDS_FILE="$OCS_INVENTORY_NG_CREDS_FILE" setup_postgresql_db
  chmod 600 "$OCS_INVENTORY_NG_CREDS_FILE"
  (
    umask 077
    {
      printf '# OCS Inventory NG service environment (loaded by the launcher, mode 0600).\n'
      printf '# Apply edits with: systemctl restart ocs-inventory-ng\n'
      printf 'DEBUG=False\n'
      printf 'TOKEN_TTL=10\n'
      printf 'TOKEN_AUTO_REFRESH=True\n'
      printf 'FRONTEND_REDIRECT=%s\n' "$OCS_INVENTORY_NG_PUBLIC_URL"
      printf 'DB_ENGINE=django.db.backends.postgresql\n'
      printf 'DB_NAME=ocsdb\n'
      printf 'DB_USER=ocsuser\n'
      printf 'DB_PASSWORD=%s\n' "$ocs_db_password"
      printf 'DB_HOST=127.0.0.1\n'
      printf 'DB_PORT=5432\n'
      printf 'SECRET_KEY=%s\n' "$ocs_secret_key"
      printf 'FIELD_ENCRYPTION_KEY=%s\n' "$ocs_field_encryption_key"
      printf 'OCS_INVENTORY_NG_HOST=%s\n' "$OCS_INVENTORY_NG_HOST"
      printf 'OCS_INVENTORY_NG_PORT=%s\n' "$OCS_INVENTORY_NG_PORT"
      printf 'OCS_ADMIN_PASSWORD=%s\n' "$ocs_admin_password"
    } >"$OCS_INVENTORY_NG_ENV_FILE"
  )
  unset ocs_db_password ocs_secret_key ocs_field_encryption_key ocs_admin_password
  msg_ok "Generated OCS Inventory NG secrets into ${OCS_INVENTORY_NG_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OCS_INVENTORY_NG_ENV_FILE"

if [[ ! -s "$OCS_INVENTORY_NG_CREDS_FILE" ]] || ! grep -q '^DB_PASSWORD=' "$OCS_INVENTORY_NG_CREDS_FILE" 2>/dev/null; then
  ocs_ops_db_password="$(ocs_inventory_ng_env_value DB_PASSWORD)"
  ocs_ops_secret_key="$(ocs_inventory_ng_env_value SECRET_KEY)"
  ocs_ops_field_key="$(ocs_inventory_ng_env_value FIELD_ENCRYPTION_KEY)"
  ocs_ops_admin_password="$(ocs_inventory_ng_env_value OCS_ADMIN_PASSWORD)"
  (
    umask 077
    {
      printf '# OCS Inventory NG operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf '# The same values live in %s (mode 0600).\n' "$OCS_INVENTORY_NG_ENV_FILE"
      printf 'DB_NAME=ocsdb\n'
      printf 'DB_USER=ocsuser\n'
      printf 'DB_PASSWORD=%s\n' "$ocs_ops_db_password"
      printf 'SECRET_KEY=%s\n' "$ocs_ops_secret_key"
      printf 'FIELD_ENCRYPTION_KEY=%s\n' "$ocs_ops_field_key"
      printf 'ADMIN_USERNAME=admin\n'
      printf 'ADMIN_PASSWORD=%s\n' "$ocs_ops_admin_password"
      printf '# Never rotate FIELD_ENCRYPTION_KEY without rotating stored secrets first.\n'
    } >>"$OCS_INVENTORY_NG_CREDS_FILE"
  )
  unset ocs_ops_db_password ocs_ops_secret_key ocs_ops_field_key ocs_ops_admin_password
  msg_ok "Wrote operator credentials to ${OCS_INVENTORY_NG_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$OCS_INVENTORY_NG_CREDS_FILE"

msg_info "Running OCS Inventory NG database migrations"
if ! ocs_inventory_ng_run_migrate; then
  msg_error "Django migrations failed; check: journalctl -u postgresql"
  exit 1
fi
msg_ok "OCS Inventory NG database migrations applied"

msg_info "Replacing the default admin admin password"
if ! OCS_INVENTORY_NG_VAR="$OCS_INVENTORY_NG_VAR_DIR" \
  OCS_INVENTORY_NG_ENV_FILE="$OCS_INVENTORY_NG_ENV_FILE" \
  /usr/local/bin/ocs-inventory-ng manage shell -c \
  'import os; from django.contrib.auth.models import User; u = User.objects.get(username="admin"); u.set_password(os.environ["OCS_ADMIN_PASSWORD"]); u.email = "admin@localhost"; u.save(); print("admin password updated")'; then
  msg_error "Could not replace the default admin password; refusing to leave admin/admin active."
  exit 1
fi
msg_ok "Default admin password replaced (recorded in ${OCS_INVENTORY_NG_CREDS_FILE})"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/ocs-inventory-ng.service
[Unit]
Description=OCS Inventory NG asset inventory server (Django API + Vue console)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
Environment=OCS_INVENTORY_NG_VAR=${OCS_INVENTORY_NG_VAR_DIR}
Environment=OCS_INVENTORY_NG_ENV_FILE=${OCS_INVENTORY_NG_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/ocs-inventory-ng
WorkingDirectory=/opt/ocs-inventory-ng
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/ocs-inventory-ng-automation.service
[Unit]
Description=OCS Inventory NG automation tasks (IpDiscover, compliance, deployments)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=oneshot
Environment=OCS_INVENTORY_NG_VAR=${OCS_INVENTORY_NG_VAR_DIR}
Environment=OCS_INVENTORY_NG_ENV_FILE=${OCS_INVENTORY_NG_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/ocs-inventory-ng automation
WorkingDirectory=/opt/ocs-inventory-ng
UMask=0077
TimeoutStartSec=0
EOF
cat <<EOF >/etc/systemd/system/ocs-inventory-ng-automation.timer
[Unit]
Description=Run OCS Inventory NG automation tasks every minute
Documentation=https://github.com/OCSInventory-NG/OCSInventory-Server-Backend-Rework

[Timer]
Unit=ocs-inventory-ng-automation.service
OnCalendar=minutely
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable -q ocs-inventory-ng ocs-inventory-ng-automation.timer
systemctl restart ocs-inventory-ng
systemctl restart ocs-inventory-ng-automation.timer
msg_ok "Created Service"

msg_info "Waiting for OCS Inventory NG health probe"
if ! ocs_inventory_ng_wait_for_health; then
  msg_error "OCS Inventory NG did not pass the /api-check/ probe within 180 seconds on $(ocs_inventory_ng_env_host):$(ocs_inventory_ng_env_port). Check: journalctl -u ocs-inventory-ng"
  exit 1
fi
msg_ok "OCS Inventory NG health probe passed"

case "$(ocs_inventory_ng_env_host)" in
127.* | ::1 | localhost)
  msg_info "Note: OCS Inventory NG binds loopback ($(ocs_inventory_ng_env_host):$(ocs_inventory_ng_env_port)) in plain HTTP. For LAN or public use set OCS_INVENTORY_NG_HOST/OCS_INVENTORY_NG_PORT in ${OCS_INVENTORY_NG_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart ocs-inventory-ng."
  ;;
*)
  msg_info "Warning: OCS Inventory NG binds $(ocs_inventory_ng_env_host):$(ocs_inventory_ng_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$OCS_INVENTORY_NG_PUBLIC_URL" == "http://127.0.0.1:${OCS_INVENTORY_NG_PORT}" ]]; then
  msg_info "Note: FRONTEND_REDIRECT is the loopback default ${OCS_INVENTORY_NG_PUBLIC_URL}. For real inventory agents or SSO behind a public hostname, set OCS_INVENTORY_NG_PUBLIC_URL before creating the container or edit it in ${OCS_INVENTORY_NG_ENV_FILE} and restart."
fi
if [[ "$ocs_inventory_ng_fresh_env" -eq 1 ]]; then
  msg_info "Note: admin login uses username admin with the generated password recorded in ${OCS_INVENTORY_NG_CREDS_FILE} (mode 0600, root only; never printed). PostgreSQL 15 runs in this container (database ocsdb, user ocsuser)."
else
  msg_info "Note: existing ${OCS_INVENTORY_NG_ENV_FILE} preserved; the admin password was re-asserted from OCS_ADMIN_PASSWORD in that file. PostgreSQL 15 runs in this container (database ocsdb, user ocsuser)."
fi
msg_info "Note: automation jobs run from the enabled ocs-inventory-ng-automation.timer every minute (manage.py automation). IpDiscover needs nmap or fping (installed). Media/logs/extensions live under ${OCS_INVENTORY_NG_VAR_DIR}."

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/TeamPiped/Piped

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pipped settings. All values can be preset for unattended installs.
PIPPED_VERSION="${PIPPED_VERSION:-latest}"
PIPPED_HOST="${PIPPED_HOST:-${var_pipped_host:-127.0.0.1}}"
PIPPED_PORT="${PIPPED_PORT:-${var_pipped_port:-18158}}"
PIPPED_FRONTEND_HOST="${PIPPED_FRONTEND_HOST:-${var_pipped_frontend_host:-localhost}}"
PIPPED_API_HOST="${PIPPED_API_HOST:-${var_pipped_api_host:-pipedapi.localhost}}"
PIPPED_PROXY_HOST="${PIPPED_PROXY_HOST:-${var_pipped_proxy_host:-pipedproxy.localhost}}"
PIPPED_FRONTEND_URL="${PIPPED_FRONTEND_URL:-${var_pipped_frontend_url:-}}"
PIPPED_API_URL="${PIPPED_API_URL:-${var_pipped_api_url:-}}"
PIPPED_PROXY_URL="${PIPPED_PROXY_URL:-${var_pipped_proxy_url:-}}"
PIPPED_BACKEND_PORT="${PIPPED_BACKEND_PORT:-18259}"
PIPPED_PROXY_PORT="${PIPPED_PROXY_PORT:-18260}"
PIPPED_BG_HELPER_PORT="${PIPPED_BG_HELPER_PORT:-18261}"

PIPPED_BASE_DIR="/opt/pipped"
PIPPED_RELEASES_DIR="/opt/pipped/releases"
PIPPED_CURRENT_LINK="/opt/pipped/current"
PIPPED_VAR_DIR="/opt/pipped/var/pipped"
PIPPED_ENV_FILE="/opt/pipped/pipped.env"
PIPPED_CONFIG_FILE="/opt/pipped/etc/pipped/config.properties"
PIPPED_SAMPLE_CONFIG="/opt/pipped/current/share/pipped/config.properties"
PIPPED_VERSION_FILE="/opt/pipped/.installed_version"
PIPPED_DB_CREDS_FILE="/root/pipped-db-credentials.txt"
PIPPED_SERVICE_USER="pipped"

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

pipped_host_valid() {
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

pipped_domain_valid() {
  local host="$1"
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

pipped_port_valid() {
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

pipped_url_valid() {
  local url="$1" port
  [[ "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]] || return 1
  if [[ "$url" =~ :([0-9]+)$ ]]; then
    port="${BASH_REMATCH[1]}"
    if ((10#$port < 1 || 10#$port > 65535)); then
      return 1
    fi
  fi
  return 0
}

if ! pipped_host_valid "$PIPPED_HOST"; then
  msg_error "Invalid PIPPED_HOST value: $PIPPED_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
for pipped_port_pair in \
  "PIPPED_PORT:${PIPPED_PORT}" \
  "PIPPED_BACKEND_PORT:${PIPPED_BACKEND_PORT}" \
  "PIPPED_PROXY_PORT:${PIPPED_PROXY_PORT}" \
  "PIPPED_BG_HELPER_PORT:${PIPPED_BG_HELPER_PORT}"; do
  pipped_port_valid "${pipped_port_pair%%:*}" "${pipped_port_pair#*:}" || exit 1
done
if [[ "$PIPPED_PORT" == "$PIPPED_BACKEND_PORT" || "$PIPPED_PORT" == "$PIPPED_PROXY_PORT" || "$PIPPED_PORT" == "$PIPPED_BG_HELPER_PORT" || "$PIPPED_BACKEND_PORT" == "$PIPPED_PROXY_PORT" || "$PIPPED_BACKEND_PORT" == "$PIPPED_BG_HELPER_PORT" || "$PIPPED_PROXY_PORT" == "$PIPPED_BG_HELPER_PORT" ]]; then
  msg_error "PIPPED_PORT (${PIPPED_PORT}), PIPPED_BACKEND_PORT (${PIPPED_BACKEND_PORT}), PIPPED_PROXY_PORT (${PIPPED_PROXY_PORT}) and PIPPED_BG_HELPER_PORT (${PIPPED_BG_HELPER_PORT}) must all be distinct."
  exit 1
fi
for pipped_host_pair in \
  "PIPPED_FRONTEND_HOST:${PIPPED_FRONTEND_HOST}" \
  "PIPPED_API_HOST:${PIPPED_API_HOST}" \
  "PIPPED_PROXY_HOST:${PIPPED_PROXY_HOST}"; do
  if ! pipped_domain_valid "${pipped_host_pair#*:}"; then
    msg_error "Invalid ${pipped_host_pair%%:*} value: ${pipped_host_pair#*:} (expected a hostname such as localhost or piped.example.com)"
    exit 1
  fi
done
if [[ "$PIPPED_FRONTEND_HOST" == "$PIPPED_API_HOST" || "$PIPPED_FRONTEND_HOST" == "$PIPPED_PROXY_HOST" || "$PIPPED_API_HOST" == "$PIPPED_PROXY_HOST" ]]; then
  msg_error "PIPPED_FRONTEND_HOST (${PIPPED_FRONTEND_HOST}), PIPPED_API_HOST (${PIPPED_API_HOST}) and PIPPED_PROXY_HOST (${PIPPED_PROXY_HOST}) must be distinct hostnames."
  exit 1
fi
if [[ -z "$PIPPED_FRONTEND_URL" ]]; then PIPPED_FRONTEND_URL="https://${PIPPED_FRONTEND_HOST}"; fi
if [[ -z "$PIPPED_API_URL" ]]; then PIPPED_API_URL="https://${PIPPED_API_HOST}"; fi
if [[ -z "$PIPPED_PROXY_URL" ]]; then PIPPED_PROXY_URL="https://${PIPPED_PROXY_HOST}"; fi
for pipped_url_pair in \
  "PIPPED_FRONTEND_URL:${PIPPED_FRONTEND_URL}" \
  "PIPPED_API_URL:${PIPPED_API_URL}" \
  "PIPPED_PROXY_URL:${PIPPED_PROXY_URL}"; do
  if ! pipped_url_valid "${pipped_url_pair#*:}"; then
    msg_error "Invalid ${pipped_url_pair%%:*} value: ${pipped_url_pair#*:} (expected a bare http(s) origin without path or trailing slash)"
    exit 1
  fi
done
if [[ "$PIPPED_VERSION" != "latest" ]]; then
  msg_error "PIPPED_VERSION pinning is not supported: Pipped builds from the HEAD commits of its four upstream repositories; leave PIPPED_VERSION=latest."
  exit 1
fi

pipped_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PIPPED_ENV_FILE" 2>/dev/null | tail -n 1
}

pipped_env_host() {
  local host=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    host="$(pipped_env_value PIPPED_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$PIPPED_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

pipped_env_port() {
  local port=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    port="$(pipped_env_value PIPPED_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$PIPPED_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PIPPED_PORT"
  fi
  printf '%s\n' "$port"
}

pipped_env_hostname() {
  local key="$1" fallback="$2" value=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    value="$(pipped_env_value "$key")"
  fi
  case "$value" in
  '' | *[!A-Za-z0-9._-]*)
    value="$fallback"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$value"
}

pipped_probe_host() {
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

pipped_wait_for_health() {
  local probe_host port frontend_host api_host deadline
  local probe_scheme curl_opts=() frontend_code probe_out api_code api_body
  probe_host="$(pipped_probe_host "$(pipped_env_host)")"
  port="$(pipped_env_port)"
  frontend_host="$(pipped_env_hostname PIPPED_FRONTEND_HOST "localhost")"
  api_host="$(pipped_env_hostname PIPPED_API_HOST "pipedapi.localhost")"
  probe_scheme="${PIPPED_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PIPPED_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  curl_opts=(
    --proto "=${probe_scheme}"
    --proto-redir "=${probe_scheme}"
    --connect-timeout 2
    --max-time 5
  )
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    frontend_code="$(curl -sS "${curl_opts[@]}" -o /dev/null -w '%{http_code}' \
      -H "Host: ${frontend_host}" \
      "${probe_scheme}://${probe_host}:${port}/" 2>/dev/null || true)"
    probe_out="$(curl -sS "${curl_opts[@]}" -w '\n%{http_code}' \
      -H "Host: ${api_host}" \
      "${probe_scheme}://${probe_host}:${port}/healthcheck" 2>/dev/null || true)"
    api_code="${probe_out##*$'\n'}"
    api_body="${probe_out%$'\n'*}"
    if [[ "$frontend_code" == "200" && "$api_code" == "200" && "$api_body" == "OK" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

pipped_patch_config() {
  local db_password="$1"
  sed -i \
    -e "s|^PORT:.*|PORT:${PIPPED_BACKEND_PORT}|" \
    -e "s|^PROXY_PART:.*|PROXY_PART:${PIPPED_PROXY_URL}|" \
    -e "s|^API_URL:.*|API_URL:${PIPPED_API_URL}|" \
    -e "s|^FRONTEND_URL:.*|FRONTEND_URL:${PIPPED_FRONTEND_URL}|" \
    -e "s|^BG_HELPER_URL:.*|BG_HELPER_URL:http://127.0.0.1:${PIPPED_BG_HELPER_PORT}|" \
    -e "s|^hibernate\\.connection\\.url:.*|hibernate.connection.url:jdbc:postgresql://127.0.0.1:5432/pipped|" \
    -e "s|^hibernate\\.connection\\.username:.*|hibernate.connection.username:pipped|" \
    -e "s|^hibernate\\.connection\\.password:.*|hibernate.connection.password:${db_password}|" \
    "$PIPPED_CONFIG_FILE"
}

pipped_seed_config() {
  local sample="$1" db_password="$2"
  if [[ -z "$sample" || ! -s "$sample" ]]; then
    msg_error "Pipped sample config not found at ${sample}; build did not stage share/pipped/config.properties."
    return 1
  fi
  mkdir -p "$(dirname -- "$PIPPED_CONFIG_FILE")" "$PIPPED_VAR_DIR"
  chmod 700 "$(dirname -- "$PIPPED_CONFIG_FILE")" "$PIPPED_VAR_DIR"
  (
    umask 077
    cp -- "$sample" "$PIPPED_CONFIG_FILE"
  )
  pipped_patch_config "$db_password"
  chmod 600 "$PIPPED_CONFIG_FILE"
}

pipped_check_launcher_tool() {
  local var="$1" launcher="$2" value=""
  value="$(sed -n "s/^${var}=\"\\([^\"]*\\)\"$/\\1/p" -- "$launcher" | head -n 1)"
  if [[ -z "$value" ]]; then
    msg_error "Pipped launcher ${launcher} is missing ${var}; refusing to enable a dead service."
    return 1
  fi
  case "$value" in
  /*)
    if [[ ! -x "$value" ]]; then
      msg_error "Pipped launcher points at nonexistent runtime ${value} (${var}); refusing to enable a dead service."
      return 1
    fi
    ;;
  *)
    if ! command -v "$value" >/dev/null 2>&1; then
      msg_error "Pipped launcher runtime '${value}' (${var}) is not on PATH; refusing to enable a dead service."
      return 1
    fi
    ;;
  esac
  return 0
}

pipped_resolve_repo_commit() {
  local repo="$1" sha=""
  sha="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/${repo}/commits/HEAD" | jq -r '.sha // empty')" || return 1
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    return 1
  fi
  printf '%s\n' "$sha"
}

pipped_write_launcher() {
  local launcher_path="$1" app_version="$2" backend_sha="$3" frontend_sha="$4" proxy_sha="$5" bg_sha="$6"
  cat >"$launcher_path" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

PIPPED_VERSION="__VERSION__"
PIPPED_BACKEND_COMMIT="__BACKEND_COMMIT__"
PIPPED_FRONTEND_COMMIT="__FRONTEND_COMMIT__"
PIPPED_PROXY_COMMIT="__PROXY_COMMIT__"
PIPPED_BG_HELPER_COMMIT="__BG_HELPER_COMMIT__"
PIPPED_JAVA="java"
PIPPED_BUN="bun"
PIPPED_NGINX="nginx"
PIPPED_VAR_DEFAULT="/opt/pipped/var/pipped"
PIPPED_CONFIG_DEFAULT="/opt/pipped/etc/pipped/config.properties"

pipped_usage() {
  cat <<'USAGE'
Usage: pipped [command]

  (no command)  run backend, proxy, bg-helper and the nginx
                frontend/API/proxy router together
  backend       run only the Java backend (needs config.properties and PostgreSQL)
  frontend      run only the nginx router
  proxy         run only the Rust stream/image proxy
  bg-helper     run only the Bun PoToken helper
USAGE
}

case "${1:-}" in
-h | --help)
  pipped_usage
  exit 0
  ;;
--version)
  printf 'pipped %s (backend %s, frontend %s, proxy %s, bg-helper %s)\n' \
    "$PIPPED_VERSION" "$PIPPED_BACKEND_COMMIT" \
    "$PIPPED_FRONTEND_COMMIT" "$PIPPED_PROXY_COMMIT" \
    "$PIPPED_BG_HELPER_COMMIT"
  exit 0
  ;;
"") MODE="all" ;;
backend | frontend | proxy | bg-helper) MODE="$1" ;;
*)
  printf 'pipped: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac

PIPPED_BIN_DIR="$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd -P)"
PIPPED_RELEASE_DIR="$(dirname -- "$PIPPED_BIN_DIR")"
PIPPED_LIBEXEC="${PIPPED_RELEASE_DIR}/libexec"
PIPPED_VAR="${PIPPED_VAR:-$PIPPED_VAR_DEFAULT}"
PIPPED_CONFIG="${PIPPED_CONFIG:-$PIPPED_CONFIG_DEFAULT}"
PIPPED_HOST="${PIPPED_HOST:-127.0.0.1}"
PIPPED_PORT="${PIPPED_PORT:-18158}"
PIPPED_FRONTEND_HOST="${PIPPED_FRONTEND_HOST:-localhost}"
PIPPED_API_HOST="${PIPPED_API_HOST:-pipedapi.localhost}"
PIPPED_PROXY_HOST="${PIPPED_PROXY_HOST:-pipedproxy.localhost}"
PIPPED_API_URL="${PIPPED_API_URL:-https://pipedapi.localhost}"
PIPPED_PROXY_URL="${PIPPED_PROXY_URL:-https://pipedproxy.localhost}"
PIPPED_PROXY_PORT="${PIPPED_PROXY_PORT:-18260}"
PIPPED_BG_HELPER_PORT="${PIPPED_BG_HELPER_PORT:-18261}"

pipped_validate_common() {
  if [[ ! "$PIPPED_HOST" =~ ^[A-Za-z0-9._-]+$ ]] \
    || [[ ! "$PIPPED_PORT" =~ ^[0-9]+$ ]] \
    || [[ ! "$PIPPED_FRONTEND_HOST" =~ ^[A-Za-z0-9._-]+$ ]] \
    || [[ ! "$PIPPED_API_HOST" =~ ^[A-Za-z0-9._-]+$ ]] \
    || [[ ! "$PIPPED_PROXY_HOST" =~ ^[A-Za-z0-9._-]+$ ]] \
    || [[ ! "$PIPPED_API_URL" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]] \
    || [[ ! "$PIPPED_PROXY_URL" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]]; then
    printf 'pipped: error: invalid PIPPED_HOST/PIPPED_PORT/PIPPED_*_HOST/PIPPED_API_URL/PIPPED_PROXY_URL\n' >&2
    exit 1
  fi
}

PIPPED_BACKEND_PORT=""
pipped_require_config() {
  if [[ ! -f "$PIPPED_CONFIG" ]]; then
    printf 'pipped: error: config file not found: %s\n' "$PIPPED_CONFIG" >&2
    exit 1
  fi
  local parsed
  parsed="$(sed -n 's/^PORT[:=][[:space:]]*\([0-9][0-9]*\).*/\1/p' -- "$PIPPED_CONFIG" | head -n 1)"
  if [[ ! "$parsed" =~ ^[0-9]+$ ]]; then
    printf 'pipped: error: no numeric PORT entry in %s\n' "$PIPPED_CONFIG" >&2
    exit 1
  fi
  PIPPED_BACKEND_PORT="$parsed"
}

pipped_start_backend() {
  local run_dir="$PIPPED_VAR/run/backend"
  mkdir -p "$run_dir"
  run_dir="$(cd "$run_dir" && pwd -P)"
  local config_abs
  config_abs="$(cd "$(dirname -- "$PIPPED_CONFIG")" && pwd -P)/$(basename -- "$PIPPED_CONFIG")"
  ln -sf "$config_abs" "$run_dir/config.properties"
  ln -sf "$PIPPED_LIBEXEC/VERSION" "$run_dir/VERSION"
  cd "$run_dir"
  exec "$PIPPED_JAVA" -jar "$PIPPED_LIBEXEC/piped.jar"
}

pipped_start_proxy() {
  exec env BIND="127.0.0.1:${PIPPED_PROXY_PORT}" \
    "$PIPPED_LIBEXEC/piped-proxy"
}

pipped_start_bg_helper() {
  exec env BG_HELPER_PORT="$PIPPED_BG_HELPER_PORT" \
    "$PIPPED_BUN" "$PIPPED_LIBEXEC/bg-helper/index.js"
}

pipped_render_frontend() {
  local rendered="$PIPPED_VAR/run/frontend"
  local marker="$rendered/.pipped-api-url"
  local expected="${PIPPED_VERSION}"$'\n'"${PIPPED_API_URL}"$'\n'"${PIPPED_PROXY_URL}"
  if [[ -f "$rendered/index.html" && -f "$marker" ]] \
    && [[ "$(cat -- "$marker")" == "$expected" ]]; then
    return 0
  fi
  mkdir -p "$PIPPED_VAR/run"
  local tmp
  tmp="$(mktemp -d "$PIPPED_VAR/run/.frontend.XXXXXX")"
  cp -a "$PIPPED_LIBEXEC/frontend/." "$tmp/"
  local api_replacement="${PIPPED_API_URL//\\/\\\\}"
  api_replacement="${api_replacement//&/\\&}"
  local proxy_replacement="${PIPPED_PROXY_URL//\\/\\\\}"
  proxy_replacement="${proxy_replacement//&/\\&}"
  local file
  while IFS= read -r -d '' file; do
    sed -i -e "s|https://PIPPED_API_HOST_PLACEHOLDER|$api_replacement|g" \
      -e "s|https://PIPPED_PROXY_HOST_PLACEHOLDER|$proxy_replacement|g" "$file"
  done < <(grep -rlZ -F -e "https://PIPPED_API_HOST_PLACEHOLDER" \
    -e "https://PIPPED_PROXY_HOST_PLACEHOLDER" "$tmp" 2>/dev/null || true)
  printf '%s\n%s\n%s\n' "$PIPPED_VERSION" "$PIPPED_API_URL" "$PIPPED_PROXY_URL" >"$tmp/.pipped-api-url"
  rm -rf -- "$rendered"
  mv "$tmp" "$rendered"
}

pipped_start_frontend() {
  pipped_render_frontend
  local rendered="$PIPPED_VAR/run/frontend"
  rendered="$(cd "$rendered" && pwd -P)"
  local run_dir="$PIPPED_VAR/run/nginx"
  mkdir -p "$run_dir/logs" "$run_dir/tmp/client_body" \
    "$run_dir/tmp/proxy" "$run_dir/tmp/fastcgi" \
    "$run_dir/tmp/uwsgi" "$run_dir/tmp/scgi"
  run_dir="$(cd "$run_dir" && pwd -P)"
  cp "$PIPPED_LIBEXEC/nginx-mime.types" "$run_dir/mime.types"
  local nginx_run_dir="${run_dir//\\/\\\\}"
  nginx_run_dir="${nginx_run_dir//\"/\\\"}"
  local nginx_rendered="${rendered//\\/\\\\}"
  nginx_rendered="${nginx_rendered//\"/\\\"}"
  cat >"$run_dir/ytproxy.conf" <<EOF
proxy_buffering on;
proxy_buffers 1024 16k;
proxy_set_header X-Forwarded-For "";
proxy_set_header CF-Connecting-IP "";
proxy_hide_header "alt-svc";
sendfile on;
tcp_nopush on;
aio threads=default;
aio_write on;
directio 16m;
proxy_hide_header Cache-Control;
proxy_hide_header etag;
proxy_http_version 1.1;
proxy_set_header Connection keep-alive;
proxy_max_temp_file_size 32m;
access_log off;
proxy_pass http://127.0.0.1:${PIPPED_PROXY_PORT};
EOF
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
    server {
        listen ${PIPPED_HOST}:${PIPPED_PORT};
        server_name ${PIPPED_FRONTEND_HOST};
        root "$nginx_rendered";
        index index.html;
        location / { try_files \$uri \$uri/ /index.html; }
        location = /sw.js {
            add_header Cache-Control "no-cache";
        }
    }
    server {
        listen ${PIPPED_HOST}:${PIPPED_PORT};
        server_name ${PIPPED_API_HOST};
        location / {
            proxy_pass http://127.0.0.1:${PIPPED_BACKEND_PORT};
            proxy_http_version 1.1;
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_set_header Connection keep-alive;
        }
    }
    server {
        listen ${PIPPED_HOST}:${PIPPED_PORT};
        server_name ${PIPPED_PROXY_HOST};
        location ~ (/videoplayback|/api/v4/|/api/manifest/) {
            include "$nginx_run_dir/ytproxy.conf";
            add_header Cache-Control private always;
        }
        location / {
            include "$nginx_run_dir/ytproxy.conf";
            add_header Cache-Control "public, max-age=604800";
        }
    }
}
EOF
  exec "$PIPPED_NGINX" -c "$run_dir/nginx.conf" -p "$run_dir" -g 'daemon off;'
}

case "$MODE" in
backend)
  pipped_require_config
  pipped_start_backend
  ;;
frontend)
  pipped_validate_common
  pipped_require_config
  pipped_start_frontend
  ;;
proxy)
  if [[ ! "$PIPPED_PROXY_PORT" =~ ^[0-9]+$ ]]; then
    printf 'pipped: error: invalid PIPPED_PROXY_PORT\n' >&2
    exit 1
  fi
  pipped_start_proxy
  ;;
bg-helper)
  if [[ ! "$PIPPED_BG_HELPER_PORT" =~ ^[0-9]+$ ]]; then
    printf 'pipped: error: invalid PIPPED_BG_HELPER_PORT\n' >&2
    exit 1
  fi
  pipped_start_bg_helper
  ;;
all)
  pipped_validate_common
  if [[ ! "$PIPPED_PROXY_PORT" =~ ^[0-9]+$ ]] \
    || [[ ! "$PIPPED_BG_HELPER_PORT" =~ ^[0-9]+$ ]]; then
    printf 'pipped: error: invalid PIPPED_PROXY_PORT/PIPPED_BG_HELPER_PORT\n' >&2
    exit 1
  fi
  pipped_require_config
  backend_pid=""
  proxy_pid=""
  bg_helper_pid=""
  frontend_pid=""
  # shellcheck disable=SC2329
  pipped_cleanup() {
    local pid job_pids
    job_pids="$(jobs -p)"
    # shellcheck disable=SC2086
    for pid in "$backend_pid" "$proxy_pid" "$bg_helper_pid" "$frontend_pid" $job_pids; do
      [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    done
  }
  trap pipped_cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  pipped_start_backend &
  backend_pid=$!
  pipped_start_proxy &
  proxy_pid=$!
  pipped_start_bg_helper &
  bg_helper_pid=$!
  pipped_start_frontend &
  frontend_pid=$!
  while kill -0 "$backend_pid" 2>/dev/null \
    && kill -0 "$proxy_pid" 2>/dev/null \
    && kill -0 "$bg_helper_pid" 2>/dev/null \
    && kill -0 "$frontend_pid" 2>/dev/null; do
    sleep 1
  done
  set +e
  rc=1
  for pid in "$backend_pid" "$proxy_pid" "$bg_helper_pid" "$frontend_pid"; do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid"
      rc=$?
      break
    fi
  done
  set -e
  kill "$backend_pid" "$proxy_pid" "$bg_helper_pid" "$frontend_pid" 2>/dev/null || true
  wait "$backend_pid" 2>/dev/null || true
  wait "$proxy_pid" 2>/dev/null || true
  wait "$bg_helper_pid" 2>/dev/null || true
  wait "$frontend_pid" 2>/dev/null || true
  trap - EXIT INT TERM
  exit "$rc"
  ;;
*)
  exit 2
  ;;
esac
EOS
  sed -i \
    "s|__VERSION__|${app_version}|g; s|__BACKEND_COMMIT__|${backend_sha}|g; s|__FRONTEND_COMMIT__|${frontend_sha}|g; s|__PROXY_COMMIT__|${proxy_sha}|g; s|__BG_HELPER_COMMIT__|${bg_sha}|g" \
    "$launcher_path"
  chmod 0755 "$launcher_path"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  ca-certificates \
  cmake \
  curl \
  jq \
  nginx \
  openssl \
  pkg-config \
  python3 \
  unzip \
  zstd
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install"
  exit 1
fi
systemctl disable --now nginx || true
msg_ok "Installed Dependencies"

msg_info "Installing Java 21, Node.js 24/pnpm, Rust, and Bun toolchains"
JAVA_VERSION="21" setup_java
NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs
setup_rust
export PATH="/root/.cargo/bin:${PATH}"
export BUN_INSTALL="/opt/bun"
if [[ ! -x /opt/bun/bin/bun ]]; then
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash; then
    msg_error "Bun installation failed"
    exit 1
  fi
fi
chmod -R a+rX /opt/bun
ln -sf /opt/bun/bin/bun /usr/local/bin/bun
ln -sf /opt/bun/bin/bunx /usr/local/bin/bunx
if ! command -v java >/dev/null 2>&1 || ! command -v bun >/dev/null 2>&1; then
  msg_error "java or bun not found on PATH after installation"
  exit 1
fi
msg_ok "Installed Java ($(java -version 2>&1 | head -n 1)), Node.js ($(node -v)), Rust, and Bun ($(bun --version))"

msg_info "Installing PostgreSQL 17"
PG_VERSION="17" setup_postgresql
msg_ok "Installed PostgreSQL 17"

msg_info "Creating Pipped service user and state directories"
if ! id -u "$PIPPED_SERVICE_USER" >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "$PIPPED_VAR_DIR" --shell /usr/sbin/nologin "$PIPPED_SERVICE_USER"
fi
mkdir -p "$PIPPED_VAR_DIR" "$(dirname -- "$PIPPED_CONFIG_FILE")"
chmod 700 "$PIPPED_VAR_DIR" "$(dirname -- "$PIPPED_CONFIG_FILE")"
msg_ok "Created service user and state directories"

msg_info "Resolving Pipped component commits"
BACKEND_SHA="$(pipped_resolve_repo_commit "TeamPiped/Piped-Backend")" || {
  msg_error "Failed to resolve TeamPiped/Piped-Backend HEAD commit"
  exit 1
}
FRONTEND_SHA="$(pipped_resolve_repo_commit "TeamPiped/Piped")" || {
  msg_error "Failed to resolve TeamPiped/Piped HEAD commit"
  exit 1
}
PROXY_SHA="$(pipped_resolve_repo_commit "TeamPiped/piped-proxy")" || {
  msg_error "Failed to resolve TeamPiped/piped-proxy HEAD commit"
  exit 1
}
BG_SHA="$(pipped_resolve_repo_commit "TeamPiped/bg-helper-server")" || {
  msg_error "Failed to resolve TeamPiped/bg-helper-server HEAD commit"
  exit 1
}
TARGET_VERSION="${BACKEND_SHA:0:12}-${FRONTEND_SHA:0:8}-${PROXY_SHA:0:8}-${BG_SHA:0:8}"
msg_ok "Resolved Pipped (${TARGET_VERSION})"

msg_info "Building Pipped (${TARGET_VERSION}) natively"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
mkdir -p "${BUILD_TMP}/backend" "${BUILD_TMP}/frontend" "${BUILD_TMP}/proxy" "${BUILD_TMP}/bg-helper" "${BUILD_TMP}/home" "${BUILD_TMP}/proxy-root"
: >"${BUILD_TMP}/home/.npmrc"

curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/backend.tar.gz" "https://github.com/TeamPiped/Piped-Backend/archive/${BACKEND_SHA}.tar.gz"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/frontend.tar.gz" "https://github.com/TeamPiped/Piped/archive/${FRONTEND_SHA}.tar.gz"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/proxy.tar.gz" "https://github.com/TeamPiped/piped-proxy/archive/${PROXY_SHA}.tar.gz"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 300 \
  -o "${BUILD_TMP}/bg-helper.tar.gz" "https://github.com/TeamPiped/bg-helper-server/archive/${BG_SHA}.tar.gz"

tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/backend.tar.gz" -C "${BUILD_TMP}/backend"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/frontend.tar.gz" -C "${BUILD_TMP}/frontend"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/proxy.tar.gz" -C "${BUILD_TMP}/proxy"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/bg-helper.tar.gz" -C "${BUILD_TMP}/bg-helper"

RELEASE_DIR="${PIPPED_RELEASES_DIR}/${TARGET_VERSION}"
STAGING_DIR="${RELEASE_DIR}.staging"
LIBEXEC_DIR="${STAGING_DIR}/libexec"
rm -rf "$STAGING_DIR"
mkdir -p "${STAGING_DIR}/bin" "${STAGING_DIR}/share/pipped" "${LIBEXEC_DIR}/frontend" "${LIBEXEC_DIR}/bg-helper"

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  cd "${BUILD_TMP}/backend"
  $STD ./gradlew --no-daemon shadowJar
)
BACKEND_JAR="$(find "${BUILD_TMP}/backend/build/libs" -maxdepth 1 -name '*-all.jar' | head -n 1)"
if [[ -z "$BACKEND_JAR" || ! -f "$BACKEND_JAR" ]]; then
  msg_error "Pipped backend shadowJar missing from build output"
  exit 1
fi
cp -a "$BACKEND_JAR" "${LIBEXEC_DIR}/piped.jar"
printf '%s\n' "$TARGET_VERSION" >"${LIBEXEC_DIR}/VERSION"

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  export CI=true
  unset VITE_PIPED_INSTANCES || true
  export VITE_PIPED_API="https://PIPPED_API_HOST_PLACEHOLDER"
  export VITE_PIPED_PROXY="https://PIPPED_PROXY_HOST_PLACEHOLDER"
  cd "${BUILD_TMP}/frontend"
  $STD pnpm install --frozen-lockfile --store-dir "${BUILD_TMP}/pnpm-store"
  $STD pnpm build
  $STD ./localizefonts.sh
)
if [[ ! -f "${BUILD_TMP}/frontend/dist/index.html" ]]; then
  msg_error "Pipped frontend build produced no dist/index.html"
  exit 1
fi
cp -a "${BUILD_TMP}/frontend/dist/." "${LIBEXEC_DIR}/frontend/"

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  cd "${BUILD_TMP}/proxy"
  $STD cargo install --locked --root "${build_tmp:-${BUILD_TMP}}/proxy-root" --path .
)
if [[ ! -x "${BUILD_TMP}/proxy-root/bin/piped-proxy" ]]; then
  msg_error "piped-proxy binary missing from cargo install"
  exit 1
fi
install -m 0755 "${BUILD_TMP}/proxy-root/bin/piped-proxy" "${LIBEXEC_DIR}/piped-proxy"

python3 - "${BUILD_TMP}/bg-helper" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
idx = root / "src" / "index.ts"
text = idx.read_text(encoding="utf-8")
old_listen = ".listen(3000)"
new_listen = '.listen({port: Number(process.env.BG_HELPER_PORT || "18261"), hostname: "127.0.0.1"})'
if old_listen not in text and new_listen not in text:
    sys.stderr.write("bg-helper src/index.ts missing expected .listen(3000)\n")
    quit(1)
text = text.replace(old_listen, new_listen, 1)
text = text.replace(
    'console.log("Server started at http://0.0.0.0:3000");',
    'console.log(`Server started at http://127.0.0.1:${process.env.BG_HELPER_PORT || "18261"}`);',
    1,
)
idx.write_text(text, encoding="utf-8")
PY

(
  export HOME="${BUILD_TMP}/home"
  export RUSTUP_HOME="/root/.rustup"
  export CARGO_HOME="/root/.cargo"
  export CI=true
  cd "${BUILD_TMP}/bg-helper"
  $STD bun install --frozen-lockfile --backend=copyfile
  $STD bun run build
)
if [[ ! -f "${BUILD_TMP}/bg-helper/dist/index.js" ]]; then
  msg_error "bg-helper build produced no dist/index.js"
  exit 1
fi
cp -a "${BUILD_TMP}/bg-helper/dist/index.js" "${LIBEXEC_DIR}/bg-helper/index.js"
cp -a "${BUILD_TMP}/bg-helper/node_modules" "${LIBEXEC_DIR}/bg-helper/node_modules"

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
    application/wasm wasm;
    application/manifest+json webmanifest;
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

cat >"${STAGING_DIR}/share/pipped/config.properties" <<'PROPS'
PORT:18259
HTTP_WORKERS:2
PROXY_PART:https://pipedproxy.localhost
CAPTCHA_BASE_URL:https://api.capmonster.cloud/
CAPTCHA_API_KEY:INSERT_HERE
API_URL:https://pipedapi.localhost
FRONTEND_URL:https://localhost
COMPROMISED_PASSWORD_CHECK:true
DISABLE_REGISTRATION:false
FEED_RETENTION:30
DISABLE_TIMERS:false
RYD_PROXY_URL:https://ryd-proxy.kavin.rocks
SPONSORBLOCK_SERVERS:https://sponsor.ajay.app,https://sponsorblock.kavin.rocks
DISABLE_RYD:false
DISABLE_SERVER:false
DISABLE_LBRY:false
SUBSCRIPTIONS_EXPIRY:30
CONSENT_COOKIE:true
MATRIX_SERVER:https://matrix-client.matrix.org
BG_HELPER_URL:http://127.0.0.1:18261
hibernate.connection.url:jdbc:postgresql://127.0.0.1:5432/pipped
hibernate.connection.driver_class:org.postgresql.Driver
hibernate.connection.username:pipped
hibernate.connection.password:changeme
PROPS

pipped_write_launcher "${LIBEXEC_DIR}/pipped" "$TARGET_VERSION" "$BACKEND_SHA" "$FRONTEND_SHA" "$PROXY_SHA" "$BG_SHA"
ln -s ../libexec/pipped "${STAGING_DIR}/bin/pipped"
chmod -R a+rX "$STAGING_DIR"

rm -rf "$RELEASE_DIR"
mv "$STAGING_DIR" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$PIPPED_CURRENT_LINK"
ln -sf "${PIPPED_CURRENT_LINK}/bin/pipped" /usr/local/bin/pipped

pipped_launcher_real="$(readlink -f "${PIPPED_CURRENT_LINK}/bin/pipped")"
for pipped_tool_var in PIPPED_JAVA PIPPED_BUN PIPPED_NGINX; do
  if ! pipped_check_launcher_tool "$pipped_tool_var" "$pipped_launcher_real"; then
    exit 1
  fi
done
unset pipped_launcher_real pipped_tool_var
msg_ok "Installed Pipped (${TARGET_VERSION}) ($(pipped --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Pipped service environment"
if [[ -s "$PIPPED_ENV_FILE" ]]; then
  msg_info "Existing ${PIPPED_ENV_FILE} preserved; settings not regenerated"
else
  (
    umask 077
    cat >"$PIPPED_ENV_FILE" <<EOF
# Pipped service environment (systemd EnvironmentFile, mode 0600).
# Apply edits with: systemctl restart pipped
PIPPED_HOST=${PIPPED_HOST}
PIPPED_PORT=${PIPPED_PORT}
PIPPED_FRONTEND_HOST=${PIPPED_FRONTEND_HOST}
PIPPED_API_HOST=${PIPPED_API_HOST}
PIPPED_PROXY_HOST=${PIPPED_PROXY_HOST}
PIPPED_API_URL=${PIPPED_API_URL}
PIPPED_PROXY_URL=${PIPPED_PROXY_URL}
PIPPED_PROXY_PORT=${PIPPED_PROXY_PORT}
PIPPED_BG_HELPER_PORT=${PIPPED_BG_HELPER_PORT}
PIPPED_VAR=${PIPPED_VAR_DIR}
PIPPED_CONFIG=${PIPPED_CONFIG_FILE}
EOF
  )
fi
chmod 600 "$PIPPED_ENV_FILE"
msg_ok "Seeded Pipped service environment"

msg_info "Seeding Pipped backend config and PostgreSQL database"
if [[ -s "$PIPPED_CONFIG_FILE" ]]; then
  msg_info "Existing ${PIPPED_CONFIG_FILE} preserved; database password not regenerated"
else
  pipped_db_password="$(openssl rand -hex 32)"
  (
    umask 077
    : >"$PIPPED_DB_CREDS_FILE"
  )
  PG_DB_NAME="pipped" PG_DB_USER="pipped" PG_DB_PASS="$pipped_db_password" PG_DB_CREDS_FILE="$PIPPED_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$PIPPED_DB_CREDS_FILE"
  if ! pipped_seed_config "$PIPPED_SAMPLE_CONFIG" "$pipped_db_password"; then
    unset pipped_db_password
    exit 1
  fi
  unset pipped_db_password
  msg_ok "Generated Pipped PostgreSQL password into the mode-0600 config and ${PIPPED_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$PIPPED_CONFIG_FILE"
chown "$PIPPED_SERVICE_USER:$PIPPED_SERVICE_USER" "$(dirname -- "$PIPPED_CONFIG_FILE")" "$PIPPED_CONFIG_FILE"
chown -R "$PIPPED_SERVICE_USER:$PIPPED_SERVICE_USER" "$PIPPED_VAR_DIR"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/pipped.service
[Unit]
Description=Pipped privacy-friendly YouTube frontend (backend, proxy, bg-helper, nginx router)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=${PIPPED_SERVICE_USER}
Group=${PIPPED_SERVICE_USER}
EnvironmentFile=${PIPPED_ENV_FILE}
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/pipped
WorkingDirectory=/opt/pipped
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q pipped
systemctl restart pipped
msg_ok "Created Service"

msg_info "Waiting for Pipped frontend and API health probes"
if ! pipped_wait_for_health; then
  msg_error "Pipped did not pass the frontend/API health probes within 180 seconds on $(pipped_env_host):$(pipped_env_port). Check: journalctl -u pipped -u postgresql"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$PIPPED_VERSION_FILE"
msg_ok "Pipped frontend and API health probes passed"

case "$(pipped_env_host)" in
127.* | localhost)
  msg_info "Note: Pipped binds loopback ($(pipped_env_host):$(pipped_env_port)) in plain HTTP. For LAN or public use set PIPPED_HOST/PIPPED_PORT in ${PIPPED_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart pipped."
  ;;
*)
  msg_info "Warning: Pipped binds $(pipped_env_host):$(pipped_env_port) in plain HTTP. Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: three hostnames are required (frontend ${PIPPED_FRONTEND_HOST}, API ${PIPPED_API_HOST}, proxy ${PIPPED_PROXY_HOST} by default). Preset var_pipped_frontend_host / var_pipped_api_host / var_pipped_proxy_host and var_pipped_*_url values for real public names; the TLS reverse proxy must forward all three public hostnames preserving Host."
msg_info "Note: PostgreSQL 17 runs in this container (database and user pipped); Liquibase migrations run at backend startup. The backend internal port ${PIPPED_BACKEND_PORT} binds all interfaces upstream-side, so restrict it with the Proxmox/container firewall; the internal proxy ${PIPPED_PROXY_PORT} and bg-helper ${PIPPED_BG_HELPER_PORT} bind loopback only."
msg_info "Note: Pipped is AGPL-3.0-only (all four upstream components). The bundled bg-helper generates YouTube PoTokens; YouTube bans server IPs for public instances, so route egress through a VPN, HTTP(S) proxy, or IPv6 rotator before exposing the service."

motd_ssh
customize
cleanup_lxc

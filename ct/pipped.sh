#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/TeamPiped/Piped

APP="Pipped"
var_tags="${var_tags:-media;youtube;privacy}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-6144}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Piped needs three absolute hostnames (frontend, API, proxy); empty
# keeps localhost / pipedapi.localhost / pipedproxy.localhost with
# https:// URLs.
export var_pipped_host="${var_pipped_host:-}"
export var_pipped_port="${var_pipped_port:-}"
export var_pipped_frontend_host="${var_pipped_frontend_host:-}"
export var_pipped_api_host="${var_pipped_api_host:-}"
export var_pipped_proxy_host="${var_pipped_proxy_host:-}"
export var_pipped_frontend_url="${var_pipped_frontend_url:-}"
export var_pipped_api_url="${var_pipped_api_url:-}"
export var_pipped_proxy_url="${var_pipped_proxy_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/pipped-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="pipped"
var_install="${NSAPP}-install"
color
catch_errors

PIPPED_BASE_DIR="/opt/pipped"
PIPPED_RELEASES_DIR="/opt/pipped/releases"
PIPPED_CURRENT_LINK="/opt/pipped/current"
PIPPED_ENV_FILE="/opt/pipped/pipped.env"
PIPPED_CONFIG_FILE="/opt/pipped/etc/pipped/config.properties"
PIPPED_VAR_DIR="/opt/pipped/var/pipped"
PIPPED_VERSION_FILE="/opt/pipped/.installed_version"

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
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

pipped_env_port() {
  local port=""
  if [[ -s "$PIPPED_ENV_FILE" ]]; then
    port="$(pipped_env_value PIPPED_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18158"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18158"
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
  frontend_host="$(pipped_env_hostname PIPPED_FRONTEND_HOST localhost)"
  api_host="$(pipped_env_hostname PIPPED_API_HOST pipedapi.localhost)"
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

pipped_resolve_repo_commit() {
  local repo="$1" sha=""
  sha="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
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

pipped_build_staging() {
  local version="$1" backend_sha="$2" frontend_sha="$3" proxy_sha="$4" bg_sha="$5" staging_dir="$6"
  local build_tmp libexec_dir backend_jar
  build_tmp="$(mktemp -d)" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  mkdir -p "${build_tmp}/backend" "${build_tmp}/frontend" "${build_tmp}/proxy" "${build_tmp}/bg-helper" "${build_tmp}/home" "${build_tmp}/proxy-root" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  : >"${build_tmp}/home/.npmrc" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
    -o "${build_tmp}/backend.tar.gz" "https://github.com/TeamPiped/Piped-Backend/archive/${backend_sha}.tar.gz" \
    || ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
      -o "${build_tmp}/frontend.tar.gz" "https://github.com/TeamPiped/Piped/archive/${frontend_sha}.tar.gz" \
    || ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
      -o "${build_tmp}/proxy.tar.gz" "https://github.com/TeamPiped/piped-proxy/archive/${proxy_sha}.tar.gz" \
    || ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
      -o "${build_tmp}/bg-helper.tar.gz" "https://github.com/TeamPiped/bg-helper-server/archive/${bg_sha}.tar.gz"; then
    rm -rf "$build_tmp"
    return 1
  fi

  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/backend.tar.gz" -C "${build_tmp}/backend" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/frontend.tar.gz" -C "${build_tmp}/frontend" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/proxy.tar.gz" -C "${build_tmp}/proxy" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/bg-helper.tar.gz" -C "${build_tmp}/bg-helper" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  rm -rf "$staging_dir" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  libexec_dir="${staging_dir}/libexec"
  mkdir -p "${staging_dir}/bin" "${staging_dir}/share/pipped" "${libexec_dir}/frontend" "${libexec_dir}/bg-helper" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      cd "${build_tmp}/backend" &&
      ./gradlew --no-daemon shadowJar
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  backend_jar="$(find "${build_tmp}/backend/build/libs" -maxdepth 1 -name '*-all.jar' | head -n 1)"
  if [[ -z "$backend_jar" || ! -f "$backend_jar" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "$backend_jar" "${libexec_dir}/piped.jar" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  printf '%s\n' "$version" >"${libexec_dir}/VERSION" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      export CI=true &&
      { unset VITE_PIPED_INSTANCES || true; } &&
      export VITE_PIPED_API="https://PIPPED_API_HOST_PLACEHOLDER" &&
      export VITE_PIPED_PROXY="https://PIPPED_PROXY_HOST_PLACEHOLDER" &&
      cd "${build_tmp}/frontend" &&
      pnpm install --frozen-lockfile --store-dir "${build_tmp}/pnpm-store" &&
      pnpm build &&
      ./localizefonts.sh
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  if [[ ! -f "${build_tmp}/frontend/dist/index.html" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "${build_tmp}/frontend/dist/." "${libexec_dir}/frontend/" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export PATH="/root/.cargo/bin:${PATH}" &&
      export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      cd "${build_tmp}/proxy" &&
      cargo install --locked --root "${build_tmp}/proxy-root" --path .
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  if [[ ! -x "${build_tmp}/proxy-root/bin/piped-proxy" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  install -m 0755 "${build_tmp}/proxy-root/bin/piped-proxy" "${libexec_dir}/piped-proxy" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! python3 - "${build_tmp}/bg-helper" <<'PY'; then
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
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi

  if ! (
    export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      export CI=true &&
      cd "${build_tmp}/bg-helper" &&
      bun install --ignore-scripts --frozen-lockfile --backend=copyfile &&
      bun run build
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  if [[ ! -f "${build_tmp}/bg-helper/dist/index.js" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "${build_tmp}/bg-helper/dist/index.js" "${libexec_dir}/bg-helper/index.js" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  cp -a "${build_tmp}/bg-helper/node_modules" "${libexec_dir}/bg-helper/node_modules" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  cat >"${libexec_dir}/nginx-mime.types" <<'MIME' || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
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

  cat >"${staging_dir}/share/pipped/config.properties" <<'PROPS' || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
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

  pipped_write_launcher "${libexec_dir}/pipped" "$version" "$backend_sha" "$frontend_sha" "$proxy_sha" "$bg_sha" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  ln -s ../libexec/pipped "${staging_dir}/bin/pipped" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  rm -rf "$build_tmp"
  return 0
}

pipped_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$PIPPED_CURRENT_LINK"
    ln -sf "${PIPPED_CURRENT_LINK}/bin/pipped" /usr/local/bin/pipped
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart pipped || true
    if pipped_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the frontend/API health probe; check journalctl -u pipped"
    fi
  else
    msg_error "Rollback failed (previous release unavailable); check journalctl -u pipped"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$PIPPED_CURRENT_LINK" || ! -x "${PIPPED_CURRENT_LINK}/bin/pipped" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$PIPPED_ENV_FILE" ]]; then
    msg_error "Pipped env file ${PIPPED_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PIPPED_CONFIG_FILE" ]]; then
    msg_error "Pipped config file ${PIPPED_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  export PATH="/root/.cargo/bin:${PATH}"
  if ! command -v java >/dev/null 2>&1 || ! command -v pnpm >/dev/null 2>&1 || ! command -v cargo >/dev/null 2>&1 || ! command -v bun >/dev/null 2>&1 || ! command -v nginx >/dev/null 2>&1; then
    msg_error "Java, Node.js/pnpm, Rust, Bun, and nginx toolchains are required for native updates; reinstall ${APP}."
    exit 1
  fi

  local backend_sha frontend_sha proxy_sha bg_sha target_version
  msg_info "Checking latest ${APP} upstream commits"
  backend_sha="$(pipped_resolve_repo_commit "TeamPiped/Piped-Backend")" || {
    msg_error "Failed to resolve TeamPiped/Piped-Backend HEAD commit"
    exit 1
  }
  frontend_sha="$(pipped_resolve_repo_commit "TeamPiped/Piped")" || {
    msg_error "Failed to resolve TeamPiped/Piped HEAD commit"
    exit 1
  }
  proxy_sha="$(pipped_resolve_repo_commit "TeamPiped/piped-proxy")" || {
    msg_error "Failed to resolve TeamPiped/piped-proxy HEAD commit"
    exit 1
  }
  bg_sha="$(pipped_resolve_repo_commit "TeamPiped/bg-helper-server")" || {
    msg_error "Failed to resolve TeamPiped/bg-helper-server HEAD commit"
    exit 1
  }
  target_version="${backend_sha:0:12}-${frontend_sha:0:8}-${proxy_sha:0:8}-${bg_sha:0:8}"

  local installed_version=""
  if [[ -s "$PIPPED_VERSION_FILE" ]]; then
    installed_version="$(<"$PIPPED_VERSION_FILE")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$target_version" ]]; then
    msg_ok "No update required. ${APP} is already at ${target_version}"
    exit 0
  fi

  local release_dir="${PIPPED_RELEASES_DIR}/${target_version}"
  local staging_dir="${release_dir}.staging"
  msg_info "Building ${APP} (${target_version}) natively"
  if ! pipped_build_staging "$target_version" "$backend_sha" "$frontend_sha" "$proxy_sha" "$bg_sha" "$staging_dir"; then
    msg_error "Native build of ${APP} (${target_version}) failed; active installation unchanged"
    exit 1
  fi

  local previous_target=""
  previous_target="$(readlink -f "$PIPPED_CURRENT_LINK" 2>/dev/null || true)"
  systemctl stop pipped || true
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "$staging_dir" "$release_dir"
  ln -sfn "$release_dir" "$PIPPED_CURRENT_LINK"
  ln -sf "${PIPPED_CURRENT_LINK}/bin/pipped" /usr/local/bin/pipped
  msg_ok "Staged ${APP} (${target_version})"

  msg_info "Restarting Service"
  if ! systemctl restart pipped; then
    msg_error "Failed to restart ${APP} on ${target_version}; rolling back"
    pipped_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if pipped_wait_for_health; then
    printf '%s\n' "$target_version" >"$PIPPED_VERSION_FILE"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the frontend/API health probe on ${target_version}; rolling back"
  pipped_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Pipped frontend (plain HTTP on the container address; the embedded nginx router has no TLS listener configured):%s\n%s%s%s%s:18158%s\n%s%s Service settings: /opt/pipped/pipped.env (mode 0600); backend config with the generated PostgreSQL password: /opt/pipped/etc/pipped/config.properties (mode 0600); operator copy of the database credentials: /root/pipped-db-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s Three hostnames are required (frontend localhost, API pipedapi.localhost, proxy pipedproxy.localhost by default, with https URLs). For LAN or public use preset var_pipped_frontend_host / var_pipped_api_host / var_pipped_proxy_host and the optional *_url values before creating the container, or edit /opt/pipped/pipped.env and /opt/pipped/etc/pipped/config.properties and restart: systemctl restart pipped. Put a TLS reverse proxy forwarding all three public hostnames preserving Host in front of the loopback bind; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s PostgreSQL 17 runs in this container (database and user pipped); the backend runs Liquibase migrations at startup. The backend internal port 18259 binds ALL interfaces upstream-side (no host knob), so restrict it with the Proxmox/container firewall; the internal proxy 18260 and bg-helper 18261 bind loopback only.%s\n%s%s YouTube bans server IPs for public instances: route backend/proxy egress through a VPN, HTTP(S) proxy, or IPv6 rotator, and review the bundled bg-helper PoToken helper plus the upstream public RYD/SponsorBlock/instance-list defaults before exposing the service.%s\n%s%s Licence: AGPL-3.0-only (all four upstream Piped components); review upstream terms before distribution.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

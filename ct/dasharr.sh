#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Arcadia-Solutions/Dasharr

APP="Dasharr"
var_tags="${var_tags:-media;torrents;dashboard}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps loopback 127.0.0.1:18030 (plain HTTP; front it with a
# TLS reverse proxy for LAN/public use).
export var_dasharr_host="${var_dasharr_host:-}"
export var_dasharr_port="${var_dasharr_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/dasharr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="dasharr"
var_install="${NSAPP}-install"
color
catch_errors

DASHARR_ROOT="/opt/dasharr"
DASHARR_RELEASES_DIR="${DASHARR_ROOT}/releases"
DASHARR_ENV_FILE="${DASHARR_ROOT}/dasharr.env"
DASHARR_CURRENT="${DASHARR_ROOT}/current"
DASHARR_LAUNCHER="${DASHARR_CURRENT}/bin/dasharr"
DASHARR_BIN="/usr/local/bin/dasharr"
DASHARR_VERSION_FILE="${DASHARR_ROOT}/.installed_version"
DASHARR_SERVICE="dasharr"
DASHARR_DEFAULT_HOST="127.0.0.1"
DASHARR_DEFAULT_PORT="18030"
DASHARR_HTTP_OK="200"
DASHARR_PROBE_DEADLINE=120
SWAGGER_UI_URL="https://github.com/swagger-api/swagger-ui/archive/refs/tags/v5.17.14.zip"
SWAGGER_UI_SHA256="481244d0812097b11fbaeef79f71d942b171617f9c9f9514e63acbe13e71ccdc"

dasharr_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DASHARR_ENV_FILE" 2>/dev/null | tail -n 1
}

dasharr_config_host() {
  local host=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    host="$(dasharr_env_value DASHARR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$DASHARR_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

dasharr_config_port() {
  local port=""
  if [[ -s "$DASHARR_ENV_FILE" ]]; then
    port="$(dasharr_env_value DASHARR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$DASHARR_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="$DASHARR_DEFAULT_PORT"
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
  host="$(dasharr_probe_host "$(dasharr_config_host)")"
  port="$(dasharr_config_port)"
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
  [[ "$code" == "$DASHARR_HTTP_OK" ]]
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

dasharr_resolve_latest_tag() {
  local tag=""
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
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

dasharr_build_staging() {
  local tag="$1" staging_dir="$2"
  local build_tmp archive_url libexec_dir
  build_tmp="$(mktemp -d)" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  archive_url="https://github.com/Arcadia-Solutions/Dasharr/archive/refs/tags/${tag}.tar.gz"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
    -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
    -o "${build_tmp}/swagger-ui.zip" "$SWAGGER_UI_URL"; then
    rm -rf "$build_tmp"
    return 1
  fi
  if ! printf '%s  %s\n' "$SWAGGER_UI_SHA256" "${build_tmp}/swagger-ui.zip" | sha256sum -c - >/dev/null 2>&1; then
    rm -rf "$build_tmp"
    return 1
  fi

  mkdir -p "${build_tmp}/src" "${build_tmp}/home" "${build_tmp}/cargo-root"
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi

  rm -rf "$staging_dir" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  libexec_dir="${staging_dir}/libexec"
  mkdir -p "${staging_dir}/bin" "${libexec_dir}/frontend" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      export CI=true &&
      cd "${build_tmp}/src/frontend" &&
      npm ci --no-audit --no-fund --maxsockets 1 --fetch-retries=5 \
        --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000 &&
      npx vite build
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "${build_tmp}/src/frontend/dist/." "${libexec_dir}/frontend/" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export PATH="/root/.cargo/bin:${PATH}" &&
      export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      export SQLX_OFFLINE=true &&
      export SWAGGER_UI_DOWNLOAD_URL="file://${build_tmp}/swagger-ui.zip" &&
      cd "${build_tmp}/src" &&
      cargo install --locked --root "${build_tmp}/cargo-root" --path backend
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  if [[ ! -x "${build_tmp}/cargo-root/bin/dasharr" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  install -m 0755 "${build_tmp}/cargo-root/bin/dasharr" "${libexec_dir}/dasharr-backend" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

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

  dasharr_write_launcher "${libexec_dir}/dasharr" "${tag#v}" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  ln -s ../libexec/dasharr "${staging_dir}/bin/dasharr" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  rm -rf "$build_tmp"
  return 0
}

dasharr_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$DASHARR_CURRENT"
    ln -sf "$DASHARR_LAUNCHER" "$DASHARR_BIN"
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart "$DASHARR_SERVICE" || true
    if dasharr_wait_for_http; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the HTTP probe; check journalctl -u ${DASHARR_SERVICE}"
    fi
  else
    msg_error "Rollback failed (previous release unavailable); check journalctl -u ${DASHARR_SERVICE}"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$DASHARR_CURRENT" || ! -x "$DASHARR_LAUNCHER" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$DASHARR_ENV_FILE" ]]; then
    msg_error "${APP} env file ${DASHARR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  export PATH="/root/.cargo/bin:${PATH}"
  if ! command -v cargo >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1 || ! command -v nginx >/dev/null 2>&1; then
    msg_error "Rust, Node.js, and nginx are required for native updates; reinstall ${APP}."
    exit 1
  fi
  local lock_fd=""
  exec {lock_fd}>"${DASHARR_ROOT}/.update.lock" || {
    msg_error "Failed to open ${DASHARR_ROOT}/.update.lock"
    exit 1
  }
  if ! flock -n "$lock_fd"; then
    msg_error "Another ${APP} update is already running; refusing concurrent run"
    exit 1
  fi

  local target_tag="${DASHARR_VERSION:-latest}"
  if [[ "$target_tag" == "latest" ]]; then
    msg_info "Checking latest ${APP} upstream release"
    if ! target_tag="$(dasharr_resolve_latest_tag)"; then
      msg_error "Failed to resolve latest ${APP} release from GitHub"
      exit 1
    fi
  fi

  local installed_version=""
  if [[ -s "$DASHARR_VERSION_FILE" ]]; then
    installed_version="$(<"$DASHARR_VERSION_FILE")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "${target_tag#v}" ]]; then
    msg_ok "No update required. ${APP} is already at ${installed_version}"
    exit 0
  fi

  local release_dir="${DASHARR_RELEASES_DIR}/${target_tag#v}"
  local staging_dir="${release_dir}.staging"
  msg_info "Building ${APP} ${target_tag} natively"
  if ! dasharr_build_staging "$target_tag" "$staging_dir"; then
    msg_error "Native build of ${APP} ${target_tag} failed; active installation unchanged"
    exit 1
  fi

  local previous_target=""
  previous_target="$(readlink -f "$DASHARR_CURRENT" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "$staging_dir" "$release_dir"
  ln -sfn "$release_dir" "$DASHARR_CURRENT"
  ln -sf "$DASHARR_LAUNCHER" "$DASHARR_BIN"
  msg_ok "Staged ${APP} ${target_tag}"

  msg_info "Restarting Service"
  if ! systemctl restart "$DASHARR_SERVICE"; then
    msg_error "Failed to restart ${APP} on ${target_tag}; rolling back"
    dasharr_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if dasharr_wait_for_http; then
    printf '%s\n' "${target_tag#v}" >"$DASHARR_VERSION_FILE"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the HTTP probe on ${target_tag}; rolling back"
  dasharr_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Bound inside container to http://127.0.0.1:18030 (override with var_dasharr_host/var_dasharr_port or /opt/dasharr/dasharr.env):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18030${CL}"

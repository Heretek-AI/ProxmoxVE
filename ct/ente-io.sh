#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ente-io/ente

APP="Ente"
var_tags="${var_tags:-photos;backup;encryption;auth}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-6144}"
var_disk="${var_disk:-24}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps loopback 127.0.0.1:18101 and http://127.0.0.1:18101 /
# http://127.0.0.1:3002 origins (plain HTTP; front with a TLS reverse
# proxy for LAN or public use).
export var_ente_io_host="${var_ente_io_host:-}"
export var_ente_io_port="${var_ente_io_port:-}"
export var_ente_io_api_origin="${var_ente_io_api_origin:-}"
export var_ente_io_albums_origin="${var_ente_io_albums_origin:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ente-io-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ente-io"
var_install="${NSAPP}-install"
color
catch_errors

ENTE_BASE_DIR="/opt/ente-io"
ENTE_RELEASES_DIR="/opt/ente-io/releases"
ENTE_CURRENT_LINK="/opt/ente-io/current"
ENTE_ENV_FILE="/opt/ente-io/ente-io.env"
ENTE_VERSION_FILE="/opt/ente-io/.installed_version"
readonly ENTE_LOOPBACK="127.0.0.1"
ENTE_DEFAULT_HOST="$ENTE_LOOPBACK"
ENTE_DEFAULT_PORT="18101"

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
  '' | *[!A-Za-z0-9.:-]*)
    host="$ENTE_DEFAULT_HOST"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$host"
}

ente_io_env_port() {
  local port=""
  if [[ -s "$ENTE_ENV_FILE" ]]; then
    port="$(ente_io_env_value ENTE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$ENTE_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ENTE_DEFAULT_PORT"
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

ente_io_resolve_latest_commit() {
  local sha=""
  sha="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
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

ente_io_build_staging() {
  local version="$1" staging_dir="$2"
  local build_tmp archive_url libexec_dir
  build_tmp="$(mktemp -d)" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  archive_url="https://github.com/ente-io/ente/archive/${version}.tar.gz"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 \
    -o "${build_tmp}/src.tar.gz" "$archive_url"; then
    rm -rf "$build_tmp"
    return 1
  fi
  mkdir -p "${build_tmp}/src" "${build_tmp}/home" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  : >"${build_tmp}/home/.npmrc" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  if ! tar --no-same-owner --strip-components=1 -xzf "${build_tmp}/src.tar.gz" -C "${build_tmp}/src"; then
    rm -rf "$build_tmp"
    return 1
  fi

  if ! python3 - "${build_tmp}/src" <<'PY'; then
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
    rm -rf "$build_tmp"
    return 1
  fi

  rm -rf "$staging_dir" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  libexec_dir="${staging_dir}/libexec"
  mkdir -p "${staging_dir}/bin" "${libexec_dir}/museum" "${libexec_dir}/web/photos" "${libexec_dir}/web/albums" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      export CGO_ENABLED=0 &&
      export GIT_COMMIT="${version:0:7}" &&
      cd "${build_tmp}/src/server" &&
      go build -ldflags "-s -w" -trimpath -o "${libexec_dir}/museum/museum" ./cmd/museum
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "${build_tmp}/src/server/configurations" "${libexec_dir}/museum/configurations" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  cp -a "${build_tmp}/src/server/migrations" "${libexec_dir}/museum/migrations" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  cp -a "${build_tmp}/src/server/mail-templates" "${libexec_dir}/museum/mail-templates" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  cp -a "${build_tmp}/src/server/web-templates" "${libexec_dir}/museum/web-templates" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

  if ! (
    export PATH="/root/.cargo/bin:${PATH}" &&
      export HOME="${build_tmp}/home" &&
      export RUSTUP_HOME="/root/.rustup" &&
      export CARGO_HOME="/root/.cargo" &&
      export CI=true &&
      export NEXT_TELEMETRY_DISABLED=1 &&
      export NEXT_PUBLIC_ENTE_ENDPOINT="ENTE_API_ORIGIN_PLACEHOLDER" &&
      cd "${build_tmp}/src/web" &&
      npm ci --ignore-scripts --no-audit --no-fund --maxsockets 1 --fetch-retries=5 \
        --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000 &&
      npm run build:photos &&
      npm run build:albums
  ); then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi

  if [[ ! -f "${build_tmp}/src/web/apps/photos/out/index.html" ]] || [[ ! -f "${build_tmp}/src/web/apps/albums/out/index.html" ]]; then
    rm -rf "$build_tmp" "$staging_dir"
    return 1
  fi
  cp -a "${build_tmp}/src/web/apps/photos/out/." "${libexec_dir}/web/photos/" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  cp -a "${build_tmp}/src/web/apps/albums/out/." "${libexec_dir}/web/albums/" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }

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

  ente_io_write_launcher "${libexec_dir}/ente-io" "$version" "${version:0:7}" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  ln -s ../libexec/ente-io "${staging_dir}/bin/ente-io" || { rm -rf "$build_tmp" "$staging_dir"; return 1; }
  rm -rf "$build_tmp"
  return 0
}

ente_io_rollback_and_probe() {
  local previous_target="$1" failed_dir="${2:-}"
  if [[ -n "$previous_target" && -d "$previous_target" ]]; then
    ln -sfn "$previous_target" "$ENTE_CURRENT_LINK"
    ln -sf "${ENTE_CURRENT_LINK}/bin/ente-io" /usr/local/bin/ente-io
    if [[ -n "$failed_dir" && "$failed_dir" != "$previous_target" ]]; then
      rm -rf "$failed_dir"
    fi
    systemctl restart ente-io || true
    if ente_io_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /ping probe; check journalctl -u ente-io"
    fi
  else
    msg_error "Rollback failed (previous release unavailable); check journalctl -u ente-io"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$ENTE_CURRENT_LINK" || ! -x "${ENTE_CURRENT_LINK}/bin/ente-io" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$ENTE_ENV_FILE" ]]; then
    msg_error "Ente env file ${ENTE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  export PATH="/root/.cargo/bin:${PATH}"
  if ! command -v go >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1 || ! command -v cargo >/dev/null 2>&1 || ! command -v nginx >/dev/null 2>&1; then
    msg_error "Go, Node.js, Rust, and nginx are required for native updates; reinstall ${APP}."
    exit 1
  fi

  local target_version="${ENTE_VERSION:-latest}"
  if [[ "$target_version" == "latest" ]]; then
    msg_info "Checking latest ${APP} upstream commit"
    if ! target_version="$(ente_io_resolve_latest_commit)"; then
      msg_error "Failed to resolve latest ${APP} commit from GitHub"
      exit 1
    fi
  fi

  local installed_version=""
  if [[ -s "$ENTE_VERSION_FILE" ]]; then
    installed_version="$(<"$ENTE_VERSION_FILE")"
  fi
  if [[ -n "$installed_version" && "$installed_version" == "$target_version" ]]; then
    msg_ok "No update required. ${APP} is already at ${target_version:0:12}"
    exit 0
  fi

  local release_dir="${ENTE_RELEASES_DIR}/${target_version}"
  local staging_dir="${release_dir}.staging"
  msg_info "Building ${APP} (${target_version:0:12}) natively"
  if ! ente_io_build_staging "$target_version" "$staging_dir"; then
    msg_error "Native build of ${APP} (${target_version:0:12}) failed; active installation unchanged"
    exit 1
  fi

  local previous_target=""
  previous_target="$(readlink -f "$ENTE_CURRENT_LINK" 2>/dev/null || true)"
  if [[ -n "$previous_target" && "$previous_target" == "$release_dir" ]]; then
    previous_target="${release_dir}.previous.$$"
    rm -rf "$previous_target"
    mv "$release_dir" "$previous_target"
  fi
  rm -rf "$release_dir"
  mv "$staging_dir" "$release_dir"
  ln -sfn "$release_dir" "$ENTE_CURRENT_LINK"
  ln -sf "${ENTE_CURRENT_LINK}/bin/ente-io" /usr/local/bin/ente-io
  msg_ok "Staged ${APP} (${target_version:0:12})"

  msg_info "Restarting Service"
  if ! systemctl restart ente-io; then
    msg_error "Failed to restart ${APP} on ${target_version:0:12}; rolling back"
    ente_io_rollback_and_probe "$previous_target" "$release_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  if ente_io_wait_for_health; then
    printf '%s\n' "$target_version" >"$ENTE_VERSION_FILE"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /ping probe on ${target_version:0:12}; rolling back"
  ente_io_rollback_and_probe "$previous_target" "$release_dir"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Bound inside container to http://127.0.0.1:18101 (override with var_ente_io_host/var_ente_io_port or /opt/ente-io/ente-io.env):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18101${CL}"

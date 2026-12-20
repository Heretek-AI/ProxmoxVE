#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jellyfin/jellyfin-vue

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Honest scope: Jellyfin Vue (jellyfin/jellyfin-vue) is a browser-only
# Vue 3 static SPA with no server process, database, or account system.
# Built natively from source with Node.js 24 + pnpm and served by nginx
# on loopback 127.0.0.1:18114 by default.
JELLYFIN_VUE_VERSION="${JELLYFIN_VUE_VERSION:-latest}"
JELLYFIN_VUE_REF="${JELLYFIN_VUE_REF:-master}"
JELLYFIN_VUE_HOST="${JELLYFIN_VUE_HOST:-${var_jellyfin_vue_host:-127.0.0.1}}"
JELLYFIN_VUE_PORT="${JELLYFIN_VUE_PORT:-${var_jellyfin_vue_port:-18114}}"

JELLYFIN_VUE_BASE_DIR="/opt/jellyfin-vue"
JELLYFIN_VUE_RELEASES_DIR="${JELLYFIN_VUE_BASE_DIR}/releases"
JELLYFIN_VUE_CURRENT_LINK="${JELLYFIN_VUE_BASE_DIR}/current"
JELLYFIN_VUE_VAR_DIR="${JELLYFIN_VUE_BASE_DIR}/var/jellyfin-vue"
JELLYFIN_VUE_ENV_FILE="${JELLYFIN_VUE_BASE_DIR}/jellyfin-vue.env"
JELLYFIN_VUE_CONFIG_FILE="${JELLYFIN_VUE_BASE_DIR}/config.json"
JELLYFIN_VUE_SAMPLE_CONFIG="${JELLYFIN_VUE_BASE_DIR}/share/config.json"
JELLYFIN_VUE_VERSION_FILE="${JELLYFIN_VUE_BASE_DIR}/.installed_version"
JELLYFIN_VUE_LAUNCHER="/usr/local/bin/jellyfin-vue"

jellyfin_vue_host_valid() {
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

jellyfin_vue_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! jellyfin_vue_port_valid JELLYFIN_VUE_PORT "$JELLYFIN_VUE_PORT"; then
  exit 1
fi
if ! jellyfin_vue_host_valid "$JELLYFIN_VUE_HOST"; then
  msg_error "Invalid JELLYFIN_VUE_HOST value: $JELLYFIN_VUE_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$JELLYFIN_VUE_VERSION" != "latest" && (! "$JELLYFIN_VUE_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$JELLYFIN_VUE_VERSION" == *".."*) ]]; then
  msg_error "Invalid JELLYFIN_VUE_VERSION value: $JELLYFIN_VUE_VERSION"
  exit 1
fi

jellyfin_vue_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$JELLYFIN_VUE_ENV_FILE" 2>/dev/null | tail -n 1
}

jellyfin_vue_env_host() {
  local host=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    host="$(jellyfin_vue_env_value JELLYFIN_VUE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$JELLYFIN_VUE_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

jellyfin_vue_env_port() {
  local port=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    port="$(jellyfin_vue_env_value JELLYFIN_VUE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$JELLYFIN_VUE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$JELLYFIN_VUE_PORT"
  fi
  printf '%s\n' "$port"
}

jellyfin_vue_probe_host() {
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

jellyfin_vue_health_once() {
  local probe_url="$1" config_url="$2" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  if [[ "$code" != "200" || "$body" != *"<title>Jellyfin Vue</title>"* ]]; then
    return 1
  fi
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$config_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"routerMode"'* ]]
}

jellyfin_vue_wait_for_health() {
  local probe_host port deadline probe_url config_url
  local probe_scheme="http"
  probe_host="$(jellyfin_vue_probe_host "$(jellyfin_vue_env_host)")"
  port="$(jellyfin_vue_env_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    config_url="http://127.0.0.1:${port}/config.json"
    ;;
  *)
    probe_url="${probe_scheme}://${probe_host}:${port}/"
    config_url="${probe_scheme}://${probe_host}:${port}/config.json"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if jellyfin_vue_health_once "$probe_url" "$config_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

jellyfin_vue_resolve_commit() {
  if [[ "$JELLYFIN_VUE_VERSION" != "latest" ]]; then
    printf '%s\n' "$JELLYFIN_VUE_VERSION"
    return 0
  fi
  local commit_json sha
  commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/jellyfin/jellyfin-vue/commits/${JELLYFIN_VUE_REF}")" || return 1
  sha="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    return 1
  fi
  printf '%s\n' "$sha"
}

jellyfin_vue_anchor_index() {
  local index_file="$1"
  if [[ ! -f "$index_file" ]]; then
    msg_error "static site index.html missing from build output"
    return 1
  fi
  if grep -qi '<base[[:space:]]' "$index_file"; then
    return 0
  fi
  if ! grep -qi '<head[^>]*>' "$index_file"; then
    msg_error "static site index.html missing <head> element"
    return 1
  fi
  local tmp_index
  tmp_index="$(mktemp)"
  awk 'BEGIN{done=0} {if(!done && tolower($0) ~ /<head[^>]*>/){sub(/<head[^>]*>/, "&\n    <base href=\"/\">"); done=1} print}' "$index_file" >"$tmp_index"
  chmod 0644 "$tmp_index"
  mv -f "$tmp_index" "$index_file"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install"
  exit 1
fi
msg_ok "Installed Dependencies (nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

NODE_VERSION="24" NODE_MODULE="pnpm" setup_nodejs

msg_info "Resolving Jellyfin Vue upstream source"
TARGET_VERSION="$(jellyfin_vue_resolve_commit)" || {
  msg_error "Failed to resolve Jellyfin Vue upstream commit from GitHub"
  exit 1
}
msg_ok "Resolved Jellyfin Vue (${TARGET_VERSION})"

msg_info "Building Jellyfin Vue (${TARGET_VERSION})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/jellyfin/jellyfin-vue/archive/${TARGET_VERSION}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Jellyfin Vue archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export CI=true
  export IS_STABLE=0
  export COMMIT_HASH="$TARGET_VERSION"
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  cd "${BUILD_TMP}/src/packages/frontend"
  $STD pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
  $STD pnpm build
)

if [[ ! -f "${BUILD_TMP}/src/packages/frontend/dist/index.html" ]] || [[ ! -f "${BUILD_TMP}/src/packages/frontend/dist/config.json" ]]; then
  msg_error "Jellyfin Vue build did not produce packages/frontend/dist/{index.html,config.json}"
  exit 1
fi

RELEASE_DIR="${JELLYFIN_VUE_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/site" "${JELLYFIN_VUE_BASE_DIR}/share"
cp -a "${BUILD_TMP}/src/packages/frontend/dist/." "${RELEASE_DIR}.staging/site/"
jellyfin_vue_anchor_index "${RELEASE_DIR}.staging/site/index.html"
cp -f "${BUILD_TMP}/src/packages/frontend/public/config.json" "$JELLYFIN_VUE_SAMPLE_CONFIG"
chmod 0644 "$JELLYFIN_VUE_SAMPLE_CONFIG"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$JELLYFIN_VUE_CURRENT_LINK"
msg_ok "Built Jellyfin Vue (${TARGET_VERSION})"

msg_info "Installing Jellyfin Vue nginx launcher"
cat <<'EOF' >"${JELLYFIN_VUE_BASE_DIR}/nginx-mime.types"
types {
    text/html html htm shtml;
    text/css css;
    text/javascript js mjs;
    text/markdown md;
    text/plain txt;
    text/xml xml;
    application/json json importmap.json;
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
    font/woff woff;
    font/woff2 woff2;
    font/ttf ttf;
    font/otf otf;
    audio/mpeg mp3;
    audio/ogg ogg;
    video/mp4 mp4;
    video/webm webm;
}
EOF
chmod 0644 "${JELLYFIN_VUE_BASE_DIR}/nginx-mime.types"

_launcher_tmp="$(mktemp "${JELLYFIN_VUE_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

JELLYFIN_VUE_BASE_DIR="/opt/jellyfin-vue"
JELLYFIN_VUE_SITE_DIR="${JELLYFIN_VUE_BASE_DIR}/current/site"
JELLYFIN_VUE_VAR="${JELLYFIN_VUE_VAR:-/opt/jellyfin-vue/var/jellyfin-vue}"
JELLYFIN_VUE_HOST="${JELLYFIN_VUE_HOST:-127.0.0.1}"
JELLYFIN_VUE_PORT="${JELLYFIN_VUE_PORT:-18114}"
JELLYFIN_VUE_NGINX="${JELLYFIN_VUE_NGINX:-nginx}"

case "${1:-}" in
--version)
  if [[ -s "${JELLYFIN_VUE_BASE_DIR}/.installed_version" ]]; then
    printf 'jellyfin-vue %s\n' "$(cat "${JELLYFIN_VUE_BASE_DIR}/.installed_version")"
  else
    printf 'jellyfin-vue unknown\n'
  fi
  exit 0
  ;;
-h | --help)
  printf 'Usage: jellyfin-vue [--version]\n'
  exit 0
  ;;
"")
  ;;
*)
  printf 'jellyfin-vue: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

if [[ ! "$JELLYFIN_VUE_PORT" =~ ^[0-9]+$ ]] || ((JELLYFIN_VUE_PORT < 1 || JELLYFIN_VUE_PORT > 65535)) || [[ ! "$JELLYFIN_VUE_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'jellyfin-vue: error: invalid JELLYFIN_VUE_HOST/JELLYFIN_VUE_PORT\n' >&2
  exit 1
fi

if [[ ! -f "${JELLYFIN_VUE_SITE_DIR}/index.html" ]]; then
  printf 'jellyfin-vue: error: static site missing at %s\n' "$JELLYFIN_VUE_SITE_DIR" >&2
  exit 1
fi

run_dir="${JELLYFIN_VUE_VAR}/run/nginx"
mkdir -p "${run_dir}/logs" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
chmod 0755 "$JELLYFIN_VUE_VAR" "${JELLYFIN_VUE_VAR}/run" "$run_dir" \
  "${run_dir}/logs" "${run_dir}/tmp" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
run_dir="$(cd "$run_dir" && pwd -P)"
site_dir="$(cd "$JELLYFIN_VUE_SITE_DIR" && pwd -P)"
cp "${JELLYFIN_VUE_BASE_DIR}/nginx-mime.types" "${run_dir}/mime.types"
chmod 0644 "${run_dir}/mime.types"

config_tmp="${run_dir}/config.json.tmp"
if [[ -n "${JELLYFIN_VUE_CONFIG_FILE:-}" ]]; then
  if [[ ! -s "$JELLYFIN_VUE_CONFIG_FILE" ]]; then
    printf 'jellyfin-vue: error: JELLYFIN_VUE_CONFIG_FILE is missing or empty: %s\n' "$JELLYFIN_VUE_CONFIG_FILE" >&2
    exit 1
  fi
  cp "$JELLYFIN_VUE_CONFIG_FILE" "$config_tmp"
else
  if [[ "${HISTORY_ROUTER_MODE:-}" == "0" ]]; then
    router_mode="hash"
  else
    router_mode="history"
  fi
  if [[ "${DISABLE_SERVER_SELECTION:-}" == "1" ]]; then
    allow_server_selection="false"
  else
    allow_server_selection="true"
  fi
  servers_json=""
  if [[ -n "${DEFAULT_SERVERS:-}" ]]; then
    case "$DEFAULT_SERVERS" in
    *'"'* | *\\* | *$'\n'* | *$'\r'* | *$'\t'*)
      printf 'jellyfin-vue: error: DEFAULT_SERVERS contains unsupported characters\n' >&2
      exit 1
      ;;
    *)
      ;;
    esac
    remaining="$DEFAULT_SERVERS"
    while :; do
      if [[ "$remaining" == *","* ]]; then
        server="${remaining%%,*}"
        remaining="${remaining#*,}"
        more=1
      else
        server="$remaining"
        remaining=""
        more=0
      fi
      if [[ -n "$server" ]]; then
        if [[ -n "$servers_json" ]]; then
          servers_json+=", "
        fi
        servers_json+="\"$server\""
      fi
      if ((more == 0)); then
        break
      fi
    done
  fi
  printf '{\n  "defaultServerURLs": [%s],\n  "allowServerSelection": %s,\n  "routerMode": "%s"\n}\n' \
    "$servers_json" "$allow_server_selection" "$router_mode" >"$config_tmp"
fi
chmod 0644 "$config_tmp"
mv -f "$config_tmp" "${run_dir}/config.json"

cat >"${run_dir}/nginx.conf" <<NGINXCONF
pid "${run_dir}/nginx.pid";
error_log "${run_dir}/logs/error.log";
worker_processes 1;
events { worker_connections 1024; }
http {
    access_log "${run_dir}/logs/access.log";
    client_body_temp_path "${run_dir}/tmp/client_body";
    proxy_temp_path "${run_dir}/tmp/proxy";
    fastcgi_temp_path "${run_dir}/tmp/fastcgi";
    uwsgi_temp_path "${run_dir}/tmp/uwsgi";
    scgi_temp_path "${run_dir}/tmp/scgi";
    include "${run_dir}/mime.types";
    default_type application/octet-stream;
    sendfile on;
    server {
        listen ${JELLYFIN_VUE_HOST}:${JELLYFIN_VUE_PORT};
        server_name localhost;
        root "${site_dir}";
        index index.html;
        location = /config.json {
            alias "${run_dir}/config.json";
            add_header Cache-Control "no-store";
        }
        location / { try_files \$uri \$uri/ /index.html; }
    }
}
NGINXCONF
exec "$JELLYFIN_VUE_NGINX" -c "${run_dir}/nginx.conf" -p "$run_dir" -g 'daemon off;'
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$JELLYFIN_VUE_LAUNCHER"
msg_ok "Installed Jellyfin Vue nginx launcher"

msg_info "Preparing Jellyfin Vue runtime directories and environment"
mkdir -p \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/logs" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/client_body" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/proxy" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/uwsgi" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/scgi"
chmod 0755 "${JELLYFIN_VUE_BASE_DIR}/var" "$JELLYFIN_VUE_VAR_DIR" "${JELLYFIN_VUE_VAR_DIR}/run" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx" "${JELLYFIN_VUE_VAR_DIR}/run/nginx/logs" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp" "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/client_body" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/proxy" "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/uwsgi" "${JELLYFIN_VUE_VAR_DIR}/run/nginx/tmp/scgi"

if [[ -s "$JELLYFIN_VUE_CONFIG_FILE" ]]; then
  chmod 0644 "$JELLYFIN_VUE_CONFIG_FILE"
  msg_info "Existing ${JELLYFIN_VUE_CONFIG_FILE} preserved"
else
  cp "$JELLYFIN_VUE_SAMPLE_CONFIG" "$JELLYFIN_VUE_CONFIG_FILE"
  chmod 0644 "$JELLYFIN_VUE_CONFIG_FILE"
  msg_ok "Seeded ${JELLYFIN_VUE_CONFIG_FILE} from upstream sample (mode 0644)"
fi

if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
  chmod 600 "$JELLYFIN_VUE_ENV_FILE"
  msg_info "Existing ${JELLYFIN_VUE_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf 'JELLYFIN_VUE_HOST=%s\n' "$JELLYFIN_VUE_HOST"
      printf 'JELLYFIN_VUE_PORT=%s\n' "$JELLYFIN_VUE_PORT"
      printf 'JELLYFIN_VUE_VAR=%s\n' "$JELLYFIN_VUE_VAR_DIR"
      printf 'JELLYFIN_VUE_CONFIG_FILE=%s\n' "$JELLYFIN_VUE_CONFIG_FILE"
    } >"$JELLYFIN_VUE_ENV_FILE"
  )
  chmod 600 "$JELLYFIN_VUE_ENV_FILE"
  msg_ok "Seeded ${JELLYFIN_VUE_ENV_FILE} (mode 0600)"
fi
msg_ok "Prepared Jellyfin Vue runtime directories and environment"

msg_info "Creating systemd Service"
systemctl disable --now nginx >/dev/null 2>&1 || true
cat <<EOF >/etc/systemd/system/jellyfin-vue.service
[Unit]
Description=Jellyfin Vue Web Client (nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${JELLYFIN_VUE_ENV_FILE}
ExecStart=${JELLYFIN_VUE_LAUNCHER}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${JELLYFIN_VUE_VAR_DIR}
ProtectHome=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_SETUID CAP_SETGID
LockPersonality=yes
RestrictRealtime=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q jellyfin-vue
if ! systemctl restart jellyfin-vue; then
  msg_error "jellyfin-vue service failed to start; inspect journalctl -u jellyfin-vue"
  exit 1
fi

msg_info "Waiting for Jellyfin Vue web client to answer on / and /config.json"
if ! jellyfin_vue_wait_for_health; then
  msg_error "Jellyfin Vue did not become ready on $(jellyfin_vue_probe_host "$(jellyfin_vue_env_host)"):$(jellyfin_vue_env_port); check journalctl -u jellyfin-vue"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$JELLYFIN_VUE_VERSION_FILE"
msg_ok "Created and verified systemd Service"

motd_ssh
customize
cleanup_lxc

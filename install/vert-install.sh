#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/VERT-sh/VERT

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Vert (VERT-sh/VERT) is a SvelteKit static file converter PWA built natively
# from source with Bun and served via host nginx on loopback 127.0.0.1:18127.
VERT_VERSION="${VERT_VERSION:-latest}"
VERT_REF="${VERT_REF:-main}"
VERT_HOST="${VERT_HOST:-${var_vert_host:-127.0.0.1}}"
VERT_PORT="${VERT_PORT:-${var_vert_port:-18127}}"

VERT_BASE_DIR="/opt/vert"
VERT_RELEASES_DIR="${VERT_BASE_DIR}/releases"
VERT_CURRENT_LINK="${VERT_BASE_DIR}/current"
VERT_VAR_DIR="${VERT_BASE_DIR}/var/vert"
VERT_ENV_FILE="${VERT_BASE_DIR}/vert.env"
VERT_VERSION_FILE="${VERT_BASE_DIR}/.installed_version"
VERT_LAUNCHER="/usr/local/bin/vert"
readonly VERT_DEFAULT_HOST="127.0.0.1"
readonly VERT_DEFAULT_PORT="18127"

vert_host_valid() {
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

vert_port_valid() {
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

if ! vert_port_valid VERT_PORT "$VERT_PORT"; then
  exit 1
fi
if ! vert_host_valid "$VERT_HOST"; then
  msg_error "Invalid VERT_HOST value: $VERT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$VERT_VERSION" != "latest" && (! "$VERT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$VERT_VERSION" == *".."*) ]]; then
  msg_error "Invalid VERT_VERSION value: $VERT_VERSION"
  exit 1
fi

vert_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$VERT_ENV_FILE" 2>/dev/null | tail -n 1
}

vert_env_port() {
  local port=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    port="$(vert_env_value VERT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$VERT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$VERT_PORT"
  fi
  printf '%s\n' "$port"
}

vert_env_host() {
  local host=""
  if [[ -s "$VERT_ENV_FILE" ]]; then
    host="$(vert_env_value VERT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$VERT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

vert_probe_host() {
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

vert_wait_for_site() {
  local probe_host port deadline code probe_url
  local probe_scheme="http"
  probe_host="$(vert_probe_host "$(vert_env_host)")"
  port="$(vert_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      ;;
    esac
    sleep 3
  done
  return 1
}

vert_seed_env_file() {
  if [[ -s "$VERT_ENV_FILE" ]]; then
    chmod 600 "$VERT_ENV_FILE"
    msg_info "Existing ${VERT_ENV_FILE} preserved"
    return 0
  fi
  mkdir -p "$(dirname -- "$VERT_ENV_FILE")"
  (
    umask 077
    {
      printf 'VERT_HOST=%s\n' "$VERT_HOST"
      printf 'VERT_PORT=%s\n' "$VERT_PORT"
      printf 'VERT_VAR=%s\n' "$VERT_VAR_DIR"
    } >"$VERT_ENV_FILE"
  )
  chmod 600 "$VERT_ENV_FILE"
  msg_ok "Seeded ${VERT_ENV_FILE} (mode 0600)"
}

vert_resolve_commit() {
  if [[ "$VERT_VERSION" != "latest" ]]; then
    printf '%s\n' "$VERT_VERSION"
    return 0
  fi
  local commit_json sha
  commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/VERT-sh/VERT/commits/${VERT_REF}")" || return 1
  sha="$(printf '%s\n' "$commit_json" | jq -r '.sha // empty')"
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    return 1
  fi
  printf '%s\n' "$sha"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  unzip
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install"
  exit 1
fi
msg_ok "Installed Dependencies (nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

msg_info "Installing Bun runtime for build"
export BUN_INSTALL="/root/.bun"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash
ln -sf /root/.bun/bin/bun /usr/local/bin/bun
ln -sf /root/.bun/bin/bunx /usr/local/bin/bunx
msg_ok "Installed Bun ($(bun --version))"

msg_info "Resolving Vert upstream source"
TARGET_VERSION="$(vert_resolve_commit)" || {
  msg_error "Failed to resolve Vert upstream commit from GitHub"
  exit 1
}
msg_ok "Resolved Vert (${TARGET_VERSION})"

msg_info "Building Vert (${TARGET_VERSION})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/VERT-sh/VERT/archive/${TARGET_VERSION}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Vert archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  export CI=true
  export PUB_ENV=production
  export PUB_HOSTNAME=localhost
  export PUB_PLAUSIBLE_URL=""
  export PUB_VERTD_URL="https://vertd.vert.sh"
  export PUB_DISABLE_ALL_EXTERNAL_REQUESTS=false
  export PUB_DISABLE_FAILURE_BLOCKS=true
  export PUB_DONATION_URL=""
  export PUB_STRIPE_KEY=""
  export SOURCE_COMMIT="${TARGET_VERSION:0:7}"
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  cd "${BUILD_TMP}/src"
  $STD bun install --frozen-lockfile
  $STD bun run build
)

if [[ ! -f "${BUILD_TMP}/src/build/index.html" ]] || [[ ! -f "${BUILD_TMP}/src/build/sw.js" ]]; then
  msg_error "Vert build did not produce build/index.html and build/sw.js"
  exit 1
fi

RELEASE_DIR="${VERT_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/site"
cp -a "${BUILD_TMP}/src/build/." "${RELEASE_DIR}.staging/site/"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$VERT_CURRENT_LINK"
msg_ok "Built Vert (${TARGET_VERSION})"

msg_info "Installing Vert nginx launcher"
cat <<'EOF' >"${VERT_BASE_DIR}/nginx-mime.types"
types {
    text/html html htm shtml;
    text/css css;
    text/plain txt;
    text/xml xml;
    text/javascript js mjs;
    application/json json;
    application/manifest+json webmanifest;
    application/xml xml;
    application/wasm wasm;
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
    audio/wav wav;
    video/mp4 mp4;
    video/webm webm;
}
EOF
chmod 0644 "${VERT_BASE_DIR}/nginx-mime.types"

_launcher_tmp="$(mktemp "${VERT_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

VERT_BASE_DIR="/opt/vert"
VERT_SITE_DIR="${VERT_BASE_DIR}/current/site"
VERT_VAR="${VERT_VAR:-/opt/vert/var/vert}"
VERT_HOST="${VERT_HOST:-127.0.0.1}"
VERT_PORT="${VERT_PORT:-18127}"
VERT_NGINX="${VERT_NGINX:-nginx}"

case "${1:-}" in
--version)
  if [[ -s "${VERT_BASE_DIR}/.installed_version" ]]; then
    printf 'vert %s\n' "$(cat "${VERT_BASE_DIR}/.installed_version")"
  else
    printf 'vert unknown\n'
  fi
  exit 0
  ;;
-h | --help)
  printf 'Usage: vert [--version]\n'
  exit 0
  ;;
"")
  ;;
*)
  printf 'vert: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

if [[ ! "$VERT_PORT" =~ ^[0-9]+$ ]] || ((VERT_PORT < 1 || VERT_PORT > 65535)) || [[ ! "$VERT_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'vert: error: invalid VERT_HOST/VERT_PORT\n' >&2
  exit 1
fi

if [[ ! -f "${VERT_SITE_DIR}/index.html" ]]; then
  printf 'vert: error: static site missing at %s\n' "$VERT_SITE_DIR" >&2
  exit 1
fi

run_dir="${VERT_VAR}/run/nginx"
mkdir -p "${run_dir}/logs" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
chmod 0755 "$VERT_VAR" "${VERT_VAR}/run" "$run_dir" \
  "${run_dir}/logs" "${run_dir}/tmp" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
run_dir="$(cd "$run_dir" && pwd -P)"
site_dir="$(cd "$VERT_SITE_DIR" && pwd -P)"
cp "${VERT_BASE_DIR}/nginx-mime.types" "${run_dir}/mime.types"
chmod 0644 "${run_dir}/mime.types"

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
    client_max_body_size 10M;
    server {
        listen ${VERT_HOST}:${VERT_PORT};
        server_name localhost;
        root "${site_dir}";
        index index.html;
        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Referrer-Policy "strict-origin-when-cross-origin" always;
        add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
        location / { try_files \$uri \$uri/ /index.html; }
        error_page 404 /index.html;
    }
}
NGINXCONF
exec "$VERT_NGINX" -c "${run_dir}/nginx.conf" -p "$run_dir" -g 'daemon off;'
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$VERT_LAUNCHER"
msg_ok "Installed Vert nginx launcher"

msg_info "Preparing Vert runtime directories and environment"
mkdir -p \
  "${VERT_VAR_DIR}/run/nginx/logs" \
  "${VERT_VAR_DIR}/run/nginx/tmp/client_body" \
  "${VERT_VAR_DIR}/run/nginx/tmp/proxy" \
  "${VERT_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${VERT_VAR_DIR}/run/nginx/tmp/uwsgi" \
  "${VERT_VAR_DIR}/run/nginx/tmp/scgi"
chmod 0755 "${VERT_BASE_DIR}/var" "$VERT_VAR_DIR" "${VERT_VAR_DIR}/run" \
  "${VERT_VAR_DIR}/run/nginx" "${VERT_VAR_DIR}/run/nginx/logs" \
  "${VERT_VAR_DIR}/run/nginx/tmp" "${VERT_VAR_DIR}/run/nginx/tmp/client_body" \
  "${VERT_VAR_DIR}/run/nginx/tmp/proxy" "${VERT_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${VERT_VAR_DIR}/run/nginx/tmp/uwsgi" "${VERT_VAR_DIR}/run/nginx/tmp/scgi"
vert_seed_env_file
msg_ok "Prepared Vert runtime directories and environment"

msg_info "Creating systemd Service"
systemctl disable --now nginx >/dev/null 2>&1 || true
cat <<EOF >/etc/systemd/system/vert.service
[Unit]
Description=Vert Browser File Converter (nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${VERT_ENV_FILE}
ExecStart=${VERT_LAUNCHER}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${VERT_VAR_DIR}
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
systemctl enable -q vert
if ! systemctl restart vert; then
  msg_error "vert service failed to start; inspect journalctl -u vert"
  exit 1
fi

msg_info "Waiting for Vert web client to answer on /"
if ! vert_wait_for_site; then
  msg_error "Vert did not become ready on $(vert_probe_host "$(vert_env_host)"):$(vert_env_port); check journalctl -u vert"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$VERT_VERSION_FILE"
msg_ok "Created and verified systemd Service"

motd_ssh
customize
cleanup_lxc

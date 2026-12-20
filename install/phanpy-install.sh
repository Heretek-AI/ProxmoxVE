#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cheeaun/phanpy

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Phanpy (cheeaun/phanpy) is a pure static Mastodon web client (PWA)
# built natively from GitHub release source with Node.js 24 and served
# via host nginx on loopback 127.0.0.1:18032 by default.
PHANPY_VERSION="${PHANPY_VERSION:-latest}"
PHANPY_HOST="${PHANPY_HOST:-${var_phanpy_host:-127.0.0.1}}"
PHANPY_PORT="${PHANPY_PORT:-${var_phanpy_port:-18032}}"

PHANPY_BASE_DIR="/opt/phanpy"
PHANPY_RELEASES_DIR="${PHANPY_BASE_DIR}/releases"
PHANPY_CURRENT_LINK="${PHANPY_BASE_DIR}/current"
PHANPY_VAR_DIR="${PHANPY_BASE_DIR}/var/phanpy"
PHANPY_ENV_FILE="${PHANPY_BASE_DIR}/phanpy.env"
PHANPY_VERSION_FILE="${PHANPY_BASE_DIR}/.installed_version"
PHANPY_LAUNCHER="/usr/local/bin/phanpy"

phanpy_host_valid() {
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

phanpy_port_valid() {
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

if ! phanpy_port_valid PHANPY_PORT "$PHANPY_PORT"; then
  exit 1
fi
if ! phanpy_host_valid "$PHANPY_HOST"; then
  msg_error "Invalid PHANPY_HOST value: $PHANPY_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$PHANPY_VERSION" != "latest" && (! "$PHANPY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PHANPY_VERSION" == *".."*) ]]; then
  msg_error "Invalid PHANPY_VERSION value: $PHANPY_VERSION"
  exit 1
fi

phanpy_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PHANPY_ENV_FILE" 2>/dev/null | tail -n 1
}

phanpy_env_port() {
  local port=""
  if [[ -s "$PHANPY_ENV_FILE" ]]; then
    port="$(phanpy_env_value PHANPY_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$PHANPY_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$PHANPY_PORT"
  fi
  printf '%s\n' "$port"
}

phanpy_env_host() {
  local host=""
  if [[ -s "$PHANPY_ENV_FILE" ]]; then
    host="$(phanpy_env_value PHANPY_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$PHANPY_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

phanpy_probe_host() {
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

phanpy_wait_for_site() {
  local probe_host port deadline code probe_url
  local probe_scheme="${PHANPY_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PHANPY_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_host="$(phanpy_probe_host "$(phanpy_env_host)")"
  port="$(phanpy_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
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

phanpy_resolve_release() {
  if [[ "$PHANPY_VERSION" != "latest" ]]; then
    printf '%s|%s\n' "$PHANPY_VERSION" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    return 0
  fi
  local rel_json tag pub_at
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/cheeaun/phanpy/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  pub_at="$(printf '%s\n' "$rel_json" | jq -r '.published_at // empty')"
  if [[ -z "$tag" ]]; then
    return 1
  fi
  printf '%s|%s\n' "$tag" "${pub_at:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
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

NODE_VERSION="24" setup_nodejs

msg_info "Resolving Phanpy upstream release"
RELEASE_INFO="$(phanpy_resolve_release)" || {
  msg_error "Failed to resolve latest Phanpy release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_INFO%%|*}"
COMMIT_TIME="${RELEASE_INFO#*|}"
COMMIT_HASH="${TARGET_VERSION##*.}"
msg_ok "Resolved Phanpy (${TARGET_VERSION})"

msg_info "Building Phanpy (${TARGET_VERSION})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/cheeaun/phanpy/archive/refs/tags/${TARGET_VERSION}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Phanpy archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  unset PHANPY_WEBSITE PHANPY_DEFAULT_INSTANCE PHANPY_DEFAULT_INSTANCE_REGISTRATION_URL \
    PHANPY_PRIVACY_POLICY_URL PHANPY_DEFAULT_LANG PHANPY_REFERRER_POLICY \
    PHANPY_LINGVA_INSTANCES PHANPY_TRANSLANG_INSTANCES PHANPY_IMG_ALT_API_URL \
    PHANPY_GIPHY_API_KEY PHANPY_DISALLOW_ROBOTS PHANPY_APP_ERROR_LOGGING PHANPY_DEV
  export PHANPY_CLIENT_NAME="Phanpy"
  export PHANPY_COMMIT_HASH="$COMMIT_HASH"
  export PHANPY_COMMIT_TIME="$COMMIT_TIME"
  export CI=true
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  cd "${BUILD_TMP}/src"
  $STD npm ci --maxsockets 1 --fetch-retries=5 --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
  $STD npm run build
)

if [[ ! -f "${BUILD_TMP}/src/dist/index.html" ]] || [[ ! -f "${BUILD_TMP}/src/dist/compose/index.html" ]]; then
  msg_error "Phanpy build did not produce expected dist output"
  exit 1
fi

RELEASE_DIR="${PHANPY_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/site"
cp -a "${BUILD_TMP}/src/dist/." "${RELEASE_DIR}.staging/site/"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$PHANPY_CURRENT_LINK"
msg_ok "Built Phanpy (${TARGET_VERSION})"

msg_info "Installing Phanpy nginx launcher"
cat <<'EOF' >"${PHANPY_BASE_DIR}/nginx-mime.types"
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
chmod 0644 "${PHANPY_BASE_DIR}/nginx-mime.types"

_launcher_tmp="$(mktemp "${PHANPY_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

PHANPY_BASE_DIR="/opt/phanpy"
PHANPY_SITE_DIR="${PHANPY_BASE_DIR}/current/site"
PHANPY_VAR="${PHANPY_VAR:-/opt/phanpy/var/phanpy}"
PHANPY_HOST="${PHANPY_HOST:-127.0.0.1}"
PHANPY_PORT="${PHANPY_PORT:-18032}"
PHANPY_NGINX="${PHANPY_NGINX:-nginx}"

case "${1:-}" in
--version)
  if [[ -s "${PHANPY_BASE_DIR}/.installed_version" ]]; then
    printf 'phanpy %s\n' "$(cat "${PHANPY_BASE_DIR}/.installed_version")"
  else
    printf 'phanpy unknown\n'
  fi
  exit 0
  ;;
-h | --help)
  printf 'Usage: phanpy [--version]\n'
  exit 0
  ;;
"")
  ;;
*)
  printf 'phanpy: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

if [[ ! "$PHANPY_PORT" =~ ^[0-9]+$ ]] || ((PHANPY_PORT < 1 || PHANPY_PORT > 65535)) || [[ ! "$PHANPY_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'phanpy: error: invalid PHANPY_HOST/PHANPY_PORT\n' >&2
  exit 1
fi

if [[ ! -f "${PHANPY_SITE_DIR}/index.html" ]]; then
  printf 'phanpy: error: static site missing at %s\n' "$PHANPY_SITE_DIR" >&2
  exit 1
fi

run_dir="${PHANPY_VAR}/run/nginx"
mkdir -p "${run_dir}/logs" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
chmod 0755 "$PHANPY_VAR" "${PHANPY_VAR}/run" "$run_dir" \
  "${run_dir}/logs" "${run_dir}/tmp" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
run_dir="$(cd "$run_dir" && pwd -P)"
site_dir="$(cd "$PHANPY_SITE_DIR" && pwd -P)"
cp "${PHANPY_BASE_DIR}/nginx-mime.types" "${run_dir}/mime.types"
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
    server {
        listen ${PHANPY_HOST}:${PHANPY_PORT};
        server_name localhost;
        root "${site_dir}";
        index index.html;
        location / { try_files \$uri \$uri/ /index.html; }
        location = /sw.js {
            add_header Cache-Control "no-cache";
        }
    }
}
NGINXCONF
exec "$PHANPY_NGINX" -c "${run_dir}/nginx.conf" -p "$run_dir" -g 'daemon off;'
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$PHANPY_LAUNCHER"
msg_ok "Installed Phanpy nginx launcher"

msg_info "Preparing Phanpy runtime directories and environment"
mkdir -p \
  "${PHANPY_VAR_DIR}/run/nginx/logs" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp/client_body" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp/proxy" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp/uwsgi" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp/scgi"
chmod 0755 "${PHANPY_BASE_DIR}/var" "$PHANPY_VAR_DIR" "${PHANPY_VAR_DIR}/run" \
  "${PHANPY_VAR_DIR}/run/nginx" "${PHANPY_VAR_DIR}/run/nginx/logs" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp" "${PHANPY_VAR_DIR}/run/nginx/tmp/client_body" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp/proxy" "${PHANPY_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${PHANPY_VAR_DIR}/run/nginx/tmp/uwsgi" "${PHANPY_VAR_DIR}/run/nginx/tmp/scgi"

if [[ -s "$PHANPY_ENV_FILE" ]]; then
  chmod 600 "$PHANPY_ENV_FILE"
  msg_info "Existing ${PHANPY_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf 'PHANPY_HOST=%s\n' "$PHANPY_HOST"
      printf 'PHANPY_PORT=%s\n' "$PHANPY_PORT"
      printf 'PHANPY_VAR=%s\n' "$PHANPY_VAR_DIR"
    } >"$PHANPY_ENV_FILE"
  )
  chmod 600 "$PHANPY_ENV_FILE"
  msg_ok "Seeded ${PHANPY_ENV_FILE} (mode 0600)"
fi
msg_ok "Prepared Phanpy runtime directories and environment"

msg_info "Creating systemd Service"
systemctl disable --now nginx >/dev/null 2>&1 || true
cat <<EOF >/etc/systemd/system/phanpy.service
[Unit]
Description=Phanpy Mastodon Web Client (nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${PHANPY_ENV_FILE}
ExecStart=${PHANPY_LAUNCHER}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${PHANPY_VAR_DIR}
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
systemctl enable -q phanpy
if ! systemctl restart phanpy; then
  msg_error "phanpy service failed to start; inspect journalctl -u phanpy"
  exit 1
fi

msg_info "Waiting for Phanpy web client to answer on /"
if ! phanpy_wait_for_site; then
  msg_error "Phanpy did not become ready on $(phanpy_probe_host "$(phanpy_env_host)"):$(phanpy_env_port); check journalctl -u phanpy"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$PHANPY_VERSION_FILE"
msg_ok "Created and verified systemd Service"

motd_ssh
customize
cleanup_lxc

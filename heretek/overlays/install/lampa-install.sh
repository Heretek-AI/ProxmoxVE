#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/yumata/lampa

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Lampa (yumata/lampa) is a pure static movie/TV catalog web client
# served directly by host nginx on loopback 127.0.0.1:18064 by default.
LAMPA_VERSION="${LAMPA_VERSION:-latest}"
LAMPA_REF="${LAMPA_REF:-main}"
LAMPA_HOST="${LAMPA_HOST:-${var_lampa_host:-127.0.0.1}}"
LAMPA_PORT="${LAMPA_PORT:-${var_lampa_port:-18064}}"

LAMPA_BASE_DIR="/opt/lampa"
LAMPA_RELEASES_DIR="${LAMPA_BASE_DIR}/releases"
LAMPA_CURRENT_LINK="${LAMPA_BASE_DIR}/current"
LAMPA_VAR_DIR="${LAMPA_BASE_DIR}/var/lampa"
LAMPA_ENV_FILE="${LAMPA_BASE_DIR}/lampa.env"
LAMPA_VERSION_FILE="${LAMPA_BASE_DIR}/.installed_version"
LAMPA_LAUNCHER="/usr/local/bin/lampa"

lampa_host_valid() {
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

lampa_port_valid() {
  local name="$1" port="$2" digits=""
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    digits="${port#"${port%%[!0]*}"}"
    ;;
  esac
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! lampa_port_valid LAMPA_PORT "$LAMPA_PORT"; then
  exit 1
fi
LAMPA_PORT="${LAMPA_PORT#"${LAMPA_PORT%%[!0]*}"}"
if ! lampa_host_valid "$LAMPA_HOST"; then
  msg_error "Invalid LAMPA_HOST value: $LAMPA_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$LAMPA_VERSION" != "latest" && (! "$LAMPA_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$LAMPA_VERSION" == *".."*) ]]; then
  msg_error "Invalid LAMPA_VERSION value: $LAMPA_VERSION"
  exit 1
fi

lampa_env_value() {
  local key="$1" raw
  raw="$(sed -n "s/^${key}=//p" "$LAMPA_ENV_FILE" 2>/dev/null | tail -n 1)"
  case "$raw" in
  \"*\")
    raw="${raw#\"}"
    raw="${raw%\"}"
    ;;
  \'*\')
    raw="${raw#\'}"
    raw="${raw%\'}"
    ;;
  *) ;;
  esac
  printf '%s\n' "$raw"
}

lampa_env_port() {
  local port="" digits=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    port="$(lampa_env_value LAMPA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="" ;;
  *) ;;
  esac
  digits="${port#"${port%%[!0]*}"}"
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    printf '%s\n' "$LAMPA_PORT"
    return 0
  fi
  printf '%s\n' "$digits"
}

lampa_env_host() {
  local host=""
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    host="$(lampa_env_value LAMPA_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$LAMPA_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

lampa_probe_host() {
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

lampa_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *"Lampa"* ]]
}

lampa_wait_for_health() {
  local probe_host port deadline probe_url
  local probe_scheme="http"
  probe_host="$(lampa_probe_host "$(lampa_env_host)")"
  port="$(lampa_env_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if lampa_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

lampa_seed_env() {
  if [[ -s "$LAMPA_ENV_FILE" ]]; then
    chmod 600 "$LAMPA_ENV_FILE"
    msg_info "Existing ${LAMPA_ENV_FILE} preserved"
    return 0
  fi
  mkdir -p "$(dirname -- "$LAMPA_ENV_FILE")"
  (
    umask 077
    {
      printf 'LAMPA_HOST=%s\n' "$LAMPA_HOST"
      printf 'LAMPA_PORT=%s\n' "$LAMPA_PORT"
      printf 'LAMPA_VAR=%s\n' "$LAMPA_VAR_DIR"
    } >"$LAMPA_ENV_FILE"
  )
  chmod 600 "$LAMPA_ENV_FILE"
  msg_ok "Seeded ${LAMPA_ENV_FILE} (mode 0600)"
}

lampa_resolve_commit() {
  if [[ "$LAMPA_VERSION" != "latest" ]]; then
    printf '%s\n' "$LAMPA_VERSION"
    return 0
  fi
  local commit_json sha
  commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/yumata/lampa/commits/${LAMPA_REF}")" || return 1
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
  nginx
if ! command -v nginx >/dev/null 2>&1; then
  msg_error "nginx not found on PATH after apt install"
  exit 1
fi
msg_ok "Installed Dependencies (nginx $(nginx -v 2>&1 | sed 's/.*nginx\///'))"

msg_info "Resolving Lampa upstream source"
TARGET_VERSION="$(lampa_resolve_commit)" || {
  msg_error "Failed to resolve Lampa upstream commit from GitHub"
  exit 1
}
msg_ok "Resolved Lampa (${TARGET_VERSION})"

msg_info "Staging Lampa static site (${TARGET_VERSION})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/yumata/lampa/archive/${TARGET_VERSION}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Lampa archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

if [[ ! -f "${BUILD_TMP}/src/index.html" ]] || [[ ! -f "${BUILD_TMP}/src/app.min.js" ]]; then
  msg_error "Lampa source tree missing index.html or app.min.js"
  exit 1
fi

RELEASE_DIR="${LAMPA_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/site"
for entry in "${BUILD_TMP}/src"/* "${BUILD_TMP}/src"/.[!.]*; do
  [[ -e "$entry" ]] || continue
  case "$(basename -- "$entry")" in
  Dockerfile | .dockerignore)
    continue
    ;;
  *)
    cp -a "$entry" "${RELEASE_DIR}.staging/site/"
    ;;
  esac
done

if [[ -f "${RELEASE_DIR}.staging/site/msx/start.json" ]]; then
  lampa_scheme="${LAMPA_PUBLIC_SCHEME:-http}"
  case "$lampa_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid LAMPA_PUBLIC_SCHEME: ${lampa_scheme} (expected http or https)"
    exit 1
    ;;
  esac
  sed -i "s|{domain}|${LAMPA_HOST}:${LAMPA_PORT}|g; s|{PREFIX}|${lampa_scheme}://|g" \
    "${RELEASE_DIR}.staging/site/msx/start.json"
fi

rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$LAMPA_CURRENT_LINK"
msg_ok "Staged Lampa static site (${TARGET_VERSION})"

msg_info "Installing Lampa nginx launcher"
cat <<'EOF' >"${LAMPA_BASE_DIR}/nginx-mime.types"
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
    application/vnd.ms-fontobject eot;
    audio/mpeg mp3;
    audio/ogg ogg;
    video/mp4 mp4;
    video/webm webm;
}
EOF
chmod 0644 "${LAMPA_BASE_DIR}/nginx-mime.types"

_launcher_tmp="$(mktemp "${LAMPA_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

LAMPA_BASE_DIR="/opt/lampa"
LAMPA_SITE_DIR="${LAMPA_BASE_DIR}/current/site"
LAMPA_VAR="${LAMPA_VAR:-/opt/lampa/var/lampa}"
LAMPA_HOST="${LAMPA_HOST:-127.0.0.1}"
LAMPA_PORT="${LAMPA_PORT:-18064}"
LAMPA_NGINX="${LAMPA_NGINX:-nginx}"

case "${1:-}" in
--version)
  if [[ -s "${LAMPA_BASE_DIR}/.installed_version" ]]; then
    printf 'lampa %s\n' "$(cat "${LAMPA_BASE_DIR}/.installed_version")"
  else
    printf 'lampa unknown\n'
  fi
  exit 0
  ;;
-h | --help)
  printf 'Usage: lampa [--version]\n'
  exit 0
  ;;
"")
  ;;
*)
  printf 'lampa: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

if [[ ! "$LAMPA_PORT" =~ ^[0-9]+$ ]] || ((LAMPA_PORT < 1 || LAMPA_PORT > 65535)) || [[ ! "$LAMPA_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'lampa: error: invalid LAMPA_HOST/LAMPA_PORT\n' >&2
  exit 1
fi

if [[ ! -f "${LAMPA_SITE_DIR}/index.html" ]]; then
  printf 'lampa: error: static site missing at %s\n' "$LAMPA_SITE_DIR" >&2
  exit 1
fi

run_dir="${LAMPA_VAR}/run/nginx"
mkdir -p "${run_dir}/logs" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
chmod 0755 "$LAMPA_VAR" "${LAMPA_VAR}/run" "$run_dir" \
  "${run_dir}/logs" "${run_dir}/tmp" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
run_dir="$(cd "$run_dir" && pwd -P)"
site_dir="$(cd "$LAMPA_SITE_DIR" && pwd -P)"
cp "${LAMPA_BASE_DIR}/nginx-mime.types" "${run_dir}/mime.types"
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
        listen ${LAMPA_HOST}:${LAMPA_PORT};
        server_name localhost;
        root "${site_dir}";
        index index.html;
        location / { try_files \$uri \$uri/ /index.html; }
    }
}
NGINXCONF
exec "$LAMPA_NGINX" -c "${run_dir}/nginx.conf" -p "$run_dir" -g 'daemon off;'
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$LAMPA_LAUNCHER"
msg_ok "Installed Lampa nginx launcher"

msg_info "Preparing Lampa runtime directories and environment"
mkdir -p \
  "${LAMPA_VAR_DIR}/run/nginx/logs" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp/client_body" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp/proxy" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp/uwsgi" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp/scgi"
chmod 0755 "${LAMPA_BASE_DIR}/var" "$LAMPA_VAR_DIR" "${LAMPA_VAR_DIR}/run" \
  "${LAMPA_VAR_DIR}/run/nginx" "${LAMPA_VAR_DIR}/run/nginx/logs" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp" "${LAMPA_VAR_DIR}/run/nginx/tmp/client_body" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp/proxy" "${LAMPA_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${LAMPA_VAR_DIR}/run/nginx/tmp/uwsgi" "${LAMPA_VAR_DIR}/run/nginx/tmp/scgi"
lampa_seed_env
msg_ok "Prepared Lampa runtime directories and environment"

msg_info "Creating systemd Service"
systemctl disable --now nginx >/dev/null 2>&1 || true
cat <<EOF >/etc/systemd/system/lampa.service
[Unit]
Description=Lampa Web Client (nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${LAMPA_ENV_FILE}
ExecStart=${LAMPA_LAUNCHER}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${LAMPA_VAR_DIR}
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
systemctl enable -q lampa
if ! systemctl restart lampa; then
  msg_error "lampa service failed to start; inspect journalctl -u lampa"
  exit 1
fi

msg_info "Waiting for Lampa web client to answer on /"
if ! lampa_wait_for_health; then
  msg_error "Lampa did not become ready on $(lampa_probe_host "$(lampa_env_host)"):$(lampa_env_port); check journalctl -u lampa"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$LAMPA_VERSION_FILE"
msg_ok "Created and verified systemd Service"

motd_ssh
customize
cleanup_lxc

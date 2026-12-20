#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mermaid-js/mermaid-live-editor

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Mermaid Live Editor (mermaid-js/mermaid-live-editor) is a purely static
# SvelteKit diagram editor built natively from source with Node.js 26 + pnpm
# and served via host nginx on loopback 127.0.0.1:18029 by default.
MERMAID_LIVE_EDITOR_VERSION="${MERMAID_LIVE_EDITOR_VERSION:-latest}"
MERMAID_LIVE_EDITOR_REF="${MERMAID_LIVE_EDITOR_REF:-master}"
MERMAID_LIVE_EDITOR_HOST="${MERMAID_LIVE_EDITOR_HOST:-${var_mermaid_live_editor_host:-127.0.0.1}}"
MERMAID_LIVE_EDITOR_PORT="${MERMAID_LIVE_EDITOR_PORT:-${var_mermaid_live_editor_port:-18029}}"

MERMAID_LIVE_EDITOR_BASE_DIR="/opt/mermaid-live-editor"
MERMAID_LIVE_EDITOR_RELEASES_DIR="${MERMAID_LIVE_EDITOR_BASE_DIR}/releases"
MERMAID_LIVE_EDITOR_CURRENT_LINK="${MERMAID_LIVE_EDITOR_BASE_DIR}/current"
MERMAID_LIVE_EDITOR_VAR_DIR="${MERMAID_LIVE_EDITOR_BASE_DIR}/var/mermaid-live-editor"
MERMAID_LIVE_EDITOR_ENV_FILE="${MERMAID_LIVE_EDITOR_BASE_DIR}/mermaid-live-editor.env"
MERMAID_LIVE_EDITOR_VERSION_FILE="${MERMAID_LIVE_EDITOR_BASE_DIR}/.installed_version"
MERMAID_LIVE_EDITOR_LAUNCHER="/usr/local/bin/mermaid-live-editor"

mermaid_live_editor_host_valid() {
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

mermaid_live_editor_port_valid() {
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

if ! mermaid_live_editor_port_valid MERMAID_LIVE_EDITOR_PORT "$MERMAID_LIVE_EDITOR_PORT"; then
  exit 1
fi
if ! mermaid_live_editor_host_valid "$MERMAID_LIVE_EDITOR_HOST"; then
  msg_error "Invalid MERMAID_LIVE_EDITOR_HOST value: $MERMAID_LIVE_EDITOR_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$MERMAID_LIVE_EDITOR_VERSION" != "latest" && (! "$MERMAID_LIVE_EDITOR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MERMAID_LIVE_EDITOR_VERSION" == *".."*) ]]; then
  msg_error "Invalid MERMAID_LIVE_EDITOR_VERSION value: $MERMAID_LIVE_EDITOR_VERSION"
  exit 1
fi

mermaid_live_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MERMAID_LIVE_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

mermaid_live_editor_env_port() {
  local port=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    port="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MERMAID_LIVE_EDITOR_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$MERMAID_LIVE_EDITOR_PORT"
  fi
  printf '%s\n' "$port"
}

mermaid_live_editor_env_host() {
  local host=""
  if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
    host="$(mermaid_live_editor_env_value MERMAID_LIVE_EDITOR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$MERMAID_LIVE_EDITOR_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

mermaid_live_editor_probe_host() {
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

mermaid_live_editor_wait_for_site() {
  local probe_host port deadline code probe_url
  local probe_scheme="${MERMAID_LIVE_EDITOR_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid MERMAID_LIVE_EDITOR_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_host="$(mermaid_live_editor_probe_host "$(mermaid_live_editor_env_host)")"
  port="$(mermaid_live_editor_env_port)"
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

mermaid_live_editor_resolve_commit() {
  if [[ "$MERMAID_LIVE_EDITOR_VERSION" != "latest" ]]; then
    printf '%s\n' "$MERMAID_LIVE_EDITOR_VERSION"
    return 0
  fi
  local commit_json sha
  commit_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/mermaid-js/mermaid-live-editor/commits/${MERMAID_LIVE_EDITOR_REF}")" || return 1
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

NODE_VERSION="26" NODE_MODULE="pnpm" setup_nodejs

msg_info "Resolving Mermaid Live Editor upstream source"
TARGET_VERSION="$(mermaid_live_editor_resolve_commit)" || {
  msg_error "Failed to resolve Mermaid Live Editor upstream commit from GitHub"
  exit 1
}
msg_ok "Resolved Mermaid Live Editor (${TARGET_VERSION})"

msg_info "Building Mermaid Live Editor (${TARGET_VERSION})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/mermaid-js/mermaid-live-editor/archive/${TARGET_VERSION}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Mermaid Live Editor archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

(
  unset MERMAID_DOMAIN MERMAID_DOCS_URL MERMAID_ANALYTICS_URL MERMAID_RENDERER_URL \
    MERMAID_KROKI_RENDERER_URL MERMAID_IS_ENABLED_MERMAID_CHART_LINKS \
    MERMAID_PRIVACY_POLICY_URL MERMAID_HIDE_PRIVACY_POLICY
  export MERMAID_BASE_PATH=""
  export HOME="${BUILD_TMP}/home"
  mkdir -p "$HOME"
  : >"${HOME}/.npmrc"
  cd "${BUILD_TMP}/src"
  $STD pnpm install --frozen-lockfile --network-concurrency=1 --fetch-timeout=120000
  $STD pnpm build
)

if [[ ! -f "${BUILD_TMP}/src/docs/index.html" ]]; then
  msg_error "Mermaid Live Editor build did not produce docs/index.html"
  exit 1
fi

RELEASE_DIR="${MERMAID_LIVE_EDITOR_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/site"
cp -a "${BUILD_TMP}/src/docs/." "${RELEASE_DIR}.staging/site/"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$MERMAID_LIVE_EDITOR_CURRENT_LINK"
msg_ok "Built Mermaid Live Editor (${TARGET_VERSION})"

msg_info "Installing Mermaid Live Editor nginx launcher"
cat <<'EOF' >"${MERMAID_LIVE_EDITOR_BASE_DIR}/nginx-mime.types"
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
    audio/mpeg mp3;
    audio/ogg ogg;
    video/mp4 mp4;
    video/webm webm;
}
EOF
chmod 0644 "${MERMAID_LIVE_EDITOR_BASE_DIR}/nginx-mime.types"

_launcher_tmp="$(mktemp "${MERMAID_LIVE_EDITOR_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

MERMAID_LIVE_EDITOR_BASE_DIR="/opt/mermaid-live-editor"
MERMAID_LIVE_EDITOR_SITE_DIR="${MERMAID_LIVE_EDITOR_BASE_DIR}/current/site"
MERMAID_LIVE_EDITOR_VAR="${MERMAID_LIVE_EDITOR_VAR:-/opt/mermaid-live-editor/var/mermaid-live-editor}"
MERMAID_LIVE_EDITOR_HOST="${MERMAID_LIVE_EDITOR_HOST:-127.0.0.1}"
MERMAID_LIVE_EDITOR_PORT="${MERMAID_LIVE_EDITOR_PORT:-18029}"
MERMAID_LIVE_EDITOR_NGINX="${MERMAID_LIVE_EDITOR_NGINX:-nginx}"

case "${1:-}" in
--version)
  if [[ -s "${MERMAID_LIVE_EDITOR_BASE_DIR}/.installed_version" ]]; then
    printf 'mermaid-live-editor %s\n' "$(cat "${MERMAID_LIVE_EDITOR_BASE_DIR}/.installed_version")"
  else
    printf 'mermaid-live-editor unknown\n'
  fi
  exit 0
  ;;
-h | --help)
  printf 'Usage: mermaid-live-editor [--version]\n'
  exit 0
  ;;
"")
  ;;
*)
  printf 'mermaid-live-editor: unknown option: %s\n' "$1" >&2
  exit 2
  ;;
esac

if [[ ! "$MERMAID_LIVE_EDITOR_PORT" =~ ^[0-9]+$ ]] || ((MERMAID_LIVE_EDITOR_PORT < 1 || MERMAID_LIVE_EDITOR_PORT > 65535)) || [[ ! "$MERMAID_LIVE_EDITOR_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'mermaid-live-editor: error: invalid MERMAID_LIVE_EDITOR_HOST/MERMAID_LIVE_EDITOR_PORT\n' >&2
  exit 1
fi

if [[ ! -f "${MERMAID_LIVE_EDITOR_SITE_DIR}/index.html" ]]; then
  printf 'mermaid-live-editor: error: static site missing at %s\n' "$MERMAID_LIVE_EDITOR_SITE_DIR" >&2
  exit 1
fi

run_dir="${MERMAID_LIVE_EDITOR_VAR}/run/nginx"
mkdir -p "${run_dir}/logs" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
chmod 0755 "$MERMAID_LIVE_EDITOR_VAR" "${MERMAID_LIVE_EDITOR_VAR}/run" "$run_dir" \
  "${run_dir}/logs" "${run_dir}/tmp" "${run_dir}/tmp/client_body" "${run_dir}/tmp/proxy" \
  "${run_dir}/tmp/fastcgi" "${run_dir}/tmp/uwsgi" "${run_dir}/tmp/scgi"
run_dir="$(cd "$run_dir" && pwd -P)"
site_dir="$(cd "$MERMAID_LIVE_EDITOR_SITE_DIR" && pwd -P)"
cp "${MERMAID_LIVE_EDITOR_BASE_DIR}/nginx-mime.types" "${run_dir}/mime.types"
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
        listen ${MERMAID_LIVE_EDITOR_HOST}:${MERMAID_LIVE_EDITOR_PORT};
        server_name localhost;
        root "${site_dir}";
        index index.html;
        location / { try_files \$uri /index.html; }
    }
}
NGINXCONF
exec "$MERMAID_LIVE_EDITOR_NGINX" -c "${run_dir}/nginx.conf" -p "$run_dir" -g 'daemon off;'
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$MERMAID_LIVE_EDITOR_LAUNCHER"
msg_ok "Installed Mermaid Live Editor nginx launcher"

msg_info "Preparing Mermaid Live Editor runtime directories and environment"
mkdir -p \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/logs" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/client_body" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/proxy" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/fastcgi" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/uwsgi" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/scgi"
chmod 0755 "${MERMAID_LIVE_EDITOR_BASE_DIR}/var" "$MERMAID_LIVE_EDITOR_VAR_DIR" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run" "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/logs" "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/client_body" "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/proxy" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/fastcgi" "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/uwsgi" \
  "${MERMAID_LIVE_EDITOR_VAR_DIR}/run/nginx/tmp/scgi"

if [[ -s "$MERMAID_LIVE_EDITOR_ENV_FILE" ]]; then
  chmod 600 "$MERMAID_LIVE_EDITOR_ENV_FILE"
  msg_info "Existing ${MERMAID_LIVE_EDITOR_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf 'MERMAID_LIVE_EDITOR_HOST=%s\n' "$MERMAID_LIVE_EDITOR_HOST"
      printf 'MERMAID_LIVE_EDITOR_PORT=%s\n' "$MERMAID_LIVE_EDITOR_PORT"
      printf 'MERMAID_LIVE_EDITOR_VAR=%s\n' "$MERMAID_LIVE_EDITOR_VAR_DIR"
    } >"$MERMAID_LIVE_EDITOR_ENV_FILE"
  )
  chmod 600 "$MERMAID_LIVE_EDITOR_ENV_FILE"
  msg_ok "Seeded ${MERMAID_LIVE_EDITOR_ENV_FILE} (mode 0600)"
fi
msg_ok "Prepared Mermaid Live Editor runtime directories and environment"

msg_info "Creating systemd Service"
systemctl disable --now nginx >/dev/null 2>&1 || true
cat <<EOF >/etc/systemd/system/mermaid-live-editor.service
[Unit]
Description=Mermaid Live Editor Web App (nginx)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${MERMAID_LIVE_EDITOR_ENV_FILE}
ExecStart=${MERMAID_LIVE_EDITOR_LAUNCHER}
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${MERMAID_LIVE_EDITOR_VAR_DIR}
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
systemctl enable -q mermaid-live-editor
if ! systemctl restart mermaid-live-editor; then
  msg_error "mermaid-live-editor service failed to start; inspect journalctl -u mermaid-live-editor"
  exit 1
fi

msg_info "Waiting for Mermaid Live Editor to answer on /"
if ! mermaid_live_editor_wait_for_site; then
  msg_error "Mermaid Live Editor did not become ready on $(mermaid_live_editor_probe_host "$(mermaid_live_editor_env_host)"):$(mermaid_live_editor_env_port); check journalctl -u mermaid-live-editor"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$MERMAID_LIVE_EDITOR_VERSION_FILE"
msg_ok "Created and verified systemd Service"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/m3ue/m3u-editor

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# M3U Editor (m3ue/m3u-editor) ships upstream only as a Docker stack running
# nginx, PHP-FPM, Redis, Horizon, Reverb, cron, PostgreSQL, and m3u-proxy.
# This installer fetches the latest m3ue/m3u-editor and m3ue/m3u-proxy release
# versions directly from GitHub, stages native compose files + launcher under
# /opt/m3u-editor, provisions Docker Engine via setup_docker, seeds mode-0600
# secrets once, pulls the images, and runs the stack under systemd.
M3U_EDITOR_VERSION="${M3U_EDITOR_VERSION:-latest}"
M3U_PROXY_VERSION="${M3U_PROXY_VERSION:-latest}"
M3U_EDITOR_HOST="${M3U_EDITOR_HOST:-${var_m3u_editor_host:-127.0.0.1}}"
M3U_EDITOR_PORT="${M3U_EDITOR_PORT:-${var_m3u_editor_port:-18154}}"
M3U_EDITOR_MODE="${M3U_EDITOR_MODE:-${var_m3u_editor_mode:-proxy}}"

M3U_EDITOR_BASE_DIR="/opt/m3u-editor"
M3U_EDITOR_RELEASES_DIR="${M3U_EDITOR_BASE_DIR}/releases"
M3U_EDITOR_CURRENT_LINK="${M3U_EDITOR_BASE_DIR}/current"
M3U_EDITOR_STATE_DIR="${M3U_EDITOR_BASE_DIR}/var/m3u-editor"
M3U_EDITOR_ENV_FILE="${M3U_EDITOR_BASE_DIR}/m3u-editor.env"
M3U_EDITOR_VERSION_FILE="${M3U_EDITOR_BASE_DIR}/.installed_version"
M3U_EDITOR_SAMPLE_ENV="${M3U_EDITOR_CURRENT_LINK}/share/m3u-editor/m3u-editor.env.example"
M3U_EDITOR_LAUNCHER="/usr/local/bin/m3u-editor"

m3u_editor_host_valid() {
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

m3u_editor_port_valid() {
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

m3u_editor_mode_valid() {
  local mode="$1"
  case "$mode" in
  proxy | aio)
    return 0
    ;;
  *)
    msg_error "Invalid M3U_EDITOR_MODE value: $mode (expected proxy or aio)"
    return 1
    ;;
  esac
}

if ! m3u_editor_port_valid M3U_EDITOR_PORT "$M3U_EDITOR_PORT"; then
  exit 1
fi
M3U_EDITOR_PORT="${M3U_EDITOR_PORT#"${M3U_EDITOR_PORT%%[!0]*}"}"
if ! m3u_editor_host_valid "$M3U_EDITOR_HOST"; then
  msg_error "Invalid M3U_EDITOR_HOST value: $M3U_EDITOR_HOST (expected 127.0.0.1, 0.0.0.0, localhost, or a dotted IPv4 bind)"
  exit 1
fi
if ! m3u_editor_mode_valid "$M3U_EDITOR_MODE"; then
  exit 1
fi
if [[ "$M3U_EDITOR_VERSION" != "latest" && (! "$M3U_EDITOR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$M3U_EDITOR_VERSION" == *".."*) ]]; then
  msg_error "Invalid M3U_EDITOR_VERSION value: $M3U_EDITOR_VERSION"
  exit 1
fi

if [[ -z "${M3U_EDITOR_APP_URL:-}" ]]; then
  case "$M3U_EDITOR_HOST" in
  0.0.0.0 | localhost)
    M3U_EDITOR_APP_URL="http://127.0.0.1:${M3U_EDITOR_PORT}"
    ;;
  127.*)
    M3U_EDITOR_APP_URL="http://${M3U_EDITOR_HOST}:${M3U_EDITOR_PORT}"
    ;;
  *)
    M3U_EDITOR_APP_URL="http://127.0.0.1:${M3U_EDITOR_PORT}"
    ;;
  esac
fi

m3u_editor_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$M3U_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1
}

m3u_editor_env_host() {
  local host=""
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    host="$(m3u_editor_env_value M3U_EDITOR_BIND_HOST)"
  fi
  if ! m3u_editor_host_valid "$host"; then
    host="$M3U_EDITOR_HOST"
  fi
  if ! m3u_editor_host_valid "$host"; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

m3u_editor_env_port() {
  local port="" digits=""
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    port="$(m3u_editor_env_value APP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="" ;;
  *) ;;
  esac
  digits="${port#"${port%%[!0]*}"}"
  if [[ -z "$digits" || ${#digits} -gt 5 ]] || ((10#$digits < 1 || 10#$digits > 65535)); then
    printf '%s\n' "$M3U_EDITOR_PORT"
    return 0
  fi
  printf '%s\n' "$digits"
}

m3u_editor_probe_host() {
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

m3u_editor_render_env() {
  local sample="$1" dest="$2" host="$3" port="$4" mode="$5" app_url="$6"
  local token="$7" pg_password="$8" redis_password="$9"
  local content
  content="$(<"$sample")"
  content="${content//__M3U_EDITOR_MODE__/$mode}"
  content="${content//__M3U_EDITOR_BIND_HOST__/$host}"
  content="${content//__APP_PORT__/$port}"
  content="${content//__APP_URL__/$app_url}"
  content="${content//__PG_PASSWORD__/$pg_password}"
  content="${content//__REDIS_PASSWORD__/$redis_password}"
  content="${content//__M3U_PROXY_TOKEN__/$token}"
  printf '%s\n' "$content" >"$dest"
}

m3u_editor_seed_env_file() {
  local env_file="$1" sample="$2" host="$3" port="$4" mode="$5" app_url="$6"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file"
    msg_info "Existing ${env_file} preserved; secrets not regenerated"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Env sample not found at ${sample}."
    return 1
  fi
  local token pg_password redis_password tmp_env
  token="$(openssl rand -hex 32)"
  pg_password="$(openssl rand -hex 32)"
  redis_password="$(openssl rand -hex 32)"
  tmp_env="$(mktemp "$(dirname -- "$env_file")/.m3u-editor.env.XXXXXX")"
  if ! (
    umask 077
    m3u_editor_render_env "$sample" "$tmp_env" "$host" "$port" "$mode" "$app_url" "$token" "$pg_password" "$redis_password"
  ); then
    rm -f -- "$tmp_env"
    msg_error "Failed to render ${env_file} from the sample."
    return 1
  fi
  chmod 600 "$tmp_env"
  mv -f -- "$tmp_env" "$env_file"
  chmod 600 "$env_file"
  if grep -q '__[A-Z0-9_]*__' "$env_file"; then
    msg_error "Unreplaced placeholder remained in ${env_file}; refusing to use it."
    return 1
  fi
  unset token pg_password redis_password
  msg_info "Generated M3U Editor secrets into ${env_file} (mode 0600, never printed)"
}

m3u_editor_wait_for_health() {
  local host port probe_host deadline code probe_url probe_scheme
  host="$(m3u_editor_env_host)"
  port="$(m3u_editor_env_port)"
  probe_host="$(m3u_editor_probe_host "$host")"
  probe_scheme="${M3U_EDITOR_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid M3U_EDITOR_PROBE_SCHEME: ${probe_scheme}"
    return 1
    ;;
  esac
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="${probe_scheme}://127.0.0.1:${port}/up"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/up"
  fi
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

m3u_editor_resolve_tag() {
  local repo="$1" requested="$2"
  if [[ "$requested" != "latest" ]]; then
    printf '%s\n' "${requested#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/${repo}/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  tag="${tag#v}"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

setup_docker
if ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Compose v2 plugin (docker compose) is missing after setup_docker; cannot run M3U Editor."
  exit 1
fi
msg_ok "Installed Docker with Compose v2"

msg_info "Resolving M3U Editor and M3U Proxy upstream releases"
EDITOR_TAG="$(m3u_editor_resolve_tag "m3ue/m3u-editor" "$M3U_EDITOR_VERSION")" || {
  msg_error "Failed to resolve latest m3ue/m3u-editor release from GitHub"
  exit 1
}
PROXY_TAG="$(m3u_editor_resolve_tag "m3ue/m3u-proxy" "$M3U_PROXY_VERSION" || printf '0.5.3')"
msg_ok "Resolved M3U Editor ${EDITOR_TAG} (proxy ${PROXY_TAG})"

msg_info "Staging M3U Editor Docker Compose assets (${EDITOR_TAG})"
RELEASE_DIR="${M3U_EDITOR_RELEASES_DIR}/${EDITOR_TAG}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/compose" "${RELEASE_DIR}.staging/share/m3u-editor"

cat <<YAML >"${RELEASE_DIR}.staging/compose/proxy.yml"
services:
  m3u-editor:
    image: sparkison/m3u-editor:${EDITOR_TAG}
    environment:
      - TZ=\${TZ:-Etc/UTC}
      - APP_URL=\${APP_URL:?APP_URL is required}
      - APP_PORT=\${APP_PORT:?APP_PORT is required}
      - ENABLE_POSTGRES=true
      - PG_DATABASE=\${PG_DATABASE:-m3ue}
      - PG_USER=\${PG_USER:-m3ue}
      - PG_PASSWORD=\${PG_PASSWORD:?PG_PASSWORD is required}
      - PG_PORT=5432
      - POSTGRES_VERSION=\${POSTGRES_VERSION:-17}
      - POSTGRES_ROLLBACK=\${POSTGRES_ROLLBACK:-false}
      - PG_CLIENT_VERSION=\${PG_CLIENT_VERSION:-}
      - DB_CONNECTION=pgsql
      - DB_HOST=localhost
      - DB_PORT=5432
      - DB_DATABASE=\${PG_DATABASE:-m3ue}
      - DB_USERNAME=\${PG_USER:-m3ue}
      - DB_PASSWORD=\${PG_PASSWORD:?PG_PASSWORD is required}
      - REDIS_ENABLED=false
      - REDIS_SERVER_PORT=\${REDIS_PORT:-6379}
      - REDIS_HOST=redis
      - REDIS_PASSWORD=\${REDIS_PASSWORD:?REDIS_PASSWORD is required}
      - M3U_PROXY_ENABLED=false
      - M3U_PROXY_PORT=\${M3U_PROXY_PORT:-38085}
      - M3U_PROXY_HOST=m3u-proxy
      - M3U_PROXY_TOKEN=\${M3U_PROXY_TOKEN:?M3U_PROXY_TOKEN is required}
    volumes:
      - ./data:/var/www/config
      - pgdata:/var/lib/postgresql/data
      - ./storage:/var/www/html/storage/app/public
    ports:
      - "\${M3U_EDITOR_BIND_HOST:?M3U_EDITOR_BIND_HOST is required}:\${APP_PORT:?APP_PORT is required}:\${APP_PORT:?APP_PORT is required}"
    restart: unless-stopped
    networks:
      - m3u-network
    depends_on:
      m3u-proxy:
        condition: service_healthy
      redis:
        condition: service_healthy
    healthcheck:
      test: ["CMD", "curl", "-f", "http://127.0.0.1:\${APP_PORT:?APP_PORT is required}/up"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 60s

  m3u-proxy:
    image: sparkison/m3u-proxy:${PROXY_TAG}
    environment:
      - API_TOKEN=\${M3U_PROXY_TOKEN:?M3U_PROXY_TOKEN is required}
      - PORT=\${M3U_PROXY_PORT:-38085}
      - REDIS_ENABLED=true
      - REDIS_PORT=\${REDIS_PORT:-6379}
      - REDIS_HOST=redis
      - REDIS_PASSWORD=\${REDIS_PASSWORD:?REDIS_PASSWORD is required}
      - REDIS_DB=6
      - ENABLE_REDIS_POOLING=true
      - LOG_LEVEL=INFO
    restart: unless-stopped
    networks:
      - m3u-network
    depends_on:
      redis:
        condition: service_healthy
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS \"http://127.0.0.1:\${M3U_PROXY_PORT:-38085}/health?api_token=\$\$API_TOKEN\" >/dev/null"]
      interval: 30s
      timeout: 2s
      retries: 12
      start_period: 10s

  redis:
    image: redis:alpine3.22
    environment:
      REDISCLI_AUTH: \${REDIS_PASSWORD:?REDIS_PASSWORD is required}
    volumes:
      - redis-data:/data
    restart: unless-stopped
    command:
      - redis-server
      - --port
      - "6379"
      - --requirepass
      - "\${REDIS_PASSWORD:?REDIS_PASSWORD is required}"
      - --appendonly
      - "no"
      - --save
      - ""
      - --maxmemory
      - 256mb
      - --maxmemory-policy
      - allkeys-lru
      - --loglevel
      - warning
    networks:
      - m3u-network
    healthcheck:
      test: ["CMD", "redis-cli", "-p", "6379", "ping"]
      interval: 10s
      timeout: 5s
      retries: 3
      start_period: 10s

networks:
  m3u-network:
    driver: bridge

volumes:
  pgdata: {}
  redis-data: {}
YAML

cat <<YAML >"${RELEASE_DIR}.staging/compose/aio.yml"
services:
  m3u-editor:
    image: sparkison/m3u-editor:${EDITOR_TAG}
    environment:
      - TZ=\${TZ:-Etc/UTC}
      - APP_URL=\${APP_URL:?APP_URL is required}
      - APP_PORT=\${APP_PORT:?APP_PORT is required}
      - ENABLE_POSTGRES=true
      - PG_DATABASE=\${PG_DATABASE:-m3ue}
      - PG_USER=\${PG_USER:-m3ue}
      - PG_PASSWORD=\${PG_PASSWORD:?PG_PASSWORD is required}
      - PG_PORT=5432
      - POSTGRES_VERSION=\${POSTGRES_VERSION:-17}
      - POSTGRES_ROLLBACK=\${POSTGRES_ROLLBACK:-false}
      - PG_CLIENT_VERSION=\${PG_CLIENT_VERSION:-}
      - DB_CONNECTION=pgsql
      - DB_HOST=localhost
      - DB_PORT=5432
      - DB_DATABASE=\${PG_DATABASE:-m3ue}
      - DB_USERNAME=\${PG_USER:-m3ue}
      - DB_PASSWORD=\${PG_PASSWORD:?PG_PASSWORD is required}
      - REDIS_ENABLED=true
      - REDIS_SERVER_PORT=36790
      - REDIS_HOST=localhost
      - REDIS_PASSWORD=\${M3U_PROXY_TOKEN:?M3U_PROXY_TOKEN is required}
      - M3U_PROXY_ENABLED=true
      - M3U_PROXY_PORT=\${M3U_PROXY_PORT:-38085}
      - M3U_PROXY_HOST=localhost
      - M3U_PROXY_TOKEN=\${M3U_PROXY_TOKEN:?M3U_PROXY_TOKEN is required}
    volumes:
      - ./data:/var/www/config
      - pgdata:/var/lib/postgresql/data
      - ./storage:/var/www/html/storage/app/public
    ports:
      - "\${M3U_EDITOR_BIND_HOST:?M3U_EDITOR_BIND_HOST is required}:\${APP_PORT:?APP_PORT is required}:\${APP_PORT:?APP_PORT is required}"
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "curl", "-f", "http://127.0.0.1:\${APP_PORT:?APP_PORT is required}/up"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 60s

volumes:
  pgdata: {}
YAML

cat <<'ENVSAMPLE' >"${RELEASE_DIR}.staging/share/m3u-editor/m3u-editor.env.example"
# M3U Editor runtime environment (mode 0600).
M3U_EDITOR_MODE=__M3U_EDITOR_MODE__
M3U_EDITOR_BIND_HOST=__M3U_EDITOR_BIND_HOST__
APP_PORT=__APP_PORT__
APP_URL=__APP_URL__
TZ=Etc/UTC
PG_DATABASE=m3ue
PG_USER=m3ue
PG_PASSWORD=__PG_PASSWORD__
REDIS_PASSWORD=__REDIS_PASSWORD__
M3U_PROXY_TOKEN=__M3U_PROXY_TOKEN__
ENVSAMPLE

printf '%s\n' "$EDITOR_TAG" >"${RELEASE_DIR}.staging/.editor_version"
printf '%s\n' "$PROXY_TAG" >"${RELEASE_DIR}.staging/.proxy_version"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$M3U_EDITOR_CURRENT_LINK"
msg_ok "Staged M3U Editor Docker Compose assets (${EDITOR_TAG})"

msg_info "Installing native M3U Editor launcher"
_launcher_tmp="$(mktemp "${M3U_EDITOR_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

M3U_EDITOR_BASE_DIR="/opt/m3u-editor"
M3U_EDITOR_CURRENT="${M3U_EDITOR_BASE_DIR}/current"
M3U_EDITOR_COMPOSE_DIR="${M3U_EDITOR_CURRENT}/compose"
M3U_EDITOR_VAR_ROOT="${M3U_EDITOR_VAR:-${M3U_EDITOR_BASE_DIR}/var/m3u-editor}"
M3U_EDITOR_ENV_FILE="${M3U_EDITOR_ENV_FILE:-${M3U_EDITOR_BASE_DIR}/m3u-editor.env}"

m3u_editor_version() {
  if [[ -s "${M3U_EDITOR_CURRENT}/.editor_version" ]]; then
    cat "${M3U_EDITOR_CURRENT}/.editor_version"
  else
    printf 'unknown\n'
  fi
}

m3u_editor_compose_file() {
  local mode="proxy"
  if [[ -s "$M3U_EDITOR_ENV_FILE" ]]; then
    mode="$(sed -n 's/^M3U_EDITOR_MODE=//p' "$M3U_EDITOR_ENV_FILE" 2>/dev/null | tail -n 1)"
  fi
  case "${mode:-proxy}" in
  proxy)
    printf '%s/proxy.yml\n' "$M3U_EDITOR_COMPOSE_DIR"
    ;;
  aio)
    printf '%s/aio.yml\n' "$M3U_EDITOR_COMPOSE_DIR"
    ;;
  *)
    printf 'm3u-editor: invalid M3U_EDITOR_MODE: %s\n' "$mode" >&2
    exit 1
    ;;
  esac
}

m3u_compose() {
  local compose_file
  compose_file="$(m3u_editor_compose_file)"
  mkdir -p "$M3U_EDITOR_VAR_ROOT" "${M3U_EDITOR_VAR_ROOT}/data" "${M3U_EDITOR_VAR_ROOT}/storage"
  exec docker compose --project-name m3u-editor --project-directory "$M3U_EDITOR_VAR_ROOT" \
    --env-file "$M3U_EDITOR_ENV_FILE" -f "$compose_file" "$@"
}

case "${1:-}" in
--version)
  printf 'm3u-editor %s (docker compose)\n' "$(m3u_editor_version)"
  exit 0
  ;;
-h | --help)
  printf 'Usage: m3u-editor [up|down|stop|pull|config|ps|logs|--version]\n'
  exit 0
  ;;
up)
  shift
  m3u_compose up -d --remove-orphans "$@"
  ;;
down | stop)
  shift
  m3u_compose down --remove-orphans "$@"
  ;;
pull | config | ps | logs)
  cmd="$1"
  shift
  m3u_compose "$cmd" "$@"
  ;;
"")
  m3u_compose up --remove-orphans
  ;;
*)
  printf 'm3u-editor: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$M3U_EDITOR_LAUNCHER"
msg_ok "Installed native M3U Editor launcher"

msg_info "Preparing M3U Editor state directories and service environment"
install -d -m 0750 "$M3U_EDITOR_STATE_DIR" "$M3U_EDITOR_STATE_DIR/data" "$M3U_EDITOR_STATE_DIR/storage"
if ! m3u_editor_seed_env_file "$M3U_EDITOR_ENV_FILE" "$M3U_EDITOR_SAMPLE_ENV" \
  "$M3U_EDITOR_HOST" "$M3U_EDITOR_PORT" "$M3U_EDITOR_MODE" "$M3U_EDITOR_APP_URL"; then
  msg_error "Could not seed ${M3U_EDITOR_ENV_FILE}; refusing to enable the service."
  exit 1
fi
chmod 600 "$M3U_EDITOR_ENV_FILE"
msg_ok "Prepared M3U Editor state and environment"

msg_info "Pulling M3U Editor container images (${EDITOR_TAG})"
if ! M3U_EDITOR_ENV_FILE="$M3U_EDITOR_ENV_FILE" M3U_EDITOR_VAR="$M3U_EDITOR_STATE_DIR" \
  "$M3U_EDITOR_LAUNCHER" pull; then
  msg_error "Pulling container images failed; check Docker Hub connectivity."
  exit 1
fi
msg_ok "Pulled container images"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/m3u-editor.service
[Unit]
Description=M3U Editor IPTV playlist and EPG manager (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=M3U_EDITOR_ENV_FILE=${M3U_EDITOR_ENV_FILE}
Environment=M3U_EDITOR_VAR=${M3U_EDITOR_STATE_DIR}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${M3U_EDITOR_LAUNCHER} up
ExecStop=${M3U_EDITOR_LAUNCHER} down
TimeoutStartSec=0
TimeoutStopSec=120
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q m3u-editor
systemctl restart m3u-editor
msg_ok "Created Service"

msg_info "Waiting for M3U Editor health probe"
if ! m3u_editor_wait_for_health; then
  msg_error "M3U Editor did not pass the /up probe within 300 seconds on $(m3u_editor_env_host):$(m3u_editor_env_port). Check: journalctl -u m3u-editor"
  exit 1
fi
printf '%s\n' "$EDITOR_TAG" >"$M3U_EDITOR_VERSION_FILE"
msg_ok "M3U Editor health probe passed"

motd_ssh
customize
cleanup_lxc

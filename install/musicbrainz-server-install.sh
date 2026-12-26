#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/metabrainz/musicbrainz-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# MusicBrainz Server (metabrainz/musicbrainz-server) runs via upstream's
# metabrainz/musicbrainz-docker multi-container Compose stack (web/API,
# PostgreSQL 18, Valkey 9, mb-solr, SIR indexer). This installer fetches
# the latest metabrainz/musicbrainz-docker release directly from GitHub,
# provisions Docker Engine via setup_docker, generates a mode-0600 env file,
# enforces POSTGRES_PASSWORD via docker-compose.override.yml, builds/seeds
# standalone sample data, and supervises the stack under systemd.
MUSICBRAINZ_SERVER_VERSION="${MUSICBRAINZ_SERVER_VERSION:-latest}"
MUSICBRAINZ_SERVER_HOST="${MUSICBRAINZ_SERVER_HOST:-${var_musicbrainz_server_host:-127.0.0.1}}"
MUSICBRAINZ_SERVER_PORT="${MUSICBRAINZ_SERVER_PORT:-${var_musicbrainz_server_port:-18125}}"
MUSICBRAINZ_SERVER_PUBLIC_HOST="${MUSICBRAINZ_SERVER_PUBLIC_HOST:-${var_musicbrainz_server_public_host:-}}"

MUSICBRAINZ_SERVER_BASE_DIR="/opt/musicbrainz-server"
MUSICBRAINZ_SERVER_RELEASES_DIR="${MUSICBRAINZ_SERVER_BASE_DIR}/releases"
MUSICBRAINZ_SERVER_CURRENT_LINK="${MUSICBRAINZ_SERVER_BASE_DIR}/current"
MUSICBRAINZ_SERVER_VAR_DIR="${MUSICBRAINZ_SERVER_BASE_DIR}/var"
MUSICBRAINZ_SERVER_ENV_FILE="${MUSICBRAINZ_SERVER_BASE_DIR}/musicbrainz-server.env"
MUSICBRAINZ_SERVER_CREDS_FILE="/root/musicbrainz-server-credentials.txt"
MUSICBRAINZ_SERVER_VERSION_FILE="${MUSICBRAINZ_SERVER_BASE_DIR}/.installed_version"
MUSICBRAINZ_SERVER_LAUNCHER="/usr/local/bin/musicbrainz-server"

musicbrainz_server_host_valid() {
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

musicbrainz_server_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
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

musicbrainz_server_public_host_valid() {
  local host="$1"
  [[ -n "$host" ]] || return 1
  if musicbrainz_server_host_valid "$host"; then
    return 0
  fi
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

if ! musicbrainz_server_port_valid MUSICBRAINZ_SERVER_PORT "$MUSICBRAINZ_SERVER_PORT"; then
  exit 1
fi
if ! musicbrainz_server_host_valid "$MUSICBRAINZ_SERVER_HOST"; then
  msg_error "Invalid MUSICBRAINZ_SERVER_HOST value: $MUSICBRAINZ_SERVER_HOST"
  exit 1
fi
if [[ -z "$MUSICBRAINZ_SERVER_PUBLIC_HOST" ]]; then
  case "$MUSICBRAINZ_SERVER_HOST" in
  0.0.0.0 | localhost)
    MUSICBRAINZ_SERVER_PUBLIC_HOST="127.0.0.1"
    ;;
  *)
    MUSICBRAINZ_SERVER_PUBLIC_HOST="$MUSICBRAINZ_SERVER_HOST"
    ;;
  esac
fi
if ! musicbrainz_server_public_host_valid "$MUSICBRAINZ_SERVER_PUBLIC_HOST"; then
  msg_error "Invalid MUSICBRAINZ_SERVER_PUBLIC_HOST value: $MUSICBRAINZ_SERVER_PUBLIC_HOST"
  exit 1
fi
if [[ "$MUSICBRAINZ_SERVER_VERSION" != "latest" && (! "$MUSICBRAINZ_SERVER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$MUSICBRAINZ_SERVER_VERSION" == *".."*) ]]; then
  msg_error "Invalid MUSICBRAINZ_SERVER_VERSION value: $MUSICBRAINZ_SERVER_VERSION"
  exit 1
fi

musicbrainz_server_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MUSICBRAINZ_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

musicbrainz_server_config_host() {
  local host=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    host="$(musicbrainz_server_env_value MUSICBRAINZ_BIND_HOST)"
  fi
  if ! musicbrainz_server_host_valid "$host"; then
    host="$MUSICBRAINZ_SERVER_HOST"
  fi
  if ! musicbrainz_server_host_valid "$host"; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

musicbrainz_server_config_port() {
  local port=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    port="$(musicbrainz_server_env_value MUSICBRAINZ_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$MUSICBRAINZ_SERVER_PORT" ;;
  *) ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18125"
  fi
  printf '%s\n' "$((10#$port))"
}

musicbrainz_server_probe_host() {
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

musicbrainz_server_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 10 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *MusicBrainz* ]]
}

musicbrainz_server_wait_for_health() {
  local bind port host deadline probe_url scheme
  bind="$(musicbrainz_server_config_host)"
  port="$(musicbrainz_server_config_port)"
  host="$(musicbrainz_server_probe_host "$bind")"
  scheme="http"
  if [[ "$host" == "127.0.0.1" ]]; then
    probe_url="${scheme}://127.0.0.1:${port}/"
  else
    probe_url="${host}:${port}/"
  fi
  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    if musicbrainz_server_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

musicbrainz_server_reclaim_disk() {
  if ! command -v docker >/dev/null 2>&1; then
    return 0
  fi
  docker builder prune -af >/dev/null 2>&1 || true
  docker image prune -f >/dev/null 2>&1 || true
}

musicbrainz_server_seed_env() {
  local db_password="$1"
  mkdir -p "$MUSICBRAINZ_SERVER_VAR_DIR"
  chmod 700 "$MUSICBRAINZ_SERVER_VAR_DIR"
  (
    umask 077
    {
      printf '# MusicBrainz Server Docker Compose environment (mode 0600).\n'
      printf '# Written by install/musicbrainz-server-install.sh on first install.\n'
      printf 'MUSICBRAINZ_BIND_HOST=%s\n' "$MUSICBRAINZ_SERVER_HOST"
      printf 'MUSICBRAINZ_PORT=%s\n' "$MUSICBRAINZ_SERVER_PORT"
      printf 'MUSICBRAINZ_PUBLIC_HOST=%s\n' "$MUSICBRAINZ_SERVER_PUBLIC_HOST"
      printf 'MUSICBRAINZ_STANDALONE_SERVER=1\n'
      printf 'MUSICBRAINZ_SERVER_PROCESSES=2\n'
      printf 'POSTGRES_USER=musicbrainz\n'
      printf 'POSTGRES_PASSWORD=%s\n' "$db_password"
    } >"$MUSICBRAINZ_SERVER_ENV_FILE"
  )
  chmod 600 "$MUSICBRAINZ_SERVER_ENV_FILE"
}

musicbrainz_server_resolve_tag() {
  if [[ "$MUSICBRAINZ_SERVER_VERSION" != "latest" ]]; then
    local raw="${MUSICBRAINZ_SERVER_VERSION#v-}"
    printf 'v-%s\n' "${raw#v}"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/metabrainz/musicbrainz-docker/releases/latest")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.tag_name // empty')"
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; MusicBrainz Server needs Docker Engine with the Compose plugin"
  exit 1
fi
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Compose v2 plugin is missing after setup_docker"
  exit 1
fi
msg_ok "Installed Docker ($(docker --version 2>/dev/null || printf 'version unknown'))"

msg_info "Resolving MusicBrainz Docker upstream release"
RELEASE_TAG="$(musicbrainz_server_resolve_tag)" || {
  msg_error "Failed to resolve latest metabrainz/musicbrainz-docker release from GitHub"
  exit 1
}
TARGET_VERSION="${RELEASE_TAG#v-}"
TARGET_VERSION="${TARGET_VERSION#v}"
msg_ok "Resolved MusicBrainz Docker (${RELEASE_TAG})"

msg_info "Staging MusicBrainz Docker stack (${RELEASE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/metabrainz/musicbrainz-docker/archive/refs/tags/${RELEASE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download MusicBrainz Docker archive from ${ARCHIVE_URL}"
  exit 1
}
RELEASE_DIR="${MUSICBRAINZ_SERVER_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/share/musicbrainz-server/docker-stack"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" \
  -C "${RELEASE_DIR}.staging/share/musicbrainz-server/docker-stack"

if [[ ! -f "${RELEASE_DIR}.staging/share/musicbrainz-server/docker-stack/docker-compose.yml" ]]; then
  msg_error "Upstream archive missing docker-compose.yml"
  exit 1
fi

cat <<'YAML' >"${RELEASE_DIR}.staging/share/musicbrainz-server/docker-stack/docker-compose.override.yml"
services:
  db:
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-musicbrainz}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in musicbrainz-server.env}
  musicbrainz:
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-musicbrainz}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in musicbrainz-server.env}
  indexer:
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-musicbrainz}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set in musicbrainz-server.env}
YAML

printf '%s\n' "$RELEASE_TAG" >"${RELEASE_DIR}.staging/.release_tag"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$MUSICBRAINZ_SERVER_CURRENT_LINK"
msg_ok "Staged MusicBrainz Docker stack (${RELEASE_TAG})"

msg_info "Installing native MusicBrainz Server launcher"
_launcher_tmp="$(mktemp "${MUSICBRAINZ_SERVER_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

MUSICBRAINZ_SERVER_BASE_DIR="/opt/musicbrainz-server"
MUSICBRAINZ_SERVER_CURRENT="${MUSICBRAINZ_SERVER_BASE_DIR}/current"
MUSICBRAINZ_SERVER_STACK="${MUSICBRAINZ_SERVER_STACK:-${MUSICBRAINZ_SERVER_CURRENT}/share/musicbrainz-server/docker-stack}"
MUSICBRAINZ_SERVER_VAR="${MUSICBRAINZ_SERVER_VAR:-${MUSICBRAINZ_SERVER_BASE_DIR}/var}"
MUSICBRAINZ_SERVER_ENV_FILE="${MUSICBRAINZ_SERVER_ENV_FILE:-${MUSICBRAINZ_SERVER_BASE_DIR}/musicbrainz-server.env}"
MUSICBRAINZ_SERVER_PROJECT="musicbrainz-server"
MUSICBRAINZ_SERVER_DOCKER="${MUSICBRAINZ_SERVER_DOCKER:-docker}"

die() {
  printf 'musicbrainz-server: error: %s\n' "$*" >&2
  exit 1
}

musicbrainz_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MUSICBRAINZ_SERVER_ENV_FILE" 2>/dev/null | tail -n 1
}

musicbrainz_env_or_default() {
  local key="$1" fallback="$2" val=""
  if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
    val="$(musicbrainz_env_value "$key")"
  fi
  printf '%s\n' "${val:-$fallback}"
}

musicbrainz_release_tag() {
  if [[ -s "${MUSICBRAINZ_SERVER_CURRENT}/.release_tag" ]]; then
    cat "${MUSICBRAINZ_SERVER_CURRENT}/.release_tag"
  else
    printf 'unknown\n'
  fi
}

musicbrainz_compose() {
  local bind_host port public_host standalone pg_password processes compose_bind
  [[ -d "$MUSICBRAINZ_SERVER_STACK" ]] || die "docker-stack directory not found: $MUSICBRAINZ_SERVER_STACK"
  bind_host="$(musicbrainz_env_or_default MUSICBRAINZ_BIND_HOST 127.0.0.1)"
  port="$(musicbrainz_env_or_default MUSICBRAINZ_PORT 18125)"
  public_host="$(musicbrainz_env_or_default MUSICBRAINZ_PUBLIC_HOST 127.0.0.1)"
  standalone="$(musicbrainz_env_or_default MUSICBRAINZ_STANDALONE_SERVER 1)"
  pg_password="$(musicbrainz_env_value POSTGRES_PASSWORD)"
  [[ -n "$pg_password" ]] || die "POSTGRES_PASSWORD is missing from $MUSICBRAINZ_SERVER_ENV_FILE"
  unset pg_password
  processes="$(musicbrainz_env_or_default MUSICBRAINZ_SERVER_PROCESSES 2)"
  case "$bind_host" in
  localhost) compose_bind="127.0.0.1" ;;
  *) compose_bind="$bind_host" ;;
  esac
  export MUSICBRAINZ_DOCKER_HOST_IPADDRCOL="${compose_bind}:"
  export MUSICBRAINZ_WEB_SERVER_HOST="$public_host"
  export MUSICBRAINZ_WEB_SERVER_PORT="$port"
  export MUSICBRAINZ_SERVER_PROCESSES="$processes"
  export MUSICBRAINZ_STANDALONE_SERVER="$standalone"
  local -a compose_args=(
    --project-name "$MUSICBRAINZ_SERVER_PROJECT"
    --project-directory "$MUSICBRAINZ_SERVER_STACK"
    --env-file "$MUSICBRAINZ_SERVER_ENV_FILE"
    -f "${MUSICBRAINZ_SERVER_STACK}/docker-compose.yml"
    -f "${MUSICBRAINZ_SERVER_STACK}/docker-compose.override.yml"
  )
  if [[ "$standalone" == "1" ]]; then
    compose_args+=(-f "${MUSICBRAINZ_SERVER_STACK}/compose/musicbrainz-standalone.yml")
  fi
  env -u POSTGRES_USER -u POSTGRES_PASSWORD \
    "$MUSICBRAINZ_SERVER_DOCKER" compose "${compose_args[@]}" "$@"
}

cmd_seed_sample() {
  local standalone pg_user deadline ready=0 db_state=fresh db_exists="" schema_exists="" artist_exists=""
  standalone="$(musicbrainz_env_or_default MUSICBRAINZ_STANDALONE_SERVER 1)"
  [[ "$standalone" == "1" ]] || die "seed-sample requires MUSICBRAINZ_STANDALONE_SERVER=1"
  pg_user="$(musicbrainz_env_or_default POSTGRES_USER musicbrainz)"
  musicbrainz_compose up -d db
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if musicbrainz_compose exec -T db pg_isready -U "$pg_user" -d postgres >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  ((ready == 1)) || die "PostgreSQL container did not become ready within 180 seconds"
  if ! db_exists="$(musicbrainz_compose exec -T db psql -U "$pg_user" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'musicbrainz_db'")"; then
    die "failed to query PostgreSQL database list"
  fi
  if [[ "$db_exists" != "1" ]]; then
    db_state="fresh"
  else
    if ! schema_exists="$(musicbrainz_compose exec -T db psql -U "$pg_user" -d musicbrainz_db -tAc "SELECT 1 FROM pg_namespace WHERE nspname = 'musicbrainz'")"; then
      die "failed to query musicbrainz schema state"
    fi
    if [[ "$schema_exists" != "1" ]]; then
      db_state="fresh"
    else
      if ! artist_exists="$(musicbrainz_compose exec -T db psql -U "$pg_user" -d musicbrainz_db -tAc "SELECT to_regclass('musicbrainz.artist') IS NOT NULL")"; then
        die "failed to query musicbrainz sample database tables"
      fi
      case "$artist_exists" in
      t | true)
        if ! db_state="$(musicbrainz_compose exec -T db psql -U "$pg_user" -d musicbrainz_db -tAc "
          SELECT CASE
            WHEN EXISTS (SELECT 1 FROM musicbrainz.artist LIMIT 1)
             AND EXISTS (
               SELECT 1
                 FROM pg_constraint c
                 JOIN pg_class r ON r.oid = c.conrelid
                 JOIN pg_namespace n ON n.oid = r.relnamespace
                WHERE c.conname = 'artist_fk_type'
                  AND c.contype = 'f'
                  AND r.relname = 'artist'
                  AND n.nspname = 'musicbrainz'
             )
              THEN 'complete'
            ELSE 'incomplete'
          END
        ")"; then
          die "failed to query musicbrainz sample database state"
        fi
        ;;
      *)
        db_state="incomplete"
        ;;
      esac
    fi
  fi
  case "$db_state" in
  complete)
    printf 'musicbrainz-server: sample database already present; skipping import\n'
    return 0
    ;;
  incomplete)
    die "sample database in musicbrainz_db is incomplete"
    ;;
  fresh)
    ;;
  *)
    die "unexpected sample database state: $db_state"
    ;;
  esac
  musicbrainz_compose run --rm --no-deps musicbrainz createdb.sh -fetch -sample
}

case "${1:-serve}" in
--version | -V)
  printf 'musicbrainz-server %s (docker compose)\n' "$(musicbrainz_release_tag)"
  exit 0
  ;;
--help | -h)
  printf 'Usage: musicbrainz-server [serve|bootstrap|seed-sample|up|down|ps|logs|--version]\n'
  exit 0
  ;;
bootstrap)
  musicbrainz_compose build
  ;;
seed-sample)
  cmd_seed_sample
  ;;
serve)
  musicbrainz_compose up --remove-orphans
  ;;
up)
  shift
  musicbrainz_compose up --remove-orphans "$@"
  ;;
down)
  shift
  musicbrainz_compose down --remove-orphans "$@"
  ;;
ps | logs | pull | build)
  cmd="$1"
  shift
  musicbrainz_compose "$cmd" "$@"
  ;;
*)
  die "unknown command: $1"
  ;;
esac
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$MUSICBRAINZ_SERVER_LAUNCHER"
msg_ok "Installed native MusicBrainz Server launcher"

msg_info "Seeding MusicBrainz Server environment"
if [[ -s "$MUSICBRAINZ_SERVER_ENV_FILE" ]]; then
  msg_info "Existing ${MUSICBRAINZ_SERVER_ENV_FILE} preserved; PostgreSQL password not regenerated"
else
  musicbrainz_server_db_password="$(openssl rand -hex 32)"
  musicbrainz_server_seed_env "$musicbrainz_server_db_password"
  (
    umask 077
    {
      printf '# MusicBrainz Server operator credentials (generated at install time, mode 0600).\n'
      printf 'POSTGRES_USER=musicbrainz\n'
      printf 'POSTGRES_PASSWORD=%s\n' "$musicbrainz_server_db_password"
    } >"$MUSICBRAINZ_SERVER_CREDS_FILE"
  )
  unset musicbrainz_server_db_password
  chmod 600 "$MUSICBRAINZ_SERVER_CREDS_FILE"
  msg_ok "Generated MusicBrainz Server PostgreSQL password into ${MUSICBRAINZ_SERVER_ENV_FILE} and ${MUSICBRAINZ_SERVER_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$MUSICBRAINZ_SERVER_ENV_FILE"

if [[ ! -s "$MUSICBRAINZ_SERVER_CREDS_FILE" ]]; then
  ops_db_password="$(musicbrainz_server_env_value POSTGRES_PASSWORD)"
  if [[ -n "$ops_db_password" ]]; then
    (
      umask 077
      {
        printf '# MusicBrainz Server operator credentials (mode 0600).\n'
        printf 'POSTGRES_USER=musicbrainz\n'
        printf 'POSTGRES_PASSWORD=%s\n' "$ops_db_password"
      } >"$MUSICBRAINZ_SERVER_CREDS_FILE"
    )
  fi
  unset ops_db_password
  chmod 600 "$MUSICBRAINZ_SERVER_CREDS_FILE"
fi

msg_info "Building MusicBrainz Server stack images (Docker Compose)"
if ! MUSICBRAINZ_SERVER_VAR="$MUSICBRAINZ_SERVER_VAR_DIR" MUSICBRAINZ_SERVER_ENV_FILE="$MUSICBRAINZ_SERVER_ENV_FILE" \
  "$MUSICBRAINZ_SERVER_LAUNCHER" bootstrap; then
  msg_error "Building MusicBrainz Server stack images failed."
  exit 1
fi
msg_ok "Built MusicBrainz Server stack images"
# Reclaim the build cache from the first build so a later update has room
# to rebuild before the old images are retired. Named volumes are kept.
musicbrainz_server_reclaim_disk

msg_info "Loading MusicBrainz sample database (standalone mode)"
if ! MUSICBRAINZ_SERVER_VAR="$MUSICBRAINZ_SERVER_VAR_DIR" MUSICBRAINZ_SERVER_ENV_FILE="$MUSICBRAINZ_SERVER_ENV_FILE" \
  "$MUSICBRAINZ_SERVER_LAUNCHER" seed-sample; then
  msg_error "Loading the MusicBrainz sample database failed."
  exit 1
fi
msg_ok "Loaded MusicBrainz sample database"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/musicbrainz-server.service
[Unit]
Description=MusicBrainz Server (Docker Compose)
Documentation=https://github.com/metabrainz/musicbrainz-server
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
Environment=MUSICBRAINZ_SERVER_ENV_FILE=${MUSICBRAINZ_SERVER_ENV_FILE}
Environment=MUSICBRAINZ_SERVER_VAR=${MUSICBRAINZ_SERVER_VAR_DIR}
ExecStart=${MUSICBRAINZ_SERVER_LAUNCHER} serve
ExecStop=${MUSICBRAINZ_SERVER_LAUNCHER} down
WorkingDirectory=${MUSICBRAINZ_SERVER_BASE_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q musicbrainz-server
systemctl restart musicbrainz-server
msg_ok "Created Service"

msg_info "Waiting for MusicBrainz Server root page probe"
if ! musicbrainz_server_wait_for_health; then
  msg_error "MusicBrainz Server did not pass the root page probe within 300 seconds on $(musicbrainz_server_config_host):$(musicbrainz_server_config_port)."
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$MUSICBRAINZ_SERVER_VERSION_FILE"
msg_ok "MusicBrainz Server root page probe passed"
musicbrainz_server_reclaim_disk

motd_ssh
customize
cleanup_lxc

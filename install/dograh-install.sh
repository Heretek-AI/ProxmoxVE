#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dograh-hq/dograh

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Dograh (dograh-hq/dograh) is a self-hosted voice-AI platform deployed
# upstream as a Docker Compose stack: docker-compose.yaml at the pinned
# tag (services postgres/pgvector, redis, minio, api, ui and, under the
# "tunnel" profile, cloudflared). The upstream quickstart is
# scripts/start_docker.sh, which generates .env secrets (OSS_JWT_SECRET is
# required by the compose file), pulls the dograhai/* images and runs
# `docker compose --profile tunnel up`. It prompts interactively before
# starting, so this installer mirrors its non-interactive parts instead:
# pinned compose file (SHA-256 verified), generated .env, compose pull,
# then the stack is started by the dograh systemd service below. Note the
# upstream script defaults REGISTRY to ghcr.io/dograh-hq, but the pinned
# compose file itself defaults to the Docker Hub mirror dograhai/*; this
# installer keeps the compose default (no REGISTRY override) because
# ghcr.io/dograh-hq has no publicly pullable `latest` tag.
# Upstream publishes no checksum/signature assets for the compose file, so
# the download is verified against the SHA-256 recorded here (re-verify
# before bumping: curl the same URL at the new tag and compare). The api/ui
# images use upstream's `latest` tag, exactly like the upstream quickstart
# (REGISTRY defaults there to ghcr.io/dograh-hq, which does not serve a
# publicly pullable `latest`; the Docker Hub mirror dograhai/* does, so the
# compose default registry is used). Bump DOGRAH_TAG together with the
# SHA-256 after checking the new tag's compose file.
DOGRAH_TAG="dograh-v1.55.0"
DOGRAH_VERSION="1.55.0"
DOGRAH_COMPOSE_URL="https://raw.githubusercontent.com/dograh-hq/dograh/${DOGRAH_TAG}/docker-compose.yaml"
DOGRAH_COMPOSE_SHA256="aaaf762706166b91f3cce40814a7ddb59a3500c8fccc22f6a123f9cff1e29858"
DOGRAH_DIR="/opt/dograh"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

msg_info "Installing Dograh ${DOGRAH_VERSION}"
install -d -m 0755 "$DOGRAH_DIR"
curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "${DOGRAH_DIR}/docker-compose.yaml.tmp" \
  "$DOGRAH_COMPOSE_URL"
if ! echo "${DOGRAH_COMPOSE_SHA256}  ${DOGRAH_DIR}/docker-compose.yaml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded docker-compose.yaml failed SHA-256 verification; refusing to install."
  rm -f "${DOGRAH_DIR}/docker-compose.yaml.tmp"
  exit 1
fi
mv "${DOGRAH_DIR}/docker-compose.yaml.tmp" "${DOGRAH_DIR}/docker-compose.yaml"

# Generated .env, mirroring upstream start_docker.sh: OSS_JWT_SECRET is
# required, and POSTGRES_PASSWORD / REDIS_PASSWORD / MINIO_ROOT_USER /
# MINIO_ROOT_PASSWORD are generated rather than left at the weak compose
# defaults baked into the first-boot volumes. Telemetry is disabled
# (upstream's ENABLE_TELEMETRY=false opt-out) because the published
# postgres (5432), redis (6379) and api (8000) ports are reachable by
# anyone on the container network. The file is owner-only (0600): it holds
# the deployment secrets.
(
  umask 077
  {
    echo "OSS_JWT_SECRET=$(openssl rand -hex 32)"
    echo "POSTGRES_PASSWORD=$(openssl rand -hex 32)"
    echo "REDIS_PASSWORD=$(openssl rand -hex 32)"
    echo "MINIO_ROOT_USER=dograh$(openssl rand -hex 6)"
    echo "MINIO_ROOT_PASSWORD=$(openssl rand -hex 32)"
    echo "ENABLE_TELEMETRY=false"
  } >"${DOGRAH_DIR}/.env"
)
chmod 0600 "${DOGRAH_DIR}/.env"

# Re-download/updater used by update_script in ct/dograh.sh. It re-pulls
# the compose file (SHA-256 verified), refreshes any missing .env secret,
# syncs an existing postgres volume's password to .env (the upstream
# start_docker.sh sync step), then re-pulls the images and recreates the
# stack; data lives in named volumes, so no data backup step is needed.
cat >"${DOGRAH_DIR}/dograh-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/dograh
DOGRAH_COMPOSE_URL="https://raw.githubusercontent.com/dograh-hq/dograh/dograh-v1.55.0/docker-compose.yaml"
DOGRAH_COMPOSE_SHA256="aaaf762706166b91f3cce40814a7ddb59a3500c8fccc22f6a123f9cff1e29858"
curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o docker-compose.yaml.tmp "$DOGRAH_COMPOSE_URL"
if ! echo "${DOGRAH_COMPOSE_SHA256}  docker-compose.yaml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  printf 'docker-compose.yaml failed SHA-256 verification; refusing to update.\n' >&2
  rm -f docker-compose.yaml.tmp
  exit 1
fi
mv docker-compose.yaml.tmp docker-compose.yaml
dotenv_value() {
  local key=$1 line
  [[ -f .env ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      "$key"=*) printf '%s\n' "${line#*=}"; return 0 ;;
    esac
  done <.env
  return 1
}
set_dotenv_value() {
  local key=$1 value=$2 tmp_file=".env.tmp.$$" line updated=false
  if [[ -f .env ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        "$key"=*) printf '%s=%s\n' "$key" "$value"; updated=true ;;
        *) printf '%s\n' "$line" ;;
      esac
    done <.env >"$tmp_file"
    [[ "$updated" == "true" ]] || printf '%s=%s\n' "$key" "$value" >>"$tmp_file"
    mv "$tmp_file" .env
  else
    printf '%s=%s\n' "$key" "$value" >.env
  fi
}
# Secret files (.env / .env.tmp.$$) must be created restrictive, not
# chmodded afterwards: under umask 022 they would briefly be 0644.
umask 077
[[ -n "$(dotenv_value OSS_JWT_SECRET || true)" ]] || set_dotenv_value OSS_JWT_SECRET "$(openssl rand -hex 32)"
[[ -n "$(dotenv_value POSTGRES_PASSWORD || true)" ]] || set_dotenv_value POSTGRES_PASSWORD "$(openssl rand -hex 32)"
[[ -n "$(dotenv_value REDIS_PASSWORD || true)" ]] || set_dotenv_value REDIS_PASSWORD "$(openssl rand -hex 32)"
[[ -n "$(dotenv_value MINIO_ROOT_USER || true)" ]] || set_dotenv_value MINIO_ROOT_USER "dograh$(openssl rand -hex 6)"
[[ -n "$(dotenv_value MINIO_ROOT_PASSWORD || true)" ]] || set_dotenv_value MINIO_ROOT_PASSWORD "$(openssl rand -hex 32)"
[[ -n "$(dotenv_value ENABLE_TELEMETRY || true)" ]] || set_dotenv_value ENABLE_TELEMETRY "false"
chmod 0600 .env
# Pull images before changing the persisted database password: a failed
# pull must leave the running deployment's credentials unchanged.
if ! docker compose --profile tunnel pull; then
  printf 'docker compose pull failed; check journalctl -u dograh.\n' >&2
  exit 1
fi
# Mirror upstream start_docker.sh: if a postgres data volume already
# exists, its password is baked into the volume on first init and does not
# follow .env, so sync it or the api cannot connect after an update. Read
# the password Compose resolved for postgres (quoted .env values are
# unquoted by Compose; the raw dotenv parser above would keep the quotes).
POSTGRES_PASSWORD="$(docker compose --profile tunnel config --format json 2>/dev/null | python3 -c 'import json, sys
env = json.load(sys.stdin).get("services", {}).get("postgres", {}).get("environment", {})
if isinstance(env, dict):
    print(env.get("POSTGRES_PASSWORD", ""))
else:
    print(next((e.split("=", 1)[1] for e in env if e.startswith("POSTGRES_PASSWORD=")), ""))' 2>/dev/null)"
POSTGRES_VOLUME="$(docker compose --profile tunnel config --format json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin).get("volumes", {}).get("postgres_data", {}).get("name", ""))' 2>/dev/null || true)"
if [[ -n "$POSTGRES_VOLUME" ]] && docker volume inspect "$POSTGRES_VOLUME" >/dev/null 2>&1; then
  # Never sync an empty password into an existing volume: that would
  # clear the postgres role password while the API keeps using .env.
  # (A successful retry with a readable password restores it; this run
  # does not recover automatically.)
  if [[ -z "$POSTGRES_PASSWORD" ]]; then
    printf 'Resolved POSTGRES_PASSWORD is empty; refusing to sync it into the existing postgres volume.\n' >&2
    exit 1
  fi
  docker compose --profile tunnel up -d postgres >/dev/null
  for _ in $(seq 1 20); do
    docker compose --profile tunnel exec -T postgres pg_isready -U postgres >/dev/null 2>&1 && break
    sleep 1
  done
  printf '%s\n' "ALTER USER postgres WITH PASSWORD :'dograh_password';" |
    docker compose --profile tunnel exec -T postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -v "dograh_password=$POSTGRES_PASSWORD" >/dev/null
fi
docker compose --profile tunnel up -d --remove-orphans
UPDATEEOF
chmod +x "${DOGRAH_DIR}/dograh-update.src"
msg_ok "Installed Dograh ${DOGRAH_VERSION}"

msg_info "Creating systemd service"
cat >/etc/systemd/system/dograh.service <<'SVCEOF'
[Unit]
Description=Dograh voice AI platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/dograh
ExecStart=/usr/bin/docker compose --profile tunnel up -d --remove-orphans
ExecStop=/usr/bin/docker compose --profile tunnel down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Starting Dograh"
$STD docker compose -f "${DOGRAH_DIR}/docker-compose.yaml" --env-file "${DOGRAH_DIR}/.env" --profile tunnel pull
$STD systemctl enable --now dograh
msg_ok "Started Dograh"

motd_ssh
customize
cleanup_lxc

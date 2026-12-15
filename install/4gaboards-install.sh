#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/RARgames/4gaBoards

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# 4ga Boards (RARgames/4gaBoards, formerly Planka-derived; React/Redux +
# Sails.js + Knex over PostgreSQL, optional Redis upload rate limiting)
# is deployed exactly as upstream documents production: the official
# GHCR image ghcr.io/rargames/4gaboards with Docker Compose, a
# PostgreSQL 18 database and Redis 8 for upload rate limiting. The
# image serves on container port 1337, published as 3000. Docker runs
# inside the LXC (nested); no host socket passthrough. GHCR publishes
# linux/amd64 and linux/arm64 images (verified against the live
# manifest index), so no architecture refusal is needed.
FOURGA_DIR="/opt/4gaboards"
FOURGA_IMAGE="ghcr.io/rargames/4gaboards"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# --- 4gaboards-update -------------------------------------------------------
# 4gaboards-update [latest | vX.Y.Z]: rewrites the pinned image tag in
# the compose file, pulls and recreates the stack through the systemd
# unit, and rolls the tag back if the new release never becomes
# healthy. The PostgreSQL schema is migrated in place by the app image
# on first start of the new tag; a logical pg_dump snapshot is taken
# first (stopped, so it is consistent) and kept for manual recovery.
msg_info "Creating 4ga Boards Updater"
cat <<'GAUPDATE' >/usr/local/bin/4gaboards-update
#!/usr/bin/env bash
# Usage: 4gaboards-update [latest | vX.Y.Z]
set -euo pipefail

FOURGA_DIR="${FOURGA_DIR:-/opt/4gaboards}"
COMPOSE_FILE="${FOURGA_DIR}/docker-compose.yml"
IMAGE_REPO="ghcr.io/rargames/4gaboards"

# Serialize concurrent updater invocations before any compose rewrite:
# two runs would otherwise race on the same file and install one
# release while recording another. The lock file is deliberately never
# unlinked (see core/atomicity discipline: unlinking would let a
# concurrent run open a fresh inode and win flock on a different
# file); process exit closes fd 9 and releases the lock.
exec 9>"${FOURGA_LOCK_FILE:-/var/lock/4gaboards-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another 4gaboards-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" ]] || {
  echo "ERROR: no 4ga Boards installation found at ${COMPOSE_FILE}" >&2
  exit 1
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/RARgames/4gaBoards/releases/latest | jq -r '.tag_name')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid 4ga Boards release tag: ${tag}" >&2
  exit 1
}
image_tag="${tag#v}"

compose_set_tag() {
  local new_tag="$1" tmp current
  current="$(grep -E "^[[:space:]]*image:[[:space:]]*${IMAGE_REPO}:" "${COMPOSE_FILE}" | head -n 1)" || current=""
  [[ -n "${current}" ]] || {
    echo "ERROR: no ${IMAGE_REPO} image line found in ${COMPOSE_FILE}" >&2
    return 1
  }
  tmp="$(mktemp "${COMPOSE_FILE}.tmp.XXXXXX")"
  # Rewrite only the 4gaBoards service image line; the tag is validated
  # above (vX.Y.Z, stripped to bare X.Y.Z), so it carries no regex
  # metacharacters.
  if ! sed "s|${IMAGE_REPO}:[^[:space:]\"']*|${IMAGE_REPO}:${new_tag}|" "${COMPOSE_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  grep -q "${IMAGE_REPO}:${new_tag}" "${tmp}" || {
    rm -f "${tmp}"
    echo "ERROR: failed to pin ${IMAGE_REPO}:${new_tag} in ${COMPOSE_FILE}" >&2
    return 1
  }
  chmod --reference="${COMPOSE_FILE}" "${tmp}"
  mv -f "${tmp}" "${COMPOSE_FILE}"
}

pinned_tag() {
  sed -n "s|.*${IMAGE_REPO}:||p" "${COMPOSE_FILE}" | head -n 1 | tr -d '[:space:]"'\'' '
}

previous_tag="$(pinned_tag)"
if [[ "${previous_tag}" == "${image_tag}" ]]; then
  echo "4ga Boards ${tag} already installed; nothing to do."
  exit 0
fi

# Recovery is armed before the service is stopped or any backup is
# taken, so a snapshot failure (e.g. disk full) restarts the unchanged
# release instead of leaving it stopped. The lock-failure and earlier
# validation exits above intentionally have no trap: nothing has been
# touched yet.
recovery_needed=0
backup_file=""

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling back image tag to ${previous_tag:-<none>}" >&2
  if [[ -n "${previous_tag}" ]]; then
    compose_set_tag "${previous_tag}" || true
    if [[ "${recovery_needed}" == "1" ]]; then
      systemctl restart 4gaboards 2>/dev/null || true
    fi
  fi
  if [[ -n "${backup_file}" && -e "${backup_file}" ]]; then
    echo "Pre-update database dump retained at ${backup_file} for manual recovery." >&2
  fi
}

trap 'rc=$?; if [[ $rc -ne 0 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Pull before touching the running service: a slow or failed pull
# (unknown tag, registry outage) leaves the current release serving.
docker pull "${IMAGE_REPO}:${image_tag}"

# The app image migrates the PostgreSQL schema in place on first start
# of the new tag. Snapshot it (stopped, so the copy is consistent)
# before starting the new image; the dump is kept for manual
# recovery, never auto-restored (auto-restore would silently discard
# writes accepted by the new version). A failed stop aborts before
# the copy: never snapshot a transitioning database. The armed trap
# restarts the unchanged release.
backup_file="${FOURGA_DIR}/postgres.pre-update-${previous_tag}"
recovery_needed=1
systemctl stop 4gaboards
docker compose -f "${COMPOSE_FILE}" exec -T db pg_dump -U postgres -d 4gaBoards >"${backup_file}.sql" || {
  echo "ERROR: pre-update database dump failed" >&2
  exit 1
}
backup_file="${backup_file}.sql"
echo "Database dump: ${backup_file}"

compose_set_tag "${image_tag}"
# The pinned tag changed on disk: any failure from here needs the
# rollback restart.
recovery_needed=1
systemctl restart 4gaboards

# Type=simple + compose: `systemctl restart` returns once the compose
# shim exits, not once Sails serves. Poll the app root on loopback
# (upstream serves the client at GET /, verified HTTP 200 against the
# pinned image) before declaring success; on timeout the EXIT trap
# rolls the tag back and restarts the old image.
healthy=0
health_tries="${FOURGA_HEALTH_TRIES:-60}"
case "${health_tries}" in ''|*[!0-9]*) health_tries=60 ;; esac
for _ in $(seq 1 "${health_tries}"); do
  if curl -fsS --max-time 5 http://127.0.0.1:3000/ >/dev/null 2>&1; then
    healthy=1
    break
  fi
  sleep 2
done
if [[ "${healthy}" != "1" ]]; then
  echo "ERROR: 4ga Boards ${tag} did not become healthy on port 3000" >&2
  exit 1
fi

trap - EXIT
echo "${image_tag}" >"${FOURGA_DIR}/VERSION"
echo "Installed 4ga Boards ${tag}"
GAUPDATE
chmod +x /usr/local/bin/4gaboards-update
msg_ok "Created 4ga Boards Updater"

FOURGA_VERSION="${var_4gaboards_version:-latest}"
if [[ "${FOURGA_VERSION}" != "latest" ]]; then
  FOURGA_VERSION="v${FOURGA_VERSION#v}"
fi
if [[ "${FOURGA_VERSION}" != "latest" && ! "${FOURGA_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid 4ga Boards version: ${var_4gaboards_version:-} (expect 'latest' or vX.Y.Z)"
  exit 1
fi

msg_info "Installing 4ga Boards"
mkdir -p "${FOURGA_DIR}"

# Resolve the concrete release tag first so the compose file pins it
# (the updater's rollback and no-op detection compare bare X.Y.Z tags,
# not "latest"). GHCR tags carry no leading "v".
if [[ "${FOURGA_VERSION}" == "latest" ]]; then
  FOURGA_TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/RARgames/4gaBoards/releases/latest | jq -r '.tag_name')"
else
  FOURGA_TAG="${FOURGA_VERSION}"
fi
[[ "${FOURGA_TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid 4ga Boards release tag (got: ${FOURGA_TAG:-<empty>})"
  exit 1
}
FOURGA_IMAGE_TAG="${FOURGA_TAG#v}"

msg_info "Creating 4ga Boards Config"
# All secrets are generated fresh per install (never committed, never
# reused) under a restrictive umask so the env file is never briefly
# world-readable, and stays mode 600: compose reads it as the env
# file. The database password must satisfy PostgreSQL's scram-sha-256
# host-based auth (POSTGRES_INITDB_ARGS); the redis password feeds the
# upload rate-limit store. Rotating SECRET_KEY logs out every user;
# rotating either password without editing the matching consumer env
# value breaks the stack, so edit all three together in /opt/4gaboards/.env.
if [[ ! -e "${FOURGA_DIR}/.env" ]]; then
  FOURGA_SECRET_KEY_VALUE="$(openssl rand -hex 64)"
  FOURGA_PG_PASSWORD_VALUE="$(openssl rand -hex 32)"
  FOURGA_REDIS_PASSWORD_VALUE="$(openssl rand -hex 32)"
  [[ "${FOURGA_SECRET_KEY_VALUE}" =~ ^[0-9a-f]{128}$ && "${FOURGA_PG_PASSWORD_VALUE}" =~ ^[0-9a-f]{64}$ && "${FOURGA_REDIS_PASSWORD_VALUE}" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "Failed to generate 4ga Boards secrets"
    exit 1
  }
  (
    umask 077
    cat <<EOF2 >"${FOURGA_DIR}/.env"
BASE_URL=http://${LOCAL_IP}:3000
SECRET_KEY=${FOURGA_SECRET_KEY_VALUE}
POSTGRES_PASSWORD=${FOURGA_PG_PASSWORD_VALUE}
DATABASE_URL=postgresql://postgres:${FOURGA_PG_PASSWORD_VALUE}@db/4gaBoards
UPLOAD_RATE_LIMIT_STORE=redis
UPLOAD_RATE_LIMIT_REDIS_URL=redis://:${FOURGA_REDIS_PASSWORD_VALUE}@redis:6379/0
REDIS_PASSWORD=${FOURGA_REDIS_PASSWORD_VALUE}
NODE_ENV=production
EOF2
  )
  chmod 600 "${FOURGA_DIR}/.env"
fi
chmod 600 "${FOURGA_DIR}/.env"

# Upstream's docker-compose.yml verbatim shape (verified against
# RARgames/4gaBoards main on 2026-12-15), pinned to the resolved tag.
# Secrets are interpolated from the adjacent .env by compose itself;
# the compose file carries no secret material. Named volumes persist
# the PostgreSQL data (db-data-18), Redis AOF (redis-data-8), avatars,
# background images and attachments exactly as upstream documents.
cat >"${FOURGA_DIR}/docker-compose.yml" <<EOF
services:
  db:
    image: postgres:18-alpine
    restart: always
    networks:
      - boards-network
    volumes:
      - db-data-18:/var/lib/postgresql
    environment:
      POSTGRES_DB: 4gaBoards
      POSTGRES_PASSWORD: \${POSTGRES_PASSWORD}
      POSTGRES_INITDB_ARGS: '-A scram-sha-256'
    healthcheck:
      test: ['CMD-SHELL', 'pg_isready -U postgres -d 4gaBoards']
      interval: 5s
      timeout: 5s
      retries: 20

  redis:
    image: redis:8-alpine
    restart: always
    networks:
      - boards-network
    volumes:
      - redis-data-8:/data
    command: ['redis-server', '--appendonly', 'yes', '--requirepass', '\${REDIS_PASSWORD}']
    healthcheck:
      test: ['CMD-SHELL', 'redis-cli -a "\${REDIS_PASSWORD}" ping | grep PONG']
      interval: 5s
      timeout: 5s
      retries: 20

  4gaBoards:
    image: ${FOURGA_IMAGE}:${FOURGA_IMAGE_TAG}
    restart: always
    networks:
      - boards-network
    volumes:
      - user-avatars:/app/public/user-avatars
      - project-background-images:/app/public/project-background-images
      - attachments:/app/private/attachments
    ports:
      - 3000:1337
    env_file:
      - .env
    depends_on:
      db:
        condition: service_healthy
      redis:
        condition: service_healthy

volumes:
  user-avatars:
  project-background-images:
  attachments:
  db-data-18:
  redis-data-8:
networks:
  boards-network:
EOF
msg_ok "Installed 4ga Boards ${FOURGA_IMAGE_TAG}"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/4gaboards.service
[Unit]
Description=4ga Boards kanban (official Docker image)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=${FOURGA_DIR}
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
systemctl enable -q 4gaboards
msg_ok "Created Service"

msg_info "Pulling 4ga Boards ${FOURGA_IMAGE_TAG}"
$STD docker pull "${FOURGA_IMAGE}:${FOURGA_IMAGE_TAG}"
msg_ok "Pulled 4ga Boards ${FOURGA_IMAGE_TAG}"

msg_info "Starting 4ga Boards Service"
systemctl start 4gaboards || {
  msg_error "4ga Boards failed to start; inspect: journalctl -u 4gaboards -n 100 --no-pager"
  exit 1
}
# Poll the app root on loopback (compose up returns long before Sails
# serves). Fail the install loudly instead of reporting a broken
# container as success.
health_ready=0
for _ in $(seq 1 60); do
  if curl -fsS --max-time 5 http://127.0.0.1:3000/ >/dev/null 2>&1; then
    health_ready=1
    break
  fi
  sleep 2
done
if [[ "${health_ready}" != "1" ]]; then
  msg_error "4ga Boards did not answer on http://127.0.0.1:3000/ (check: journalctl -u 4gaboards -n 50)"
  exit 1
fi
printf '%s\n' "${FOURGA_IMAGE_TAG}" >"${FOURGA_DIR}/VERSION"
msg_ok "Started 4ga Boards Service"

motd_ssh
customize
cleanup_lxc

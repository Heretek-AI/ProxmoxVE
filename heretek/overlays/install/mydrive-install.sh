#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/subnub/myDrive
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# myDrive (Node.js/Express + React, MongoDB metadata store, filesystem
# chunk storage) is deployed exactly as upstream documents: the
# kylehoell/mydrive image under Docker Compose with a MongoDB service
# (upstream docker-compose.yml + .env.example, re-verified 2026-12-15).
# Upstream publishes its images only under the mutable `latest` tag
# (and per-commit sha-* tags on Docker Hub), so every image below is
# digest-pinned; the install pin is the `latest` manifest published on
# 2025-03-09 (commit bae5dbb of subnub/myDrive, newer than the last
# GitHub release v4.0.2). This script follows the honest
# Docker-Compose-in-LXC pattern: Docker Engine inside the
# (unprivileged, nesting-enabled) guest via core's setup_docker.
# Deliberate deviations from upstream's compose file, for LAN safety
# and reproducibility:
#   1. MongoDB root credentials are interpolated from .env
#      (MONGO_USER/MONGO_PASS, password generated per install) instead
#      of upstream's committed username/password pair.
#   2. The app waits for MongoDB ("condition: service_healthy")
#      instead of racing it at first start.
#   3. File/temp storage uses bind mounts (./data, ./temp) instead of
#      named volumes, so backups and `pct` snapshots see the payloads;
#      MongoDB keeps upstream's db-data named volume.
#   4. Image references are Compose variables in .env
#      (MYDRIVE_IMAGE/MYDRIVE_TAG/MYDRIVE_DIGEST, MONGO_DIGEST), so
#      installs pin a tag+digest pair and the updater in ct/mydrive.sh
#      can bump/roll back without editing the compose file.
# MongoDB's port stays on the internal Compose network (expose only,
# as upstream); only the app port 3000 is published.
APP_DIR="/opt/mydrive"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
ENV_FILE="${APP_DIR}/.env"
OS_PORT="3000"

# Pinned upstream images (re-verified 2026-12-15 via the Docker Hub API):
#   kylehoell/mydrive:latest (== sha-bae5dbb, subnub/myDrive bae5dbb)
#   docker.io/library/mongo:8
MYDRIVE_TAG_DEFAULT="latest"
MYDRIVE_DIGEST_DEFAULT="sha256:15e3b13fdeea286204710f677e66d66b4d8e4c88b8f3c18a56785592e8e3e9eb"
MYDRIVE_IMAGE="kylehoell/mydrive"
MONGO_DIGEST="sha256:cfdf8c0faa29e1c50bc05925ce0851a5f358c43fe0ae352f605e6c17b1969b7b"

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
# repository, refreshes apt and installs the packages itself; it also
# enables and starts docker.
setup_docker

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_mydrive_version is exported by ct/mydrive.sh so it survives
# lxc-attach; exported values are honoured unattended. Accepted forms:
# empty (pinned default), "latest", or a Docker Hub sha-<short> tag such
# as sha-bae5dbb. Anything else fails closed before any file is written.
MYDRIVE_REQUESTED="${var_mydrive_version:-}"
if [[ -n "${MYDRIVE_REQUESTED}" && "${MYDRIVE_REQUESTED}" != "latest" && ! "${MYDRIVE_REQUESTED}" =~ ^sha-[0-9a-f]{7,40}$ ]]; then
  msg_error "Invalid myDrive version: ${var_mydrive_version:-} (expect empty, 'latest' or sha-<commit>)"
  exit 1
fi

# Resolve the install pin. The pinned default needs no network; an
# explicit "latest"/sha-* request resolves that tag's multi-arch digest
# from Docker Hub, failing closed on anything unparseable.
INSTALL_TAG="${MYDRIVE_TAG_DEFAULT}"
INSTALL_DIGEST="${MYDRIVE_DIGEST_DEFAULT}"
if [[ -n "${MYDRIVE_REQUESTED}" ]]; then
  INSTALL_TAG="${MYDRIVE_REQUESTED}"
  INSTALL_DIGEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/kylehoell/mydrive/tags/${INSTALL_TAG}" |
    jq -r '.digest // empty')"
  [[ "${INSTALL_DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve a valid image digest for kylehoell/mydrive:${INSTALL_TAG}"
    exit 1
  }
fi

mkdir -p "${APP_DIR}/data" "${APP_DIR}/temp" "${APP_DIR}/backups"
chmod 0755 "${APP_DIR}" "${APP_DIR}/data" "${APP_DIR}/temp" "${APP_DIR}/backups"

# --- .env: generated secrets (mode 600, preserved across reinstalls) ------
# SECURITY: KEY encrypts every stored file (upstream: lose it and all
# data is lost), PASSWORD_ACCESS/PASSWORD_REFRESH/PASSWORD_COOKIE sign
# tokens and sessions, and MONGO_PASS is the MongoDB root password.
# Generate a fresh high-entropy value per install (never committed,
# never reused). Rotating any of them logs out every user and (for
# KEY or the MongoDB password) breaks existing data access, so an
# existing .env is preserved verbatim on reinstall apart from the
# image pins. Upstream's .env.example ships literal placeholder values
# ("encryptionkey", "secretaccesspassword", username/password); the
# installer never writes those: the file is created under a
# restrictive umask so it is never briefly world-readable, and kept
# mode 600. verb_ip6 enables `set -x` under dev_mode=trace, which
# would echo the secrets to stderr; suspend tracing around secret
# generation and restore it afterwards.
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi

# env_set_in_place KEY VALUE FILE: rewrite the KEY= line atomically
# (same-dir temp with the file's permissions). VALUE carries no shell
# or regex metacharacters (validated tag or sha256 digest).
env_set_in_place() {
  local key="$1" value="$2" file="$3" tmp
  tmp="$(mktemp "${file}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${file}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${file}" "${tmp}" && mv -f "${tmp}" "${file}"
}

if [[ ! -e "$ENV_FILE" ]]; then
  KEY_VALUE="$(openssl rand -hex 32)"
  ACCESS_VALUE="$(openssl rand -hex 32)"
  REFRESH_VALUE="$(openssl rand -hex 32)"
  COOKIE_VALUE="$(openssl rand -hex 32)"
  MONGO_PASS_VALUE="$(openssl rand -hex 32)"
  for _secret in "${KEY_VALUE}" "${ACCESS_VALUE}" "${REFRESH_VALUE}" "${COOKIE_VALUE}" "${MONGO_PASS_VALUE}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a myDrive secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"$ENV_FILE"
# myDrive runtime configuration (upstream .env.example shape).
# Secrets below are generated per install; keep this file mode 600.
DOCKER=true

# MongoDB root account (mongo service) and the app connection string.
# The password is generated per install; the user name is not secret.
MONGO_USER=mydrive
MONGO_PASS=${MONGO_PASS_VALUE}
MONGODB_URL=mongodb://mydrive:${MONGO_PASS_VALUE}@mongo:27017/mydrive?authSource=admin

# Filesystem chunk storage (upstream DB_TYPE=fs): payloads live under
# ./data on the host (bind-mounted to /data in the app container).
DB_TYPE=fs
FS_DIRECTORY=/data/

# File encryption key and token signing secrets. DO NOT LOSE KEY:
# upstream encrypts stored files with it and all data is lost without
# it. Changing KEY/PASSWORD_* logs out every user; changing KEY also
# makes existing files unrecoverable.
KEY=${KEY_VALUE}
PASSWORD_ACCESS=${ACCESS_VALUE}
PASSWORD_REFRESH=${REFRESH_VALUE}
PASSWORD_COOKIE=${COOKIE_VALUE}

# Video thumbnails via ffmpeg inside the image; temp extraction dir
# (bind-mounted to /temp) and its size limit, per upstream defaults.
VIDEO_THUMBNAILS_ENABLED=true
TEMP_DIRECTORY=/temp/
TEMP_VIDEO_THUMBNAIL_LIMIT=5000000000

# App listens on 3000 in the container. To close account creation
# after registering, set BLOCK_CREATE_ACCOUNT=true and restart the
# mydrive service.
HTTP_PORT=3000

# Image pins (Compose interpolation reads this file). myDrive is
# published only under the mutable latest / sha-* tags, so digests
# pin the exact builds; the updater bumps MYDRIVE_DIGEST.
MYDRIVE_IMAGE=${MYDRIVE_IMAGE}
MYDRIVE_TAG=${INSTALL_TAG}
MYDRIVE_DIGEST=${INSTALL_DIGEST}
MONGO_DIGEST=${MONGO_DIGEST}
EOF
  )
  chmod 600 "$ENV_FILE"
  unset KEY_VALUE ACCESS_VALUE REFRESH_VALUE COOKIE_VALUE MONGO_PASS_VALUE
else
  # Reinstall: preserve every secret verbatim, refresh only the pins.
  env_set_in_place MYDRIVE_TAG "${INSTALL_TAG}" "$ENV_FILE"
  env_set_in_place MYDRIVE_DIGEST "${INSTALL_DIGEST}" "$ENV_FILE"
  env_set_in_place MONGO_DIGEST "${MONGO_DIGEST}" "$ENV_FILE"
fi
chmod 600 "$ENV_FILE"
if ((trace_was_on)); then set -x; fi
msg_ok "Created myDrive Config"

msg_info "Creating myDrive Compose Configuration"
cat >"$COMPOSE_FILE" <<'EOF'
services:
  app:
    container_name: mydrive
    image: ${MYDRIVE_IMAGE}:${MYDRIVE_TAG}@${MYDRIVE_DIGEST}
    restart: unless-stopped
    volumes:
      - ./data:/data/
      - ./temp:/temp/
    ports:
      - "3000:3000"
    env_file:
      - .env
    depends_on:
      mongo:
        condition: service_healthy

  mongo:
    image: mongo:8@${MONGO_DIGEST}
    container_name: mongo
    restart: always
    environment:
      MONGO_INITDB_ROOT_USERNAME: ${MONGO_USER}
      MONGO_INITDB_ROOT_PASSWORD: ${MONGO_PASS}
    expose:
      - 27017
    volumes:
      - db-data:/data/db
    healthcheck:
      test: ["CMD", "mongosh", "--eval", "db.adminCommand('ping')"]
      timeout: 10s
      interval: 10s
      retries: 10
      start_period: 10s

volumes:
  db-data:
EOF
chmod 0644 "$COMPOSE_FILE"
msg_ok "Created myDrive Compose Configuration"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/mydrive.service <<'EOF'
[Unit]
Description=myDrive file storage (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/mydrive
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling myDrive Docker Images"
cd "$APP_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled myDrive Docker Images"

msg_info "Starting myDrive Service"
$STD systemctl enable --now mydrive
msg_ok "Started myDrive Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the app
# itself answers on loopback before claiming success.
msg_info "Waiting for myDrive HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:${OS_PORT}/ >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "myDrive did not become ready on port ${OS_PORT} (check: journalctl -u mydrive -n 50)"
  exit 1
fi
msg_ok "myDrive is ready"

motd_ssh
customize
cleanup_lxc

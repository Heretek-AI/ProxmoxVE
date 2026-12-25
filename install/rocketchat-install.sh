#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/RocketChat/Rocket.Chat

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker images. Rocket.Chat is published as the
# Docker Official Image library/rocket.chat (Docker Hub
# rocketchat/rocket.chat carries the same tags; upstream's
# rocketchat-compose compose.yml defaults to
# registry.rocket.chat/rocketchat/rocket.chat:${RELEASE}), and
# there is no single-binary native install, so this installer
# deploys a Docker Compose stack inside the LXC. Re-verified
# 2026-12-15 against the Rocket.Chat docs ("Deploy with Docker
# and Docker Compose", "System Requirements"), the upstream
# RocketChat/rocketchat-compose repository (compose.yml,
# compose.database.yml, compose.nats.yml, .env.example) and
# Docker Hub:
#   - Rocket.Chat 8.9.2 (LTS, releases.rocket.chat/8.9.2/info
#     reports lts:true and compatibleMongoVersions ["8.0"]) -
#     9.1.0 was current but not LTS at verification time, so the
#     LTS series is pinned; the updater in ct/rocketchat.sh only
#     ever moves within the installed major series.
#   - MongoDB 8.0: upstream's compose.database.yml deploys
#     mongodb/mongodb-community-server:${MONGODB_VERSION:-8.2}-ubi8
#     as a single-node replica set rs0 (plus a permission-fix
#     helper and a replica-init container); this installer pins
#     8.0-ubi8, the version Rocket.Chat 8.9.2 declares compatible,
#     and pre-chowns the data directory to uid 1001 instead of
#     running the fix-permission helper. MONGO_OPLOG_URL was
#     deprecated and removed in Rocket.Chat 8.0 (change streams
#     replaced oplog tailing), but a replica set is still
#     required - change streams need one - so the replica set
#     and its oplog are kept and no MONGO_OPLOG_URL is set. No
#     explicit --oplogSize is set, so MongoDB keeps its default
#     capped oplog (5% of the data volume, minimum about
#     990 MiB); that is the honest sizing for the default 20 GiB
#     disk (about 1 GiB of oplog) - grow the disk, not a magic
#     --oplogSize number, if change-stream lag ever appears.
#   - NATS 2.11-alpine (upstream compose.nats.yml default): the
#     rocketchat service in upstream's compose.yml sets
#     TRANSPORTER=monolith+nats://nats:4222, so the bundled NATS
#     service is included here, reachable only on the private
#     compose network.
# Honest deviations from upstream's full rocketchat-compose
# stack, all documented in the frontend notes: upstream puts
# Traefik (TLS via Let's Encrypt), Prometheus/Grafana monitoring
# and per-service exporters in front of / around Rocket.Chat;
# this LXC omits Traefik, monitoring and the exporters and
# publishes Rocket.Chat directly on port 3000 (put a TLS reverse
# proxy in front yourself - see upstream's Traefik/Nginx docs).
# MongoDB and NATS ports are not published at all (upstream binds
# them to 127.0.0.1 on the host; inside this LXC compose-network
# reachability is enough), and because MongoDB has no published
# port and no other client, it runs without authentication
# (ALLOW_EMPTY_PASSWORD=yes, upstream's compose default) on the
# private network only - do not publish port 27017 if you change
# that. File uploads use Rocket.Chat's default GridFS-in-MongoDB
# store (upstream recommends S3-compatible object storage for
# production; no object store is bundled here).
# Digests are the Docker Hub manifest digests for the pinned tags
# (re-verify before bumping:
# https://hub.docker.com/v2/repositories/library/rocket.chat/tags/8.9.2,
# https://hub.docker.com/v2/repositories/mongodb/mongodb-community-server/tags/8.0-ubi8,
# https://hub.docker.com/v2/repositories/library/nats/tags/2.11-alpine).
ROCKETCHAT_VERSION="8.9.2"
ROCKETCHAT_DIGEST="sha256:044ba3c97aba8fb10b15460bec6d0021c177798b4122b1226ff51ea8679bfc65"
MONGODB_VERSION="8.0-ubi8"
MONGODB_DIGEST="sha256:5e62ae5b0af9e4207a2ca50de6ecb4daef654c78d6418bbb93443d3150224f13"
NATS_VERSION="2.11-alpine"
NATS_DIGEST="sha256:e4bf19f15fd3218814a4e3c9e0064e1334bd8aa20d5984b9f1a0afd084f8cc00"
ROCKETCHAT_DIR="/opt/rocketchat"
MONGODB_DATA_DIR="${ROCKETCHAT_DIR}/mongodb_data"
UPLOADS_DIR="${ROCKETCHAT_DIR}/uploads"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

# ROOT_URL is the URL Rocket.Chat is reached at in the browser; it is
# baked into generated links (invites, notifications, OAuth callbacks),
# so a wrong value breaks the workspace even when the server itself is
# up. Prefer an explicitly supplied URL; fall back to this container's
# IP for LAN-only first access (editable later in .env - change it to
# your real https:// domain and restart the service before exposing
# the workspace). Paths (subpath hosting) and IPv6 literals are
# rejected rather than mis-written: supply a bare
# scheme://host[:port] with no trailing slash, path, query or fragment.
ROCKETCHAT_ROOT_URL="${var_rocketchat_root_url:-}"
if [[ -z "$ROCKETCHAT_ROOT_URL" ]]; then
  if [[ -n "${LOCAL_IP:-}" ]]; then
    ROCKETCHAT_ROOT_URL="http://${LOCAL_IP}:3000"
  elif [ -t 0 ]; then
    read -rp "${TAB3}Enter the Rocket.Chat ROOT_URL (e.g. https://chat.example.com or http://192.168.1.10:3000): " ROCKETCHAT_ROOT_URL || ROCKETCHAT_ROOT_URL=""
  fi
fi
if [[ ! "$ROCKETCHAT_ROOT_URL" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]]; then
  msg_error "Invalid or missing Rocket.Chat ROOT_URL '${ROCKETCHAT_ROOT_URL}': supply a bare http(s)://host[:port] URL with no path or trailing slash via var_rocketchat_root_url (e.g. https://chat.example.com). Refusing to write a .env Rocket.Chat would misparse."
  exit 1
fi

msg_info "Installing Rocket.Chat ${ROCKETCHAT_VERSION}"
install -d -m 0755 "$ROCKETCHAT_DIR" "$UPLOADS_DIR"
install -d -m 0755 "$MONGODB_DATA_DIR"
# The mongodb-community-server image runs mongod as uid 1001
# (upstream's compose sets user 1001 and ships a fix-permission
# helper for fresh named volumes); pre-chowning the host bind-mount
# directory here makes that helper unnecessary.
chown 1001:1001 "$MONGODB_DATA_DIR"

# Version pins consumed by compose interpolation and bumped by the
# update path in ct/rocketchat.sh (ROCKETCHAT_VERSION/
# ROCKETCHAT_DIGEST only; every other line is preserved verbatim
# there). This stack carries no generated secrets: MongoDB and
# NATS run unauthenticated on the private compose network only
# (see the header notes) and Rocket.Chat's first administrator is
# created in the browser setup wizard, not seeded here. The file
# is still written under umask 077 and kept mode 600, because an
# operator may later add a REG_TOKEN or licence value to it.
(
  umask 077
  cat >"${ROCKETCHAT_DIR}/.env" <<EOF2
ROCKETCHAT_VERSION=${ROCKETCHAT_VERSION}
ROCKETCHAT_DIGEST=${ROCKETCHAT_DIGEST}
MONGODB_VERSION=${MONGODB_VERSION}
MONGODB_DIGEST=${MONGODB_DIGEST}
NATS_VERSION=${NATS_VERSION}
NATS_DIGEST=${NATS_DIGEST}
ROOT_URL=${ROCKETCHAT_ROOT_URL}
MONGO_URL=mongodb://mongodb:27017/rocketchat?replicaSet=rs0
TRANSPORTER=monolith+nats://nats:4222
EOF2
)
chmod 600 "${ROCKETCHAT_DIR}/.env"

# Compose stack following upstream's rocketchat-compose files
# (compose.yml + compose.database.yml + compose.nats.yml) minus
# Traefik, monitoring and the exporters: Rocket.Chat published
# on port 3000, a single-node MongoDB replica set rs0 with an
# init container, and NATS for the monolith transporter, all on
# the private rocketchat-net network. The replica-init container
# tolerates an already-initialised replica set (it re-runs on
# every `docker compose up` of a changed stack) instead of
# failing. Persistent state: MongoDB data in
# /opt/rocketchat/mongodb_data, uploads in
# /opt/rocketchat/uploads (the FileSystem upload store location;
# the default store is GridFS inside MongoDB).
cat >"${ROCKETCHAT_DIR}/docker-compose.yml" <<'EOF'
services:
  mongodb:
    image: mongodb/mongodb-community-server:${MONGODB_VERSION}@${MONGODB_DIGEST}
    container_name: rocketchat-mongodb
    restart: unless-stopped
    user: "1001"
    environment:
      - MONGODB_REPLICA_SET_NAME=rs0
      - ALLOW_EMPTY_PASSWORD=yes
    volumes:
      - /opt/rocketchat/mongodb_data:/data/db
    entrypoint:
      - sh
      - -ec
      - |
        echo "=====> Waiting for /data/db to be owned by uid=1001 (mongodb user) ...";
        for i in $(seq 1 60); do
          owner="$(stat -c %u /data/db 2>/dev/null || true)";
          if [ "$$owner" = "1001" ]; then
            echo "=====> /data/db ownership OK ($$owner) - starting MongoDB";
            exec mongod --replSet rs0 --bind_ip_all;
          fi;
          echo "=====> /data/db owner is '$$owner' (expected 1001), retrying in 5 seconds...";
          sleep 5;
        done;
        echo "=====> Giving up waiting for /data/db ownership after 5 minutes";
        exit 1
    healthcheck:
      test:
        - CMD
        - mongosh
        - "mongodb://mongodb:27017/?directConnection=true"
        - --eval
        - "db.adminCommand('ping')"
      interval: 30s
      timeout: 10s
      retries: 10
      start_period: 30s
    networks:
      - rocketchat-net

  mongodb-init:
    image: mongodb/mongodb-community-server:${MONGODB_VERSION}@${MONGODB_DIGEST}
    container_name: rocketchat-mongodb-init
    restart: "no"
    user: "0"
    entrypoint:
      - sh
      - -xc
      - |
        echo "=====> Waiting for MongoDB to be healthy before initiating replica set rs0...";
        until mongosh "mongodb://mongodb:27017/?directConnection=true" --eval "db.adminCommand('ping')" >/dev/null 2>&1; do
          echo "=====> MongoDB not ready yet, retrying in 5 seconds...";
          sleep 5;
        done;
        echo "=====> Initiating replica set rs0 at mongodb:27017...";
        mongosh "mongodb://mongodb:27017/?directConnection=true" --eval 'try { rs.initiate({_id: "rs0", members: [{_id: 0, host: "mongodb:27017"}]}) } catch (e) { if (e.codeName == "AlreadyInitialized" || String(e).includes("already initialized")) { print("Replica set rs0 already initialized"); } else { throw e; } }';
        echo "=====> Replica set initiation done";
    depends_on:
      mongodb:
        condition: service_healthy
    networks:
      - rocketchat-net

  nats:
    image: nats:${NATS_VERSION}@${NATS_DIGEST}
    container_name: rocketchat-nats
    restart: unless-stopped
    command: --http_port 8222
    networks:
      - rocketchat-net

  rocketchat:
    image: rocket.chat:${ROCKETCHAT_VERSION}@${ROCKETCHAT_DIGEST}
    container_name: rocketchat
    restart: unless-stopped
    ports:
      - "3000:3000"
    volumes:
      - /opt/rocketchat/uploads:/app/uploads
    environment:
      - ROOT_URL=${ROOT_URL:?Variable is not set or empty}
      - PORT=3000
      - DEPLOY_METHOD=docker
      - DEPLOY_PLATFORM=compose
      - MONGO_URL=${MONGO_URL:-mongodb://mongodb:27017/rocketchat?replicaSet=rs0}
      - TRANSPORTER=${TRANSPORTER:-monolith+nats://nats:4222}
    depends_on:
      mongodb:
        condition: service_healthy
      nats:
        condition: service_started
    networks:
      - rocketchat-net

networks:
  rocketchat-net:
    name: rocketchat-net
EOF
chmod 0644 "${ROCKETCHAT_DIR}/docker-compose.yml"
msg_ok "Installed Rocket.Chat ${ROCKETCHAT_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/rocketchat.service <<'EOF'
[Unit]
Description=Rocket.Chat team chat (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/rocketchat
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Rocket.Chat Docker Images"
cd "$ROCKETCHAT_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Rocket.Chat Docker Images"

msg_info "Starting Rocket.Chat Service"
$STD systemctl enable --now rocketchat
msg_ok "Started Rocket.Chat Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. MongoDB first
# boot initialises its data directory, the init container then forms
# the single-node replica set, and only then can Rocket.Chat connect
# (change streams need the replica set primary) and answer HTTP, so
# readiness is polled with a long bounded deadline: any HTTP response
# on port 3000 (even a redirect or error page while the server
# finishes starting) means Rocket.Chat is serving; silence past the
# deadline fails the install loudly instead of claiming success.
msg_info "Waiting for Rocket.Chat HTTP server"
api_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  http_code="$(curl -s --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/ 2>/dev/null || true)"
  if [[ "$http_code" != "000" && -n "$http_code" ]]; then
    api_ready=1
    break
  fi
  sleep 5
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Rocket.Chat did not become ready on port 3000 (check: journalctl -u rocketchat -n 50, docker logs rocketchat, docker logs rocketchat-mongodb, docker logs rocketchat-mongodb-init)"
  exit 1
fi
msg_ok "Rocket.Chat is ready"
echo -e "${INFO}${YW} ROOT_URL is ${ROCKETCHAT_ROOT_URL}: change it to your real https:// domain in ${ROCKETCHAT_DIR}/.env (then restart the rocketchat service) before exposing this workspace beyond your LAN. The first browser user completes the setup wizard and becomes the initial administrator.${CL}"

motd_ssh
customize
cleanup_lxc

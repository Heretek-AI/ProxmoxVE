#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/FoxxMD/multi-scrobbler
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

# Multi-Scrobbler upstream documents Docker as the canonical deployment
# (https://docs.multi-scrobbler.app/installation/: foxxmd/multi-scrobbler
# image, port 9078, host ./config bind-mounted at /config; the local
# Node.js path exists but needs Node >=24.14, a full TypeScript build, and
# is not what upstream's own HEALTHCHECK assumes). Following the honest
# Docker-LXC pattern used by ct/cloudbeaver.sh and ct/whats-up-docker.sh:
# Docker Engine inside the (unprivileged, nesting-enabled) guest via
# core's setup_docker, and Multi-Scrobbler as a Compose service pinned by
# version tag and multi-arch manifest digest. No host Docker socket is
# mounted into the LXC.
#
# Image pin (re-verified 2026-12-15 against
# https://hub.docker.com/v2/repositories/foxxmd/multi-scrobbler/tags/0.21.7):
# tag 0.21.7, manifest digest below (multi-arch: amd64 + arm64). Re-verify
# the digest before bumping the version.
MULTI_SCROBBLER_VERSION="0.21.7"
MULTI_SCROBBLER_DIGEST="sha256:7c4925fd2ea9e50e2ce1926a8e91e45e87a10af5806f53c60ff90018e1d54ad6"
MULTI_SCROBBLER_DIR="/opt/multi-scrobbler"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Multi-Scrobbler ${MULTI_SCROBBLER_VERSION}"
install -d -m 0755 "$MULTI_SCROBBLER_DIR" "${MULTI_SCROBBLER_DIR}/config"

# Upstream's container runs as the distroless nonroot user 65532:65532 and
# must read/write the bind-mounted /config (config.json, tokens, database,
# logs). The Dockerfile ships an empty /config owned by that user; on this
# bind mount, chown the host directory to the same ids instead (upstream
# installation docs: same-user bind mounts). Config contents (source/client
# secrets) are created by the operator in the web UI or by editing files
# here; the installer commits none.
chown 65532:65532 "${MULTI_SCROBBLER_DIR}/config"
chmod 0750 "${MULTI_SCROBBLER_DIR}/config"

# Version pin consumed by compose interpolation and bumped by the update
# path in ct/multi-scrobbler.sh. It holds no secrets.
{
  printf 'MULTI_SCROBBLER_VERSION=%s\n' "$MULTI_SCROBBLER_VERSION"
  printf 'MULTI_SCROBBLER_DIGEST=%s\n' "$MULTI_SCROBBLER_DIGEST"
} >"${MULTI_SCROBBLER_DIR}/.env"
chmod 0644 "${MULTI_SCROBBLER_DIR}/.env"

# Compose shape mirrors upstream's documented docker-compose.yml
# (foxxmd/multi-scrobbler, ./config:/config, 9078:9078,
# restart unless-stopped), pinned by tag+digest via .env interpolation
# and run as the image's own nonroot user, which owns the bind mount.
# CONFIG_DIR/DATA_DIR/LOGS_DIR are set by the image itself (/config,
# /config, /config/logs); explicitly restating them here keeps the
# layout obvious. TZ/BASE_URL are intentionally NOT set: BASE_URL must
# match how the operator reaches the UI for OAuth callbacks (upstream
# docs), and the installer cannot know that name; set it in .env or the
# compose environment after install if redirects need it.
cat >"${MULTI_SCROBBLER_DIR}/docker-compose.yml" <<'EOF'
services:
  multi-scrobbler:
    image: foxxmd/multi-scrobbler:${MULTI_SCROBBLER_VERSION}@${MULTI_SCROBBLER_DIGEST}
    container_name: multi-scrobbler
    restart: unless-stopped
    ports:
      - "9078:9078"
    volumes:
      - /opt/multi-scrobbler/config:/config
EOF
chmod 0644 "${MULTI_SCROBBLER_DIR}/docker-compose.yml"
msg_ok "Installed Multi-Scrobbler ${MULTI_SCROBBLER_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/multi-scrobbler.service <<'EOF'
[Unit]
Description=Multi-Scrobbler music scrobbler bridge (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/multi-scrobbler
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Multi-Scrobbler Docker Image"
cd "$MULTI_SCROBBLER_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Multi-Scrobbler Docker Image"

msg_info "Starting Multi-Scrobbler Service"
$STD systemctl enable --now multi-scrobbler
msg_ok "Started Multi-Scrobbler Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until the app's own
# /api/version endpoint - the same one upstream's Docker HEALTHCHECK
# probes - answers before claiming success.
msg_info "Waiting for Multi-Scrobbler HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9078/api/version >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Multi-Scrobbler did not become ready on port 9078 (check: journalctl -u multi-scrobbler -n 50)"
  exit 1
fi
msg_ok "Multi-Scrobbler is ready"

motd_ssh
customize
cleanup_lxc

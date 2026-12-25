#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/codeproject/CodeProject.AI-Server

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. CodeProject.AI Server publishes the CPU
# server as the official codeproject/ai-server Docker image and its
# Running-in-Docker docs (re-verified 2026-12-15:
# https://codeproject.github.io/codeproject.ai/install/running_in_docker.html)
# document exactly this deployment: publish 32168:32168, set TZ, and
# persist the settings folder (/etc/codeproject/ai in the image) and
# the downloaded-modules folder (/app/modules) on the host so they
# survive image upgrades. Upstream's own Compose examples do not pin
# an image version/digest and publish no durable host paths, so the
# compose file below is written here to mirror the documented
# `docker run -p 32168:32168` launch with those two bind mounts on
# LXC-local paths under /opt/codeproject-ai.
#
# Only the plain x.y.z CPU (amd64) tag is deployed. Upstream also
# publishes cuda12_2-<version>, arm64-<version> and rpi64-<version>
# variant tags; the GPU and Coral-USB variants need host GPU/USB
# passthrough (upstream's rpi64 example uses privileged mode with
# /dev/bus/usb mounted), which this unprivileged LXC installer
# deliberately does not set up: the compose file has no privileged
# mode and no device mounts. See the frontend notes for the manual,
# unsupported path if you need those variants.
#
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the Docker Hub index digest for tag 2.9.7 (re-verify live
# against
# https://hub.docker.com/v2/repositories/codeproject/ai-server/tags/2.9.7
# before bumping; upstream GitHub has no 2.9.7 tag -- its newest tag
# there is v2.9.5).
CODEPROJECT_AI_VERSION="2.9.7"
CODEPROJECT_AI_DIGEST="sha256:fff2c957f91bda107df803e7db34257fcf16376a7a1d7e56da4c5363648fb768"
CODEPROJECT_AI_DIR="/opt/codeproject-ai"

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

# Timezone for the container's TZ variable, taken from the LXC's own
# /etc/timezone and validated before it is written to .env; anything
# unexpected falls back to UTC rather than writing an arbitrary value.
CODEPROJECT_AI_TZ="$(cat /etc/timezone 2>/dev/null || echo UTC)"
[[ "$CODEPROJECT_AI_TZ" =~ ^[A-Za-z0-9_+\-/]+$ ]] || CODEPROJECT_AI_TZ="UTC"

msg_info "Installing CodeProject.AI Server ${CODEPROJECT_AI_VERSION}"
install -d -m 0755 "$CODEPROJECT_AI_DIR" "${CODEPROJECT_AI_DIR}/data" "${CODEPROJECT_AI_DIR}/modules"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/codeproject-ai.sh, plus the operator-facing TZ.
# It holds no secrets.
{
  printf 'CODEPROJECT_AI_VERSION=%s\n' "$CODEPROJECT_AI_VERSION"
  printf 'CODEPROJECT_AI_DIGEST=%s\n' "$CODEPROJECT_AI_DIGEST"
  printf 'TZ=%s\n' "$CODEPROJECT_AI_TZ"
} >"${CODEPROJECT_AI_DIR}/.env"
chmod 0644 "${CODEPROJECT_AI_DIR}/.env"

cat >"${CODEPROJECT_AI_DIR}/docker-compose.yml" <<'EOF'
services:
  codeproject-ai:
    image: codeproject/ai-server:${CODEPROJECT_AI_VERSION}@${CODEPROJECT_AI_DIGEST}
    container_name: codeproject-ai
    hostname: codeproject-ai-server
    restart: unless-stopped
    ports:
      - "32168:32168"
    environment:
      - TZ=${TZ:-UTC}
    volumes:
      - /opt/codeproject-ai/data:/etc/codeproject/ai
      - /opt/codeproject-ai/modules:/app/modules
EOF
chmod 0644 "${CODEPROJECT_AI_DIR}/docker-compose.yml"
msg_ok "Installed CodeProject.AI Server ${CODEPROJECT_AI_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/codeproject-ai.service <<'EOF'
[Unit]
Description=CodeProject.AI Server (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/codeproject-ai
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling CodeProject.AI Server Docker Image"
cd "$CODEPROJECT_AI_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled CodeProject.AI Server Docker Image"

msg_info "Starting CodeProject.AI Server Service"
$STD systemctl enable --now codeproject-ai
msg_ok "Started CodeProject.AI Server Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until the server's
# own dashboard/API root answers on 32168 before claiming success;
# the customize/marker step below runs only after this verified start.
msg_info "Waiting for CodeProject.AI Server HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:32168/ >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "CodeProject.AI Server did not become ready on port 32168 (check: journalctl -u codeproject-ai -n 50)"
  exit 1
fi
msg_ok "CodeProject.AI Server is ready"

motd_ssh
customize
cleanup_lxc

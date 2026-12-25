#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/dbeaver/cloudbeaver

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. CloudBeaver Community is published only
# as the official dbeaver/cloudbeaver Docker image (there are no GitHub
# release binaries to install natively), so this installer deploys that
# image with Docker Compose inside the LXC, following upstream's Docker
# deployment docs: publish port 8978 and persist the workspace at
# /opt/cloudbeaver/workspace. Upstream publishes no docker-compose.yml
# in the repository (re-verified 2026-12-15: the raw URL 404s), so the
# compose file below is written here to mirror the documented
# `docker run -p 8978:8978 -v <workspace>:/opt/cloudbeaver/workspace`.
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the Docker Hub manifest digest for tag 26.3.0 (re-verify
# against https://hub.docker.com/v2/repositories/dbeaver/cloudbeaver/tags/26.3.0
# before bumping).
CLOUDBEAVER_VERSION="26.3.0"
CLOUDBEAVER_DIGEST="sha256:a5a7db2e9c0b7c657a148d97af1db8391f741124759278d8602f8ba4f4b636a0"
CLOUDBEAVER_DIR="/opt/cloudbeaver"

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

msg_info "Installing CloudBeaver ${CLOUDBEAVER_VERSION}"
install -d -m 0755 "$CLOUDBEAVER_DIR" "${CLOUDBEAVER_DIR}/workspace"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/cloudbeaver.sh. It holds no secrets.
{
  printf 'CLOUDBEAVER_VERSION=%s\n' "$CLOUDBEAVER_VERSION"
  printf 'CLOUDBEAVER_DIGEST=%s\n' "$CLOUDBEAVER_DIGEST"
} >"${CLOUDBEAVER_DIR}/.env"
chmod 0644 "${CLOUDBEAVER_DIR}/.env"

cat >"${CLOUDBEAVER_DIR}/docker-compose.yml" <<'EOF'
services:
  cloudbeaver:
    image: dbeaver/cloudbeaver:${CLOUDBEAVER_VERSION}@${CLOUDBEAVER_DIGEST}
    container_name: cloudbeaver
    restart: unless-stopped
    ports:
      - "8978:8978"
    volumes:
      - /opt/cloudbeaver/workspace:/opt/cloudbeaver/workspace
EOF
chmod 0644 "${CLOUDBEAVER_DIR}/docker-compose.yml"
msg_ok "Installed CloudBeaver ${CLOUDBEAVER_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/cloudbeaver.service <<'EOF'
[Unit]
Description=CloudBeaver web database manager (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/cloudbeaver
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling CloudBeaver Docker Image"
cd "$CLOUDBEAVER_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled CloudBeaver Docker Image"

msg_info "Starting CloudBeaver Service"
$STD systemctl enable --now cloudbeaver
msg_ok "Started CloudBeaver Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until CloudBeaver's
# own /status endpoint reports healthy before claiming success.
msg_info "Waiting for CloudBeaver HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8978/status >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "CloudBeaver did not become ready on port 8978 (check: journalctl -u cloudbeaver -n 50)"
  exit 1
fi
msg_ok "CloudBeaver is ready"

motd_ssh
customize
cleanup_lxc

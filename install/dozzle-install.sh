#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/amir20/dozzle

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. Dozzle is published only as the official
# amir20/dozzle Docker image (re-verified 2026-12-15: the v11.6.3, v11.6.2,
# v6.0.0 and v5.0.0 GitHub releases carry no binary assets at all, so there
# is nothing to install natively), so this installer deploys that image
# with Docker Compose inside the LXC, following upstream's documented
# deployment (README / dozzle.dev guide):
#
#   docker run --name dozzle -d \
#     --volume=/var/run/docker.sock:/var/run/docker.sock \
#     -v dozzle_data:/data -p 8080:8080 amir20/dozzle:latest
#
# The socket mounted here is this LXC's OWN Docker daemon socket (Docker
# is installed inside the container by setup_docker below). The Proxmox
# host's Docker socket is never passed through. Scope, honestly: access
# to a Docker socket is root-equivalent (upstream's own security docs
# say so, and a read-only socket mount does NOT restrict the Docker API),
# so anyone who can use this Dozzle instance controls every container
# inside this LXC -- but nothing outside it. Dozzle ships no login by
# default: upstream's built-in simple auth needs a users.yml generated
# into /data, which this non-interactive installer deliberately does not
# create (see the notes printed by ct/dozzle.sh).
#
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the Docker Hub manifest digest for tag v11.6.3 (re-verify
# against https://hub.docker.com/v2/repositories/amir20/dozzle/tags/v11.6.3
# before bumping).
DOZZLE_VERSION="v11.6.3"
DOZZLE_DIGEST="sha256:c72706ef053551396484a067536a9784a1815e80f061c7e57aecdb366932a712"
DOZZLE_DIR="/opt/dozzle"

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

# The daemon socket is group-restricted (root:docker, mode 0660 on a
# fresh install); the scratch-based Dozzle image runs as root but is not
# a member of the docker group, so without it the socket is unreadable
# and Dozzle exits with "Could not connect to any Docker Engine".
# Record the LXC docker group's numeric id and hand it to the container
# via group_add below. The value is read live from the socket itself --
# never assumed -- and refused if it is not a plain number.
docker_gid="$(stat -c %g /var/run/docker.sock)"
[[ "$docker_gid" =~ ^[0-9]+$ ]] || {
  msg_error "Cannot read a numeric docker group id from /var/run/docker.sock (got: ${docker_gid}); refusing to install."
  exit 1
}

msg_info "Installing Dozzle ${DOZZLE_VERSION}"
install -d -m 0755 "$DOZZLE_DIR" "${DOZZLE_DIR}/data"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/dozzle.sh. It holds no secrets.
{
  printf 'DOZZLE_VERSION=%s\n' "$DOZZLE_VERSION"
  printf 'DOZZLE_DIGEST=%s\n' "$DOZZLE_DIGEST"
  printf 'DOZZLE_DOCKER_GID=%s\n' "$docker_gid"
} >"${DOZZLE_DIR}/.env"
chmod 0644 "${DOZZLE_DIR}/.env"

cat >"${DOZZLE_DIR}/docker-compose.yml" <<'EOF'
services:
  dozzle:
    image: amir20/dozzle:${DOZZLE_VERSION}@${DOZZLE_DIGEST}
    container_name: dozzle
    restart: unless-stopped
    ports:
      - "8080:8080"
    group_add:
      - "${DOZZLE_DOCKER_GID}"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - /opt/dozzle/data:/data
EOF
chmod 0644 "${DOZZLE_DIR}/docker-compose.yml"
msg_ok "Installed Dozzle ${DOZZLE_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/dozzle.service <<'EOF'
[Unit]
Description=Dozzle Docker log viewer (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/dozzle
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Dozzle Docker Image"
cd "$DOZZLE_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Dozzle Docker Image"

msg_info "Starting Dozzle Service"
$STD systemctl enable --now dozzle
msg_ok "Started Dozzle Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until Dozzle's own
# web UI answers on 8080 before claiming success; Dozzle exits fatally
# ("Could not connect to any Docker Engine") when it cannot reach the
# socket, so a listening HTTP 200 also proves the socket path works.
msg_info "Waiting for Dozzle HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/ >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Dozzle did not become ready on port 8080 (check: journalctl -u dozzle -n 50)"
  exit 1
fi
msg_ok "Dozzle is ready"

motd_ssh
customize
cleanup_lxc

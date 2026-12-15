#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/imputnet/cobalt

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. Cobalt's own docs recommend running the
# official GHCR image (ghcr.io/imputnet/cobalt) with Docker Compose
# (docs/run-an-instance.md, docs/examples/docker-compose.example.yml),
# so this installer deploys that image with Docker Compose inside the
# LXC, following upstream's example (init + read-only rootfs, port
# 9000) minus its watchtower sidecar: updates here go through
# /usr/bin/update (ct/cobalt.sh), which resolves the newest GHCR tag
# and digest, refuses downgrades, and rolls the pin back if the new
# image does not come up.
#
# API_URL is the one variable Cobalt requires: it is the URL clients
# use to reach this instance (tunnels are built from it, so a wrong
# value silently breaks downloads) and it cannot be known before the
# container exists under a chosen name. The installer therefore
# derives it from this container's first IPv4 address
# (http://<ip>:9000/) and refuses to continue if none is found, rather
# than guessing a placeholder Domain. If you later reach the instance
# by hostname or through a reverse proxy, edit API_URL in
# /opt/cobalt/.env to that URL and restart with
# "systemctl restart cobalt".
#
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the GHCR index digest for tag 11.7.1 (re-verified
# 2026-12-15 against the live registry: GET / on the pulled image
# reported cobalt.version 11.7.1 at commit
# a636575b09de1fc55d9b8cd98cac88f5f2f16b42).
COBALT_VERSION="11.7.1"
COBALT_DIGEST="sha256:28540f81d2cffbd9d089c08438e39a7689a7cee7e9a5b0f60de93a22d19f5dbe"
COBALT_DIR="/opt/cobalt"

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

# First IPv4 address of this container, for the API_URL default (see
# the header comment). Refuse rather than guess if there is none.
container_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
[[ -n "$container_ip" ]] || {
  msg_error "Cannot determine this container's IPv4 address (hostname -I returned none); refusing to install without an API_URL."
  exit 1
}

msg_info "Installing Cobalt ${COBALT_VERSION}"
install -d -m 0755 "$COBALT_DIR"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/cobalt.sh, plus the operator-facing API_URL.
# Holds no secrets by default; operator-added secrets (Turnstile,
# JWT_SECRET, API keys via URL) belong in this same file (mode 0600
# once secrets are added - the installer never writes any).
{
  printf 'COBALT_VERSION=%s\n' "$COBALT_VERSION"
  printf 'COBALT_DIGEST=%s\n' "$COBALT_DIGEST"
  printf 'API_URL=http://%s:9000/\n' "$container_ip"
} >"${COBALT_DIR}/.env"
chmod 0644 "${COBALT_DIR}/.env"

cat >"${COBALT_DIR}/docker-compose.yml" <<'EOF'
services:
  cobalt:
    image: ghcr.io/imputnet/cobalt:${COBALT_VERSION}@${COBALT_DIGEST}
    container_name: cobalt
    restart: unless-stopped
    init: true
    read_only: true
    ports:
      - "9000:9000"
    env_file:
      - .env
EOF
chmod 0644 "${COBALT_DIR}/docker-compose.yml"
msg_ok "Installed Cobalt ${COBALT_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/cobalt.service <<'EOF'
[Unit]
Description=Cobalt media downloader API (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/cobalt
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Cobalt Docker Image"
cd "$COBALT_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Cobalt Docker Image"

msg_info "Starting Cobalt Service"
$STD systemctl enable --now cobalt
msg_ok "Started Cobalt Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by an
# overall deadline, each probe by its own timeouts) until Cobalt's own
# GET / instance-info endpoint reports the pinned version before
# claiming success; a version match also proves the pinned image is
# the one actually serving, not a stale container.
msg_info "Waiting for Cobalt API"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if [[ "$(curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9000/ 2>/dev/null | jq -r '.cobalt.version // empty' 2>/dev/null)" == "${COBALT_VERSION}" ]]; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Cobalt did not become ready on port 9000 (check: journalctl -u cobalt -n 50)"
  exit 1
fi
msg_ok "Cobalt is ready"

motd_ssh
customize
cleanup_lxc

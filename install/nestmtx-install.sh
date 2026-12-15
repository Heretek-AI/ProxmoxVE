#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/NestMTX/app

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# NestMTX is a Node.js/AdonisJS media gateway that turns Google Nest
# cameras into RTSP/RTMP/HLS/WebRTC/SRT streams (via a bundled MediaMTX,
# FFmpeg and GStreamer). Upstream documents Docker as the recommended
# deployment ("most users will find that the prepared Docker images are
# more than sufficient", docs/installation/docker.md) and publishes
# per-architecture images only: nestmtx/amd64 and nestmtx/arm64 on Docker
# Hub (there are no GitHub release binaries; the v1.1.1 GitHub release
# carries no assets). So this installer deploys the official image with
# Docker Compose inside the LXC, mirroring upstream's documented
# docker-compose example (ports, MEDIA_MTX_*_ENABLED env, RTP range and
# the /home/node/app/tmp volume), pinned to the v1.1.1 release by the
# Docker Hub manifest digest for this architecture (re-verify against
# https://hub.docker.com/v2/repositories/nestmtx/amd64/tags/v1.1.1 or
# .../arm64/tags/v1.1.1 before bumping; digests re-verified 2026-12-15).
NESTMTX_VERSION="v1.1.1"
case "$(uname -m)" in
x86_64 | amd64)
  NESTMTX_IMAGE="nestmtx/amd64"
  NESTMTX_DIGEST="sha256:663f00d16b65d78169734e0eb5d5f33bfafbb9ffb46412bc1a56536b68dc6530"
  ;;
aarch64 | arm64)
  NESTMTX_IMAGE="nestmtx/arm64"
  NESTMTX_DIGEST="sha256:60c88fad24ede90123e1d5e48282eee126f4c4306c4923e1d8823b83178f73f4"
  ;;
*)
  msg_error "NestMTX upstream images are published for amd64 and arm64 only; unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac
NESTMTX_DIR="/opt/nestmtx"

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

msg_info "Installing NestMTX ${NESTMTX_VERSION}"
install -d -m 0755 "${NESTMTX_DIR}"
install -d -m 0755 "${NESTMTX_DIR}/data"
# The container runs as uid/gid 1000 (node) and upstream requires the
# persistent tmp volume (SQLite database, certificates) to be writable
# by that user; the LXC installer is root, so chown the data directory
# to 1000:1000 inside the container namespace.
chown 1000:1000 "${NESTMTX_DIR}/data"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/nestmtx.sh, plus APP_KEY: the application key that
# encrypts stored credentials. Upstream's Docker entrypoint falls back
# to a published constant when APP_KEY is unset, so generate a fresh
# 256-bit-equivalent secret per install (never committed) and keep the
# file mode 600. Losing APP_KEY makes credentials stored by NestMTX
# unreadable: back up /opt/nestmtx/.env together with the data dir.
if [[ ! -e "${NESTMTX_DIR}/.env" ]]; then
  app_key="$(openssl rand -hex 16)"
  [[ "${app_key}" =~ ^[0-9a-f]{32}$ ]] || {
    msg_error "Failed to generate the NestMTX APP_KEY"
    exit 1
  }
  (
    umask 077
    {
      printf 'NESTMTX_VERSION=%s\n' "$NESTMTX_VERSION"
      printf 'NESTMTX_IMAGE=%s\n' "$NESTMTX_IMAGE"
      printf 'NESTMTX_DIGEST=%s\n' "$NESTMTX_DIGEST"
      printf 'APP_KEY=%s\n' "$app_key"
    } >"${NESTMTX_DIR}/.env"
  )
  chmod 0600 "${NESTMTX_DIR}/.env"
fi
msg_ok "Installed NestMTX ${NESTMTX_VERSION}"

cat >"${NESTMTX_DIR}/docker-compose.yml" <<'EOF'
services:
  nestmtx:
    image: ${NESTMTX_IMAGE}:${NESTMTX_VERSION}@${NESTMTX_DIGEST}
    container_name: nestmtx
    restart: unless-stopped
    env_file:
      - .env
    environment:
      - RTP_MAX_PORT=10100
      - MEDIA_MTX_RTSP_ENABLED=true
      - MEDIA_MTX_RTMP_ENABLED=true
      - MEDIA_MTX_HLS_ENABLED=true
      - MEDIA_MTX_WEB_RTC_ENABLED=true
      - MEDIA_MTX_SRT_ENABLED=true
    ports:
      - "2000:2000"
      - "2001:2001"
      - "1935:1935"
      - "8000:8000/udp"
      - "8001:8001/udp"
      - "8189:8189/tcp"
      - "8189:8189/udp"
      - "8554:8554"
      - "8888:8888"
      - "8889:8889"
      - "8890:8890"
      - "10000-10100:10000-10100/udp"
    volumes:
      - /opt/nestmtx/data:/home/node/app/tmp
EOF
chmod 0644 "${NESTMTX_DIR}/docker-compose.yml"
msg_ok "Created NestMTX Compose File"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/nestmtx.service <<'EOF'
[Unit]
Description=NestMTX Nest camera media gateway (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/nestmtx
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling NestMTX Docker Image"
cd "$NESTMTX_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled NestMTX Docker Image"

msg_info "Starting NestMTX Service"
$STD systemctl enable --now nestmtx
msg_ok "Started NestMTX Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. NestMTX ships no
# dedicated health endpoint (its routes are /api/* plus the static GUI),
# so readiness is the HTTP listener on port 2000 answering at all (any
# HTTP status, not just 200); fail closed if it never answers.
msg_info "Waiting for NestMTX HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  http_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:2000/ 2>/dev/null || true)"
  if [[ -n "${http_code}" && "${http_code}" != "000" ]]; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "${api_ready}" != "1" ]]; then
  msg_error "NestMTX did not become ready on port 2000 (check: journalctl -u nestmtx -n 50)"
  exit 1
fi
msg_ok "NestMTX is ready"

motd_ssh
customize
cleanup_lxc

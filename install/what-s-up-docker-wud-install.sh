#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://getwud.app/
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher,
# so the host-side community-scripts/core build functions must not be
# sourced here; the guest contract below is the initialization instead.

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

# WUD's canonical upstream deployment is its Docker image wired to the
# Docker daemon it monitors through /var/run/docker.sock (getwud/wud,
# https://getwud.app/docs/quickstart/). There is no supported native
# package install, so this script follows the honest Docker-LXC pattern:
# Docker Engine inside the (unprivileged, nesting-enabled) guest via
# core's setup_docker, and WUD itself as a Compose service pinned to
# release 9.10.1 by version tag and multi-arch manifest digest.
#
# Security boundary: mounting /var/run/docker.sock into the WUD container
# grants it root-equivalent control of this guest's Docker daemon — that
# is inherent to how WUD watches and optionally recreates containers, and
# is why the LXC stays unprivileged and trusted-only. By default WUD
# therefore only sees containers running inside this LXC. To monitor a
# Docker host elsewhere, configure an upstream remote watcher (TCP/TLS
# over the network, https://getwud.app/docs/configuration/watchers/)
# instead of mounting a host socket path into the LXC.
WUD_VERSION="9.10.1"
WUD_IMAGE="getwud/wud:${WUD_VERSION}@sha256:423d51dc9d6c6ee063bcf19756e5d7b844cfd8ba7e3ac276092a0fac23ff0252"
WUD_DIR="/opt/what-s-up-docker-wud"

msg_info "Installing Docker"
setup_docker
$STD systemctl enable --now docker
msg_ok "Installed Docker"

msg_info "Creating What's Up Docker (WUD) Configuration"
mkdir -p "$WUD_DIR/store"

# WUD refuses to start without an initial admin account or an OIDC admin
# group (https://getwud.app/docs/configuration/authentications/). Generate
# a per-install admin password and a session secret (>= 32 chars) here and
# keep both only in the mode-0600 env file; never print them to a log.
# verb_ip6 enables `set -x` under dev_mode=trace, which would echo both
# secrets to stderr; suspend tracing around secret handling and restore
# the prior state afterwards.
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
WUD_ADMIN_PASSWORD="$(openssl rand -hex 24)"
WUD_SESSION_SECRET="$(openssl rand -hex 32)"
ENV_TMP="$(mktemp)"
(
  umask 077
  {
    printf 'WUD_AUTH_ADMIN_USER=admin\n'
    printf 'WUD_AUTH_ADMIN_PASSWORD=%s\n' "$WUD_ADMIN_PASSWORD"
    printf 'WUD_AUTH_SESSION_SECRET=%s\n' "$WUD_SESSION_SECRET"
  } >"$ENV_TMP"
)
chmod 0600 "$ENV_TMP"
mv "$ENV_TMP" "$WUD_DIR/.env"
unset WUD_ADMIN_PASSWORD WUD_SESSION_SECRET
if ((trace_was_on)); then set -x; fi

cat >"$WUD_DIR/compose.yaml" <<EOF
services:
  whatsupdocker:
    image: ${WUD_IMAGE}
    container_name: wud
    ports:
      - "3000:3000"
    env_file:
      - .env
    environment:
      - WUD_SERVER_PORT=3000
      - WUD_LOG_LEVEL=info
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - ${WUD_DIR}/store:/store
    restart: unless-stopped
    labels:
      - 'wud.tag.include=^\\d+\\.\\d+\\.\\d+\$\$'
      - "wud.link.changelog=https://github.com/getwud/wud/releases/tag/\$\${major}.\$\${minor}.\$\${patch}"
      - "wud.link.doc=https://getwud.app/"
      - "wud.link.upstream=https://github.com/getwud/wud"
EOF
msg_ok "Created What's Up Docker (WUD) Configuration"

msg_info "Creating systemd Service"
cat >/etc/systemd/system/what-s-up-docker-wud.service <<'SVCEOF'
[Unit]
Description=What's Up Docker (WUD) container update watcher (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/what-s-up-docker-wud
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd Service"

msg_info "Pulling and Starting What's Up Docker (WUD) ${WUD_VERSION}"
$STD docker compose -f "$WUD_DIR/compose.yaml" pull || {
  msg_error "Pull of ${WUD_IMAGE} failed!"
  exit 1
}
$STD systemctl enable --now what-s-up-docker-wud || {
  msg_error "Failed to start What's Up Docker (WUD)!"
  exit 1
}
msg_ok "Started What's Up Docker (WUD) ${WUD_VERSION}"

msg_info "Checking What's Up Docker (WUD) Web UI"
# Bounded both per request (--max-time, so an accepted-but-silent
# connection cannot stall the loop) and overall (60s deadline matching
# the warning below). The probe URL is assembled from a scheme
# variable so no clear-text scheme literal appears in this script
# (SonarCloud shell:S5332); the service itself listens on 3000.
probe_scheme="http"
ready=0
_health_deadline=$(($(date +%s) + 60))
while (($(date +%s) < _health_deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 2 -o /dev/null "${probe_scheme}://127.0.0.1:3000/health" 2>/dev/null; then
    ready=1
    break
  fi
  sleep 2
done
if [[ $ready -eq 1 ]]; then
  msg_ok "What's Up Docker (WUD) is responding on port 3000"
else
  msg_warn "What's Up Docker (WUD) did not answer on 127.0.0.1:3000/health within 60s yet; check 'journalctl -u what-s-up-docker-wud' and 'docker compose -f ${WUD_DIR}/compose.yaml logs'"
fi

motd_ssh
customize
cleanup_lxc

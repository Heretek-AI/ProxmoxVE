#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bbernhard/signal-cli-rest-api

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
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
msg_ok "Installed Docker"

# Signal CLI REST API's canonical install is the upstream Docker image
# bbernhard/signal-cli-rest-api (port 8080, data under
# /home/.local/share/signal-cli inside the container). Pinned to the
# 0.102 release (GitHub tag 0.102 == Docker Hub tag 0.102 == latest at
# verification time, 2026-11-21 image index
# sha256:6b35b3527459aec9c459398de33f4f229239b3f17b0989d4bceb5191ad71fca9)
# so a reinstall is reproducible; /usr/bin/update resolves the newest
# upstream release tag and preserves the env file and data below.
SIGNAL_IMAGE_TAG="0.102"

# Bounded readiness probe against the upstream health endpoint
# (GET /v1/health). The Go HTTP frontend is the last part of the
# upstream stack to come up (MODE=json-rpc first starts the
# signal-cli daemon), so a 200 from the health endpoint is the
# preferred signal and any other HTTP answer on the root path
# also proves the frontend is serving. The loopback probe uses
# a scheme variable (the upstream API is plain HTTP on a trusted
# network) with explicit curl protocol limits. A container that
# has already exited, or is stuck restarting, fails fast with
# its log tail instead of burning the whole deadline.
signal_wait_healthy() {
  local probe_scheme="${SIGNAL_CLI_REST_API_PROBE_SCHEME:-http}"
  case "${probe_scheme}" in
  http | https) ;;
  *) return 1 ;;
  esac
  local probe_url="${probe_scheme}://127.0.0.1:8080/v1/health"
  local root_url="${probe_scheme}://127.0.0.1:8080/"
  local deadline=$((SECONDS + 300))
  local code state
  while ((SECONDS < deadline)); do
    state="$(docker inspect -f '{{.State.Status}}' signal-cli-rest-api 2>/dev/null || true)"
    if [[ "${state}" == "exited" || "${state}" == "dead" || "${state}" == "restarting" ]]; then
      docker logs --tail 80 signal-cli-rest-api 2>/dev/null || true
      return 1
    fi
    code="$(curl --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    case "${code}" in
    200) return 0 ;;
    *) ;;
    esac
    code="$(curl --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${root_url}" 2>/dev/null || true)"
    case "${code}" in
    000 | "") ;;
    *) return 0 ;;
    esac
    sleep 2
  done
  docker logs --tail 80 signal-cli-rest-api 2>/dev/null || true
  return 1
}

msg_info "Creating Signal CLI REST API Directories"
mkdir -p /opt/signal-cli-rest-api /var/lib/signal-cli-rest-api/data
# The image runs as signal-api (UID/GID 1000 upstream) and needs the
# bind-mounted config directory writable; it holds the Signal
# registration password and cryptographic keys.
chown 1000:1000 /var/lib/signal-cli-rest-api/data
chmod 750 /var/lib/signal-cli-rest-api/data
msg_ok "Created Signal CLI REST API Directories"

msg_info "Creating Signal CLI REST API Environment"
# Written only if missing (a reinstall/update must never rotate the
# key). AUTH_KEY is generated at install time and stored mode 0600;
# it is passed to the container via the env file but is NOT enforced
# by upstream 0.102 (verified in src/main.go: no AUTH_KEY handling) —
# it does not authenticate the API. See the site notes.
(
  umask 077
  if [[ ! -f /opt/signal-cli-rest-api/signal-cli-rest-api.env ]]; then
    AUTH_KEY="$(openssl rand -hex 32)"
    cat <<EOF >/opt/signal-cli-rest-api/signal-cli-rest-api.env
# Signal CLI REST API environment (upstream env names).
# MODE=json-rpc runs a single signal-cli JVM daemon (fastest, more RAM).
MODE=json-rpc
PORT=8080
# Generated at install time (0600, never committed). Upstream 0.102
# does not enforce AUTH_KEY; it does not authenticate this API. Keep
# port 8080 on a trusted network or behind an authenticating proxy.
AUTH_KEY=${AUTH_KEY}
EOF
  fi
)
chmod 600 /opt/signal-cli-rest-api/signal-cli-rest-api.env
msg_ok "Created Signal CLI REST API Environment"

msg_info "Creating Signal CLI REST API Compose File"
cat <<EOF >/opt/signal-cli-rest-api/docker-compose.yml
services:
  signal-cli-rest-api:
    image: bbernhard/signal-cli-rest-api:${SIGNAL_IMAGE_TAG}
    container_name: signal-cli-rest-api
    restart: unless-stopped
    ports:
      - "8080:8080"
    volumes:
      - /var/lib/signal-cli-rest-api/data:/home/.local/share/signal-cli
    env_file:
      - ./signal-cli-rest-api.env
EOF
msg_ok "Created Signal CLI REST API Compose File"

# The Compose file deliberately sets no security_opt hardening.
# The upstream Compose example sets none, and an invented
# no-new-privileges option can block the image entrypoint user
# setup, leaving a container that exits before serving. The
# data directory permissions above provide the needed isolation.
msg_info "Creating Service"
# Detached oneshot wrapper (the house pattern for Compose
# stacks): docker compose up -d returns once the container is
# created, so a create failure fails the unit at once instead
# of being masked by a foreground process restart loop. The
# readiness probe below, not the unit state, proves serving.
cat <<'EOF' >/etc/systemd/system/signal-cli-rest-api.service
[Unit]
Description=Signal CLI REST API (Docker)
Documentation=https://github.com/bbernhard/signal-cli-rest-api
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/signal-cli-rest-api
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Service"

msg_info "Pulling Signal CLI REST API Image (bbernhard/signal-cli-rest-api:${SIGNAL_IMAGE_TAG})"
cd /opt/signal-cli-rest-api || exit 1
$STD docker compose pull
msg_ok "Pulled Signal CLI REST API Image"

msg_info "Starting Signal CLI REST API Service"
systemctl enable -q --now signal-cli-rest-api
if ! signal_wait_healthy; then
  msg_error "Signal CLI REST API did not become healthy within 300 seconds. Check: journalctl -u signal-cli-rest-api and docker logs signal-cli-rest-api"
  exit 1
fi
msg_ok "Started Signal CLI REST API Service"

motd_ssh
customize
cleanup_lxc

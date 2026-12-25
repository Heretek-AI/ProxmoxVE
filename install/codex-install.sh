#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ajslater/codex

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. Codex is published primarily as the
# official ghcr.io/ajslater/codex Docker image (the docker.io image is
# deprecated upstream and only republished to warn users to switch);
# its documented deployment is:
#   docker create -p 9810:9810 -e PUID=501 -e PGID=20 \
#     -v /host/path/to/config:/config -v /host/path/to/comics:/comics \
#     ghcr.io/ajslater/codex
# Upstream publishes no production docker-compose.yml in the repository
# (the compose.yaml in the repo is for CI), so the compose file below
# is written here to mirror that documented run command. The image
# listens on port 9810 (its EXPOSE, not 62800) and declares the /config
# and /comics volumes; Codex stores codex.toml, the SQLite database,
# the user-data sidecar, cache and logs in the config directory and
# reads comic archives (CBZ/CBR/CB7/CBT/PDF) from the comics directory.
# The image entrypoint remaps its abc user to PUID/PGID when those are
# set (otherwise it runs as root), so this installer creates a local
# codex system user, passes its numeric ids as PUID/PGID, and owns the
# config/comics directories with it.
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the GHCR OCI index digest for tag 2.8.7 (re-verify against
# https://ghcr.io/v2/ajslater/codex/manifests/2.8.7 with a pull-scoped
# registry token before bumping).
#
# Honest scope: the native pip path is deliberately not used here.
# Codex 2.8.x installs from a wheel built for Python 3.15 (the Docker
# image pins the full dependency closure from uv.lock and builds some
# sdist-only Rust-backed wheels with maturin), and reading CBR comics
# needs RARLAB's unrar binary, which is not in a stock Debian 13 LXC.
# Deploying the pinned upstream image is upstream's primary documented
# path and avoids a fragile source build inside the container.
CODEX_VERSION="2.8.7"
CODEX_DIGEST="sha256:2b7cf2cf579b12d511b502616cdb1f0136a116431249c1d53f266cd5dc9f5479"
CODEX_DIR="/opt/codex"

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

msg_info "Installing Codex ${CODEX_VERSION}"
# The image entrypoint drops privileges to its abc user remapped to
# PUID/PGID; give this container a dedicated codex user with those ids
# so the config and comics directories are owned by the account the
# server actually runs as. An existing user is never recreated.
if ! id -u codex >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${CODEX_DIR}/home" --create-home codex
fi
codex_uid="$(id -u codex)"
codex_gid="$(id -g codex)"
install -d -m 0755 "${CODEX_DIR}" "${CODEX_DIR}/config" "${CODEX_DIR}/comics"
chown -R "${codex_uid}:${codex_gid}" "${CODEX_DIR}/config" "${CODEX_DIR}/comics" "${CODEX_DIR}/home"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/codex.sh. PUID/PGID live here too so the operator
# can remap them (with matching directory ownership) to the numeric
# ids of bind-mounted storage. It holds no secrets. An existing .env
# is never overwritten.
if [[ ! -f "${CODEX_DIR}/.env" ]]; then
  {
    printf 'CODEX_VERSION=%s\n' "$CODEX_VERSION"
    printf 'CODEX_DIGEST=%s\n' "$CODEX_DIGEST"
    printf 'CODEX_PUID=%s\n' "$codex_uid"
    printf 'CODEX_PGID=%s\n' "$codex_gid"
  } >"${CODEX_DIR}/.env"
  chmod 0644 "${CODEX_DIR}/.env"
fi

cat >"${CODEX_DIR}/docker-compose.yml" <<'EOF'
services:
  codex:
    image: ghcr.io/ajslater/codex:${CODEX_VERSION}@${CODEX_DIGEST}
    container_name: codex
    restart: unless-stopped
    environment:
      - CODEX_CONFIG_DIR=/config
      - PUID=${CODEX_PUID}
      - PGID=${CODEX_PGID}
    ports:
      - "9810:9810"
    volumes:
      - /opt/codex/config:/config
      - /opt/codex/comics:/comics
    healthcheck:
      test: ["CMD", "curl", "--fail", "http://localhost:9810/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 15s
EOF
chmod 0644 "${CODEX_DIR}/docker-compose.yml"
msg_ok "Installed Codex ${CODEX_VERSION}"

# No configuration is seeded: on first start Codex copies its default
# codex.toml into the config directory, creates the SQLite database
# (codex.sqlite3) and binds 0.0.0.0:9810. The shipped default admin
# account is admin/admin (upstream's documented default) - the web UI
# and Admin Panel must be used to change it immediately; nothing here
# creates or changes that credential. The comics directory starts
# empty: add a library in the Admin Panel pointing at /comics (or at a
# bind-mounted host path mounted over /opt/codex/comics).

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/codex.service <<'EOF'
[Unit]
Description=Codex comic archive browser and reader (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/codex
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Codex Docker Image"
cd "$CODEX_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Codex Docker Image"

msg_info "Starting Codex Service"
$STD systemctl enable --now codex
msg_ok "Started Codex Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the
# SQLite database exists in the config directory and the web server
# answers its own /health endpoint, before claiming success.
msg_info "Waiting for Codex to start"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if [[ -f "${CODEX_DIR}/config/codex.sqlite3" ]] &&
    curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:9810/health >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Codex did not become ready (check: journalctl -u codex -n 50 and docker logs codex)"
  exit 1
fi
msg_ok "Codex is ready"

motd_ssh
customize
cleanup_lxc

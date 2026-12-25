#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bachya/ecowitt2mqtt

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. Upstream documents both a PyPI package
# (`pip install ecowitt2mqtt`) and published Docker images; the image is
# the reproducible path here because upstream supports Python 3.10-3.12
# while a fresh Debian 13 container ships a newer interpreter, and the
# official bachya/ecowitt2mqtt image pins its own Python 3.11 runtime
# and runs as uid 1000 (no root). This installer therefore deploys that
# image with Docker Compose inside the LXC, following upstream's Docker
# docs: publish the port the bridge serves on (8080 by default) and
# configure it with ECOWITT2MQTT_* environment variables. The compose
# file below mirrors upstream's documented
# `docker run -p 8080:8080 -e ... bachya/ecowitt2mqtt` invocation;
# upstream publishes no production compose file (docker-compose.dev.yml
# is a dev-only example). There is no web UI: port 8080 is the endpoint
# weather stations upload to (POST /data/report/ for the Ecowitt format).
# The tag/digest pair is recorded so installs are reproducible; the
# digest is the Docker Hub manifest digest for tag 2026.01.0 (re-verify
# against https://hub.docker.com/v2/repositories/bachya/ecowitt2mqtt/tags/2026.01.0
# before bumping).
ECOWITT2MQTT_VERSION="2026.01.0"
ECOWITT2MQTT_DIGEST="sha256:1aedec1314962c00e5a6add05a62f29b7e55753b8884a9aca405dd98ce25851e"
ECOWITT2MQTT_DIR="/opt/ecowitt2mqtt"
ECOWITT2MQTT_ENV_FILE="${ECOWITT2MQTT_DIR}/ecowitt2mqtt.env"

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

msg_info "Installing Ecowitt2MQTT ${ECOWITT2MQTT_VERSION}"
install -d -m 0755 "$ECOWITT2MQTT_DIR"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/ecowitt2mqtt.sh. It holds no secrets; the MQTT
# configuration (which will hold broker credentials) lives in the
# separate mode-0600 ecowitt2mqtt.env below.
{
  printf 'ECOWITT2MQTT_VERSION=%s\n' "$ECOWITT2MQTT_VERSION"
  printf 'ECOWITT2MQTT_DIGEST=%s\n' "$ECOWITT2MQTT_DIGEST"
} >"${ECOWITT2MQTT_DIR}/.env"
chmod 0644 "${ECOWITT2MQTT_DIR}/.env"

cat >"${ECOWITT2MQTT_DIR}/docker-compose.yml" <<'EOF'
services:
  ecowitt2mqtt:
    image: bachya/ecowitt2mqtt:${ECOWITT2MQTT_VERSION}@${ECOWITT2MQTT_DIGEST}
    container_name: ecowitt2mqtt
    restart: unless-stopped
    env_file:
      - ./ecowitt2mqtt.env
    ports:
      - "8080:8080"
EOF
chmod 0644 "${ECOWITT2MQTT_DIR}/docker-compose.yml"
msg_ok "Installed Ecowitt2MQTT ${ECOWITT2MQTT_VERSION}"

# Seed the environment configuration upstream requires before it will
# start: a MQTT broker is mandatory, plus at least one of a topic or
# Home Assistant discovery. The seed uses placeholder values only
# (broker 127.0.0.1, topic ecowitt2mqtt/device_1) and no credentials at
# all - upstream requires username and password to be set as a pair or
# left unset entirely, so no empty credential lines are seeded. The
# HTTP listener starts even with no reachable broker (upstream connects
# to MQTT lazily on the first station payload and retries with backoff),
# so a fresh install proves the serving path without claiming MQTT
# delivery. Edit ecowitt2mqtt.env with the real broker (host, port,
# credentials pair, TLS/retain as needed), then restart the service.
# The file is created at mode 0600 before any content is written, and
# an existing configuration is never overwritten.
if [[ ! -f "${ECOWITT2MQTT_ENV_FILE}" ]]; then
  msg_info "Seeding Ecowitt2MQTT configuration"
  install -m 0600 /dev/null "${ECOWITT2MQTT_ENV_FILE}"
  cat >"${ECOWITT2MQTT_ENV_FILE}" <<'EOF'
# Ecowitt2MQTT configuration (upstream ECOWITT2MQTT_* environment
# variables). Edit the MQTT settings below with your real broker, then
# restart the service: systemctl restart ecowitt2mqtt
# The broker/topic values are placeholders only: 127.0.0.1 works solely
# if an MQTT broker runs inside this container.
ECOWITT2MQTT_MQTT_BROKER=127.0.0.1
ECOWITT2MQTT_MQTT_PORT=1883
ECOWITT2MQTT_MQTT_TOPIC=ecowitt2mqtt/device_1
# MQTT authentication: set username and password together, or neither.
# ECOWITT2MQTT_MQTT_USERNAME=
# ECOWITT2MQTT_MQTT_PASSWORD=
# ECOWITT2MQTT_MQTT_TLS=false
# ECOWITT2MQTT_MQTT_RETAIN=false
ECOWITT2MQTT_PORT=8080
ECOWITT2MQTT_ENDPOINT=/data/report
ECOWITT2MQTT_INPUT_DATA_FORMAT=ecowitt
# ECOWITT2MQTT_INPUT_UNIT_SYSTEM=imperial
# ECOWITT2MQTT_OUTPUT_UNIT_SYSTEM=imperial
# ECOWITT2MQTT_HASS_DISCOVERY=false
# ECOWITT2MQTT_VERBOSE=false
EOF
  chmod 0600 "${ECOWITT2MQTT_ENV_FILE}"
  msg_ok "Seeded Ecowitt2MQTT configuration"
fi

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/ecowitt2mqtt.service <<'EOF'
[Unit]
Description=Ecowitt2MQTT weather-station to MQTT bridge (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/ecowitt2mqtt
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Ecowitt2MQTT Docker Image"
cd "$ECOWITT2MQTT_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Ecowitt2MQTT Docker Image"

msg_info "Starting Ecowitt2MQTT Service"
$STD systemctl enable --now ecowitt2mqtt
msg_ok "Started Ecowitt2MQTT Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Wait (bounded by an
# overall deadline, each probe by its own timeout) until upstream's own
# startup log line has appeared in the container log and the HTTP
# listener answers the FastAPI schema route, before claiming success.
# /openapi.json proves the server is serving without requiring a
# station payload or a reachable MQTT broker.
msg_info "Waiting for Ecowitt2MQTT to start"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if docker logs ecowitt2mqtt 2>/dev/null | grep -q "Starting ecowitt2mqtt" &&
    curl -fsS --max-time 3 http://127.0.0.1:8080/openapi.json >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Ecowitt2MQTT did not become ready (check: journalctl -u ecowitt2mqtt -n 50 and docker logs ecowitt2mqtt)"
  exit 1
fi

# Version marker: written only after the verified start above, so the
# /usr/bin/update path never mistakes a failed install for a working
# one. The update path advances it the same way, only after its own
# verified start.
printf '%s\n' "${ECOWITT2MQTT_VERSION}" >"${ECOWITT2MQTT_DIR}/VERSION"
chmod 0644 "${ECOWITT2MQTT_DIR}/VERSION"
msg_ok "Ecowitt2MQTT is ready"

motd_ssh
customize
cleanup_lxc

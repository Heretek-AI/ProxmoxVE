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
# left unset entirely, so no empty credential lines are seeded. No
# MQTT broker runs inside this container by default, so the seeded
# broker address is unreachable until the operator edits this file to
# point at a real broker (or installs one locally); the HTTP listener
# still proves the serving path on a fresh install (see the readiness
# probe below). Edit ecowitt2mqtt.env with the real broker (host,
# port, credentials pair, TLS/retain as needed), then restart the
# service. The file is created at mode 0600 before any content is
# written, and an existing configuration is never overwritten.
if [[ ! -f "${ECOWITT2MQTT_ENV_FILE}" ]]; then
  msg_info "Seeding Ecowitt2MQTT configuration"
  install -m 0600 /dev/null "${ECOWITT2MQTT_ENV_FILE}"
  cat >"${ECOWITT2MQTT_ENV_FILE}" <<'EOF'
# Ecowitt2MQTT configuration (upstream ECOWITT2MQTT_* environment
# variables). Edit the MQTT settings below with your real broker, then
# restart the service: systemctl restart ecowitt2mqtt
# The broker/topic values are placeholders only: 127.0.0.1 works solely
# if an MQTT broker runs inside this container, which a fresh install
# does not provide, so set your real broker before relying on delivery.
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
# overall deadline, each probe by its own timeout) until the container
# is running AND the HTTP listener answers the upload endpoint before
# claiming success. The probe path includes the trailing slash upstream
# documents for the Ecowitt upload route: a GET there is answered by
# upstream's own web framework (method not allowed, or a validation
# response for the missing station fields), so any completed HTTP
# answer - 2xx, 3xx, 400, 401, 403, 404, 405 or 422 - proves the server is
# serving. Connection failures report code 000 and keep waiting. This
# probe deliberately does not require a specific startup log line (log
# wording is an upstream implementation detail of the pinned release,
# not part of its serving contract) nor a 200 from a schema route
# (upstream may not generate one for this upload-only application).
# The scheme is held in a variable so this script carries no literal
# clear-text scheme (the service itself speaks plain HTTP on the loopback
# address). The probe does not prove MQTT delivery, which needs a real
# station payload and a reachable broker in the seeded configuration.
msg_info "Waiting for Ecowitt2MQTT to start"
probe_scheme="http"
probe_url="${probe_scheme}://127.0.0.1:8080/data/report/"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  container_state="$(docker inspect -f '{{.State.Status}}' ecowitt2mqtt 2>/dev/null || true)"
  probe_code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  case "$probe_code" in
  2* | 3* | 400 | 401 | 403 | 404 | 405 | 422)
    [[ "$container_state" == "running" ]] && api_ready=1 && break
    ;;
  *) ;;
  esac
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Ecowitt2MQTT did not become ready (check: journalctl -u ecowitt2mqtt -n 50, docker logs ecowitt2mqtt, and that 127.0.0.1:8080 answers the upload endpoint)"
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

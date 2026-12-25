#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mend/renovate-ce-ee

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/addy-io-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"

# LICENSE HONESTY — READ BEFORE INSTALLING:
# Mend Renovate Community Edition (CE) is PROPRIETARY software, NOT
# open-source. Only the docs/examples in the mend/renovate-ce-ee repository
# are MIT-licensed; the renovate-ce container image itself requires a Mend
# license key plus explicit Terms of Service acceptance. This installer does
# NOT grant you a license and does NOT ship one: you must supply your own
# MEND_RNV_LICENSE_KEY and accept the Mend Terms of Service.
# - Free unrestricted CE key (registration): https://www.mend.io/renovate-community/
# - Upstream examples (MIT): https://github.com/mend/renovate-ce-ee/tree/main/examples
# This script follows examples/docker-compose/docker-compose-renovate-community.yml:
# a single renovate-ce container acting as Server + Worker with an SQLite
# database on a filesystem volume. PostgreSQL/MinIO remain documented
# manual options (see upstream examples/env/), not defaults.

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned to the newest stable CE release verified live (2026-12-16):
# tag 15.13.0, digest confirmed via the ghcr.io manifest API.
# 16.0.0-beta1 exists upstream but is a pre-release, so it is NOT pinned.
RENOVATE_CE_IMAGE="ghcr.io/mend/renovate-ce:15.13.0@sha256:0884960683e261f43fa19d0e999c871a523b06c117389f8d4fd78fba89c52c69"
APP_DIR="/opt/mend-renovate-ce"
SERVER_PORT="8080"
EXTERNAL_PORT="80"
LOCAL_IP="${LOCAL_IP:-$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$' | head -n 1 || true)}"

msg_info "Installing Dependencies"
$STD apt install -y \
  curl \
  ca-certificates \
  openssl
msg_ok "Installed Dependencies"

setup_docker

msg_info "Creating Application Directories"
mkdir -p "${APP_DIR}/db" "${APP_DIR}/logs"
msg_ok "Created Application Directories"

msg_info "Collecting Mend Renovate CE Configuration"
# Every value below can be pre-seeded non-interactively, e.g.:
#   var_license_key="..." var_accept_tos="Y" bash ct/mend-renovate-ce.sh
LICENSE_KEY="${var_license_key:-${MEND_RNV_LICENSE_KEY:-}}"
if [[ -z "${LICENSE_KEY}" ]]; then
  echo -e "${TAB3}Mend Renovate CE is PROPRIETARY and needs a license key."
  echo -e "${TAB3}Register for a free CE key: https://www.mend.io/renovate-community/"
  read -r -p "${TAB3}Mend license key (MEND_RNV_LICENSE_KEY, empty to configure later): " LICENSE_KEY || true
fi

ACCEPT_TOS="${var_accept_tos:-${MEND_RNV_ACCEPT_TOS:-}}"
if [[ -z "${ACCEPT_TOS}" ]]; then
  echo -e "${TAB3}Mend requires explicit Terms of Service acceptance (MEND_RNV_ACCEPT_TOS=Y)."
  read -r -p "${TAB3}Accept the Mend Terms of Service? <y/N> " _tos_answer || true
  case "${_tos_answer:-}" in
  y | Y | yes | YES) ACCEPT_TOS="Y" ;;
  *) ACCEPT_TOS="" ;;
  esac
fi

# VCS integration follows upstream examples/env/github.env (GitHub App model).
# GitHub Enterprise changelog fetching can use GITHUB_COM_TOKEN, set later in .env.
GITHUB_APP_ID="${var_github_app_id:-${MEND_RNV_GITHUB_APP_ID:-}}"
if [[ -z "${GITHUB_APP_ID}" ]]; then
  read -r -p "${TAB3}GitHub App ID (MEND_RNV_GITHUB_APP_ID, empty to configure later): " GITHUB_APP_ID || true
fi
GITHUB_APP_KEY="${var_github_app_key:-${MEND_RNV_GITHUB_APP_KEY:-}}"
if [[ -z "${GITHUB_APP_KEY}" ]]; then
  echo -e "${TAB3}Paste the single-line \\n-escaped private key (see upstream docs/configuration-options.md)."
  read -r -p "${TAB3}GitHub App private key (MEND_RNV_GITHUB_APP_KEY, empty to configure later): " GITHUB_APP_KEY || true
fi
WEBHOOK_SECRET="${var_webhook_secret:-${MEND_RNV_WEBHOOK_SECRET:-renovate}}"
if [[ -z "${var_webhook_secret:-}" ]]; then
  read -r -p "${TAB3}Webhook secret [renovate] (empty to configure later): " _webhook_answer || true
  WEBHOOK_SECRET="${_webhook_answer:-renovate}"
fi
msg_ok "Collected Configuration"

if [[ -z "${LICENSE_KEY}" || "${ACCEPT_TOS}" != "Y" ]]; then
  msg_warn "No license key and/or TOS acceptance recorded."
  echo -e "${TAB}The container WILL NOT start usefully until you set a valid"
  echo -e "${TAB}MEND_RNV_LICENSE_KEY and MEND_RNV_ACCEPT_TOS=Y in ${APP_DIR}/.env"
  echo -e "${TAB}and restart the service. Free CE key: https://www.mend.io/renovate-community/"
fi

msg_info "Generating API Secret"
API_SECRET="$(openssl rand -hex 24)"
msg_ok "Generated API Secret"

msg_info "Writing Environment File"
cat <<EOF >"${APP_DIR}/.env"
# Mend Renovate Community Edition — PROPRIETARY software (not open-source).
# Requires a Mend license key + TOS acceptance. Free CE key registration:
# https://www.mend.io/renovate-community/
# Upstream examples (MIT): https://github.com/mend/renovate-ce-ee/tree/main/examples
# Full option reference: https://github.com/mend/renovate-ce-ee/blob/main/docs/configuration-options.md

# --- Mend licensing (operator-supplied; installer ships NO key) ---
MEND_RNV_LICENSE_KEY=${LICENSE_KEY}
MEND_RNV_ACCEPT_TOS=${ACCEPT_TOS}

# --- Server API (secret auto-generated by installer) ---
MEND_RNV_SERVER_API_SECRET=${API_SECRET}
MEND_RNV_ADMIN_API_ENABLED=true
MEND_RNV_REPORTING_ENABLED=true
MEND_RNV_REQUEST_LOGGER_ENABLED=true

# --- Server listener (must match the compose internal port) ---
# CE exposes no documented unauthenticated /healthz: the installer probes
# this port over raw TCP, never with an HTTP request that would fake a 200.
MEND_RNV_SERVER_PORT=${SERVER_PORT}

# --- Persistence (SQLite on filesystem volume; default, per upstream example) ---
MEND_RNV_SQLITE_FILE_PATH=/db/renovate-db.sqlite
MEND_RNV_LOG_HISTORY_DIR=/logs
# Optional manual upgrades (see upstream examples/env/): postgres-db.env, minio.env

# --- Renovate CLI options ---
RENOVATE_REPOSITORY_CACHE=
LOG_LEVEL=info

# --- VCS integration: GitHub App (per upstream examples/env/github.env) ---
MEND_RNV_PLATFORM=github
MEND_RNV_GITHUB_APP_ID=${GITHUB_APP_ID}
# Single-quoted: the key contains spaces; both docker compose env_file and
# systemd EnvironmentFile parsing strip surrounding quotes.
MEND_RNV_GITHUB_APP_KEY='${GITHUB_APP_KEY}'
MEND_RNV_WEBHOOK_SECRET='${WEBHOOK_SECRET}'
# GitHub Enterprise / changelog fetching (optional, uncomment to use):
# GITHUB_COM_TOKEN=
EOF
chmod 600 "${APP_DIR}/.env"
msg_ok "Wrote Environment File"

msg_info "Writing Docker Compose Stack"
cat <<'COMPOSE_EOF' >"${APP_DIR}/docker-compose.yml.tmp"
# Generated by the Heretek mend-renovate-ce installer.
# Mirrors upstream examples/docker-compose/docker-compose-renovate-community.yml
# (single renovate-ce container as Server + Worker, SQLite on /db, logs on /logs).
COMPOSE_EOF
cat <<EOF >>"${APP_DIR}/docker-compose.yml.tmp"
services:
  renovate-ce:
    image: ${RENOVATE_CE_IMAGE}
    ports:
      - "${EXTERNAL_PORT}:${SERVER_PORT}"
    env_file:
      - ${APP_DIR}/.env
    environment:
      LOG_LEVEL: \${LOG_LEVEL:-info}
    volumes:
      - ${APP_DIR}/logs:/logs
      - ${APP_DIR}/db:/db
    restart: unless-stopped
EOF
mv "${APP_DIR}/docker-compose.yml.tmp" "${APP_DIR}/docker-compose.yml"
msg_ok "Wrote Docker Compose Stack"

msg_info "Creating Systemd Service"
cat <<EOF >/etc/systemd/system/mend-renovate-ce.service
[Unit]
Description=Mend Renovate Community Edition (proprietary; license key + TOS acceptance required)
After=network.target network-online.target docker.service
Wants=network-online.target
Requires=docker.service

# NOTE: no EnvironmentFile= here on purpose. Docker Compose already injects
# ${APP_DIR}/.env via "env_file:", and systemd's EnvironmentFile parser would
# choke on values containing spaces (e.g. the GitHub App private key).
[Service]
Type=simple
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=always
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Systemd Service"

msg_info "Pulling Renovate CE Image (pinned digest)"
cd "${APP_DIR}" || exit
$STD docker compose pull
msg_ok "Pulled Renovate CE Image"

msg_info "Starting Mend Renovate CE"
systemctl daemon-reload
systemctl enable -q mend-renovate-ce
systemctl start mend-renovate-ce
msg_ok "Started Mend Renovate CE Service"

# CE exposes no documented unauthenticated /healthz: keep a raw TCP probe
# on the internal server port (8080) so readiness does not fake an HTTP 200.
msg_info "Waiting for Server Port ${SERVER_PORT}"
_ready=0
for _i in $(seq 1 45); do
  if (echo >/dev/tcp/127.0.0.1/"${SERVER_PORT}") >/dev/null 2>&1; then
    _ready=1
    break
  fi
  sleep 2
done
if [[ "${_ready}" == "1" ]]; then
  msg_ok "Server Port ${SERVER_PORT} Is Listening"
else
  msg_warn "Server port ${SERVER_PORT} not listening yet."
  echo -e "${TAB}Most likely cause: missing/invalid MEND_RNV_LICENSE_KEY or TOS not accepted."
  echo -e "${TAB}Edit ${APP_DIR}/.env, then run: systemctl restart mend-renovate-ce"
fi

motd_ssh
customize
cleanup_lxc

echo ""
echo "=========================================="
echo " Mend Renovate CE Installation Complete!"
echo "=========================================="
echo ""
echo "Webhooks/API: ${LOCAL_IP}:${EXTERNAL_PORT} (plain HTTP; server listens on ${SERVER_PORT} inside the container)"
echo "Config file:  ${APP_DIR}/.env (mode 600; API secret auto-generated)"
echo "Compose file: ${APP_DIR}/docker-compose.yml"
echo "SQLite DB:    ${APP_DIR}/db/renovate-db.sqlite | Job logs: ${APP_DIR}/logs"
echo ""
echo "PROPRIETARY SOFTWARE: Mend Renovate CE requires a Mend license key"
echo "and TOS acceptance (MEND_RNV_ACCEPT_TOS=Y). Free CE key registration:"
echo "https://www.mend.io/renovate-community/"
echo "Finish VCS setup (GitHub App ID/key) in ${APP_DIR}/.env, then:"
echo "systemctl restart mend-renovate-ce"
echo "=========================================="

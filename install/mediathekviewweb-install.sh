#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mediathekviewweb.de | https://github.com/mediathekview/mediathekviewweb

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  python3
msg_ok "Installed Dependencies"

NODE_VERSION="25" setup_nodejs

msg_info "Installing Docker (for OpenSearch and Valkey backends)"
setup_docker
msg_ok "Installed Docker"

# Upstream publishes no GitHub releases or prebuilt packages; its
# official deployment is the Containerfile build (node:25-alpine) plus
# the docker-compose.yaml backends (server/package.json, client/).
# This script mirrors that build natively: npm ci + tsc + vite for the
# app, and Docker only for the two stateful backends the app cannot run
# without (OpenSearch 3 + Valkey 9). Record the fetched upstream commit
# only after a successful build so a failed install retries.
fetch_and_deploy_gh_release "mediathekviewweb" "mediathekview/mediathekviewweb" "tarball"
MVW_VERSION_FILE="$HOME/.mediathekviewweb"
MVW_FETCHED_COMMIT=""
if MVW_FETCHED_COMMIT="$(git ls-remote https://github.com/mediathekview/mediathekviewweb.git HEAD 2>/dev/null | awk '{print $1}')"; then
  :
else
  MVW_FETCHED_COMMIT=""
fi
rm -f "$MVW_VERSION_FILE"

msg_info "Creating Service User"
if ! id mediathekviewweb >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --home-dir /opt/mediathekviewweb-runtime --shell /usr/sbin/nologin mediathekviewweb
fi
msg_ok "Created Service User"

msg_info "Configuring ${APP:-MediathekViewWeb}"
mkdir -p /opt/mediathekviewweb/data
# Loopback-only backends (upstream compose publishes them on all
# interfaces for convenience; the app on this host only talks to
# 127.0.0.1). The OpenSearch admin password is generated per-install
# and never printed; the app uses the security-disabled node.
MVW_OPENSEARCH_PASSWORD="$(openssl rand -hex 24)"
(
  umask 077
  cat <<EOF >/opt/mediathekviewweb/.env
NODE_ENV=production
WEBSERVER_PORT=8000
DATA_DIRECTORY=/opt/mediathekviewweb/data
OPENSEARCH_HOST=127.0.0.1
OPENSEARCH_PORT=9200
VALKEY_HOST=127.0.0.1
VALKEY_PORT=6379
EOF
)
chmod 600 /opt/mediathekviewweb/.env
cat <<EOF >/opt/mediathekviewweb/compose.yaml
services:
  opensearch:
    image: opensearchproject/opensearch:3
    environment:
      discovery.type: single-node
      bootstrap.memory_lock: "true"
      OPENSEARCH_JAVA_OPTS: -Xms512m -Xmx512m
      DISABLE_INSTALL_DEMO_CONFIG: "true"
      DISABLE_SECURITY_PLUGIN: "true"
      OPENSEARCH_INITIAL_ADMIN_PASSWORD: "${MVW_OPENSEARCH_PASSWORD}"
    volumes:
      - "opensearch:/usr/share/opensearch/data"
    ports:
      - "127.0.0.1:9200:9200"
  valkey:
    image: valkey/valkey:9-alpine
    command: ["--save", "60", "1"]
    volumes:
      - "valkey:/data"
    ports:
      - "127.0.0.1:6379:6379"
volumes:
  opensearch:
  valkey:
EOF
chmod 600 /opt/mediathekviewweb/compose.yaml
msg_ok "Configured ${APP:-MediathekViewWeb}"

msg_info "Starting Backends (OpenSearch + Valkey)"
$STD docker compose -f /opt/mediathekviewweb/compose.yaml up -d
msg_ok "Started Backends"

msg_info "Building ${APP:-MediathekViewWeb} (Patience)"
cd /opt/mediathekviewweb || exit 1
$STD npm ci --prefix server
$STD npm ci --prefix client
$STD npm run build --prefix server
$STD npm ci --omit=dev --prefix server
$STD npm run build --prefix client
msg_ok "Built ${APP:-MediathekViewWeb}"

msg_info "Assembling Runtime"
# Mirror upstream's Containerfile /dist layout natively (no app
# container): compiled server in the runtime root (app.js, node_modules,
# client/ assets, data/), served by node as the mediathekviewweb user.
rm -rf /opt/mediathekviewweb-runtime
mkdir -p /opt/mediathekviewweb-runtime/client /opt/mediathekviewweb-runtime/data
cp -R /opt/mediathekviewweb/server/dist/. /opt/mediathekviewweb-runtime/
cp -R /opt/mediathekviewweb/client/dist/. /opt/mediathekviewweb-runtime/client/
rm -rf /opt/mediathekviewweb-runtime/data
ln -sfn /opt/mediathekviewweb/data /opt/mediathekviewweb-runtime/data
chown -R mediathekviewweb:mediathekviewweb /opt/mediathekviewweb-runtime /opt/mediathekviewweb/data
msg_ok "Assembled Runtime"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/mediathekviewweb.service
[Unit]
Description=MediathekViewWeb Service
After=network.target docker.service
Requires=docker.service

[Service]
Type=simple
User=mediathekviewweb
Group=mediathekviewweb
WorkingDirectory=/opt/mediathekviewweb-runtime
EnvironmentFile=/opt/mediathekviewweb/.env
ExecStart=/usr/bin/node app.js
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/opt/mediathekviewweb/data

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now mediathekviewweb
msg_ok "Started MediathekViewWeb"

msg_info "Waiting for MediathekViewWeb readiness"
ready_ok=0
for attempt in $(seq 1 90); do
  if curl -fsS --max-time 2 http://127.0.0.1:8000/stats >/dev/null 2>&1; then
    ready_ok=1
    break
  fi
  if ! systemctl is-active --quiet mediathekviewweb; then
    break
  fi
  sleep 2
done
if [[ "$ready_ok" != "1" ]]; then
  msg_error "MediathekViewWeb did not become ready within 180s. Check: journalctl -u mediathekviewweb"
  exit 1
fi
msg_ok "Verified MediathekViewWeb readiness"

# Install succeeded: record the fetched upstream commit so later
# updates can tell whether sources changed.
if [[ -n "$MVW_FETCHED_COMMIT" ]]; then
  printf '%s\n' "$MVW_FETCHED_COMMIT" >"$MVW_VERSION_FILE"
fi

motd_ssh
customize
cleanup_lxc

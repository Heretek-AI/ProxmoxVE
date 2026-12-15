#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mediathekviewweb.de | https://github.com/mediathekview/mediathekviewweb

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

# Upstream publishes no GitHub releases or tags (verified: both API
# lists are empty; the default branch is master), so the
# release-metadata helpers can never fetch it — they fail on the
# empty release list. Resolve the
# default-branch HEAD commit instead, download that explicit commit
# archive, and deploy it with the core source-tarball tail. The commit
# is recorded in ~/.mediathekviewweb only after a successful build
# below, so a failed install retries.
MVW_VERSION_FILE="$HOME/.mediathekviewweb"
MVW_FETCHED_COMMIT=""
if MVW_FETCHED_COMMIT="$(git ls-remote https://github.com/mediathekview/mediathekviewweb.git HEAD 2>/dev/null | awk '{print $1}')"; then
  :
else
  MVW_FETCHED_COMMIT=""
fi
if [[ -z "${MVW_FETCHED_COMMIT}" ]]; then
  msg_error "Cannot resolve the MediathekViewWeb upstream HEAD commit; refusing to deploy an unpinned source snapshot"
  exit 1
fi
_mvw_tmpdir="$(mktemp -d)"
if ! _download_source_tarball \
  "https://github.com/mediathekview/mediathekviewweb/archive/${MVW_FETCHED_COMMIT}.tar.gz" \
  "${_mvw_tmpdir}/mediathekviewweb-${MVW_FETCHED_COMMIT}.tar.gz"; then
  msg_error "Download of the MediathekViewWeb ${MVW_FETCHED_COMMIT} source archive failed"
  rm -rf "${_mvw_tmpdir}"
  exit 1
fi
if ! _deploy_source_tarball \
  "${_mvw_tmpdir}/mediathekviewweb-${MVW_FETCHED_COMMIT}.tar.gz" \
  "/opt/mediathekviewweb" "${_mvw_tmpdir}"; then
  msg_error "Deployment of the MediathekViewWeb ${MVW_FETCHED_COMMIT} source archive failed"
  rm -rf "${_mvw_tmpdir}"
  exit 1
fi
rm -rf "${_mvw_tmpdir}"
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
# verb_ip6 enables `set -x` under dev_mode=trace, which would echo the
# generated password; suspend tracing until it is written to the
# mode-0600 compose file, then restore the prior state.
trace_was_on=0
if [[ $- == *x* ]]; then
  trace_was_on=1
  set +x
fi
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
    restart: unless-stopped
  valkey:
    image: valkey/valkey:9-alpine
    command: ["--save", "60", "1"]
    volumes:
      - "valkey:/data"
    ports:
      - "127.0.0.1:6379:6379"
    restart: unless-stopped
volumes:
  opensearch:
  valkey:
EOF
chmod 600 /opt/mediathekviewweb/compose.yaml
unset MVW_OPENSEARCH_PASSWORD
if ((trace_was_on)); then set -x; fi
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
# Probe the configured web port (WEBSERVER_PORT in .env, default 8000),
# not a hardcoded one, so an operator-changed port still verifies.
MVW_HTTP_PORT="$(awk -F= '/^WEBSERVER_PORT=/{print $2; exit}' /opt/mediathekviewweb/.env)"
if [[ ! "${MVW_HTTP_PORT}" =~ ^[0-9]+$ ]]; then
  MVW_HTTP_PORT=8000
fi
ready_ok=0
for attempt in $(seq 1 90); do
  if curl -fsS --max-time 2 "http://127.0.0.1:${MVW_HTTP_PORT}/stats" >/dev/null 2>&1; then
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

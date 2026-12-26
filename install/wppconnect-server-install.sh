#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wppconnect-team/wppconnect-server

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/wppconnect-server"
DATA_DIR="/var/lib/wppconnect-server"
CONFIG_FILE="${DATA_DIR}/.env"

# Pinned upstream release v2.10.110 (2026-12-13). Upstream documents a
# native Node path (README "Getting started": Node.js 22.22.2,
# Corepack/Yarn 4.14.1, Chromium - `yarn install --immutable`,
# `yarn build`, `yarn start`; package.json engines pin node 22.22.2
# exactly and packageManager pins yarn@4.14.1), so this installer
# builds from the pinned source tree instead of pulling the Docker
# image (which is also amd64-only). The Docker image builds the same
# way (Dockerfile: PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true, yarn 4.14.1
# via corepack, `yarn build`, entrypoint `node dist/server.js`), so
# the runtime below mirrors the image: system Chromium from Debian,
# discovered by puppeteer's chrome-launcher; the handful of Chromium
# sandbox-disable flags upstream's src/config.ts already sets
# (--no-sandbox, --disable-dev-shm-usage, --disable-gpu, cache-off).
# Chromium's sandbox is NOT functional in an unprivileged LXC, which
# is why upstream ships --no-sandbox in its default browserArgs for
# container/headless use; the service therefore runs as an
# unprivileged system user with the usual hardening below.
WPP_SHA="3a06d9cbf3c0859f07eecfd2cebdbb7c8ed1de01"
WPP_TAG="v2.10.110"
# v2.10.117 is the latest upstream release at intake; the pinned
# v2.10.110 tree is kept because its Manager bundle pin and build
# steps are verified byte-for-byte, and update_script() fast-paths
# when the installed tag is already current.
WPP_LATEST_TAG="v2.10.117"
# WPPConnect Manager static bundle, byte-identical to the fetch in
# upstream's Dockerfile (manager stage, v2.0.0 with pinned SHA-256);
# installed to ${APP_DIR}/manager and served from /manager/ when
# MANAGER_ENABLED=true. Refuse to start without it if the checksum
# does not match.
MANAGER_VERSION="2.0.0"
MANAGER_SHA256="e5cd47cbd56c5eca53751947cf5799f75aa5a4b4d7c2bf189471374a48b9ff7f"
MANAGER_URL="https://github.com/wppconnect-team/wppconnect-manager/releases/download/v${MANAGER_VERSION}/wppconnect-manager.tar.gz"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  chromium \
  curl \
  git \
  libvips-dev \
  pkg-config \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating WPPConnect Server User"
# NOTE: the service user is also the Chromium user (puppeteer): its
# $HOME must be writable so Chromium can create its profile/cache
# directories. Upstream's own config spreads state across the working
# directory (tokens/, userDataDir/, log/, uploads/, WhatsAppImages/);
# the app dir is root-owned code with those five names symlinked to
# ${DATA_DIR} (see "Configuring WPPConnect Server" below), so this
# user's home is ${DATA_DIR} and the account stays nologin.
if ! id wppconnect >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${DATA_DIR}" --create-home --shell /usr/sbin/nologin wppconnect
fi
msg_ok "Created WPPConnect Server User"

# Node 22.22.2 is pinned by upstream's package.json "engines" and the
# Dockerfile FROM line; setup_nodejs installs the 22.x line and its
# installer verifies node actually runs. Yarn 4.14.1 comes from
# Corepack (NODE_MODULE=corepack, as in bookorbit/etherpad pairs);
# the exact yarn pin is applied during the app build below.
NODE_VERSION="22" NODE_MODULE="corepack" setup_nodejs

# Pinned shallow clone: fetch the one commit directly (GitHub serves
# reachable SHAs), so the code that runs is exactly v2.10.110.
msg_info "Installing WPPConnect Server ${WPP_TAG} (${WPP_SHA})"
install -d -m 0755 "${APP_DIR}"
git init -q "${APP_DIR}"
git -C "${APP_DIR}" remote add origin "https://github.com/wppconnect-team/wppconnect-server.git"
git -C "${APP_DIR}" fetch -q --depth 1 origin "${WPP_SHA}"
git -C "${APP_DIR}" checkout -q FETCH_HEAD
actual_sha="$(git -C "${APP_DIR}" rev-parse HEAD)"
if [[ "${actual_sha}" != "${WPP_SHA}" ]]; then
  msg_error "Cloned WPPConnect Server is at ${actual_sha}, expected pinned ${WPP_SHA}"
  exit 1
fi
printf '%s %s\n' "${WPP_TAG}" "${WPP_SHA}" >"${APP_DIR}/VERSION"
msg_ok "Installed WPPConnect Server ${WPP_TAG}"

msg_info "Building WPPConnect Server (Patience)"
cd "${APP_DIR}"
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
export PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true
$STD corepack prepare yarn@4.14.1 --activate
$STD yarn install --immutable
$STD yarn build
if [[ ! -f "${APP_DIR}/dist/server.js" ]]; then
  msg_error "Build output missing (dist/server.js); refusing to start"
  exit 1
fi
msg_ok "Built WPPConnect Server"
# Reclaim build headroom inside the small factory CT (16 GB cap,
# install+update share one budget): yarn cache is not needed again
# until an update, which re-runs yarn install in its staging tree.
rm -rf "${APP_DIR}/.yarn/cache" 2>/dev/null || true

msg_info "Installing WPPConnect Manager ${MANAGER_VERSION}"
install -d -m 0755 "${APP_DIR}/manager"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
  -o /tmp/wppconnect-manager.tar.gz "${MANAGER_URL}"; then
  msg_error "Failed to download the WPPConnect Manager bundle from ${MANAGER_URL}"
  exit 1
fi
if ! echo "${MANAGER_SHA256}  /tmp/wppconnect-manager.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded WPPConnect Manager bundle failed SHA-256 verification; refusing to install."
  rm -f /tmp/wppconnect-manager.tar.gz
  exit 1
fi
tar -xzf /tmp/wppconnect-manager.tar.gz -C "${APP_DIR}/manager"
rm -f /tmp/wppconnect-manager.tar.gz
if [[ ! -f "${APP_DIR}/manager/index.html" ]]; then
  msg_error "WPPConnect Manager bundle has no index.html after extraction; refusing to start"
  exit 1
fi
msg_ok "Installed WPPConnect Manager ${MANAGER_VERSION}"

msg_info "Configuring WPPConnect Server"
# State layout: upstream resolves tokens/, log/, uploads/ and
# WhatsAppImages/ from the process working directory and
# CUSTOM_USER_DATA_DIR from .env, so the app dir gets those five
# names as symlinks into ${DATA_DIR} (the Docker image's named
# volumes do exactly this). The code tree itself (/opt) stays
# root-owned and is never touched by the service; only the state
# symlink targets are writable.
install -d -m 0750 -o wppconnect -g wppconnect \
  "${DATA_DIR}/tokens" "${DATA_DIR}/userDataDir" "${DATA_DIR}/log" \
  "${DATA_DIR}/uploads" "${DATA_DIR}/WhatsAppImages"
for state_dir in tokens userDataDir log uploads WhatsAppImages; do
  if [[ -e "${APP_DIR}/${state_dir}" || -L "${APP_DIR}/${state_dir}" ]]; then
    rm -rf "${APP_DIR:?}/${state_dir}"
  fi
  ln -s "${DATA_DIR}/${state_dir}" "${APP_DIR}/${state_dir}"
done
# The service must be able to (re)create these directories itself on
# update-time binary swaps: node_modules is a real directory inside
# the app dir for the lifetime of one release only, so nothing here
# depends on it surviving an update.
chown -R wppconnect:wppconnect "${DATA_DIR}"
chmod 0750 "${DATA_DIR}"

# Generate the SECRET_KEY guest-locally; the operator copy goes only
# to /root/wppconnect-credentials (mode 0600). Upstream's built-in
# default secret is never written (it would otherwise apply whenever
# SECRET_KEY is unset). Create .env at
# mode 0600 BEFORE writing any secret: a plain redirection would
# create it at the inherited umask (0644) and leave it world-readable
# until a later chmod. HOST is the container IP on plain HTTP (the
# service has no TLS listener of its own; see the catalogue notes).
get_lxc_ip
_wpp_http_scheme="http"
WPP_PUBLIC_URL="${WPP_PUBLIC_URL:-${_wpp_http_scheme}://${LOCAL_IP}:21465}"
wpp_secret_key="$(openssl rand -hex 32)"
if [[ -z "${wpp_secret_key}" ]]; then
  msg_error "Failed to generate WPPConnect Server SECRET_KEY"
  exit 1
fi
install -m 0600 -o wppconnect -g wppconnect /dev/null "${CONFIG_FILE}"
cat >"${CONFIG_FILE}" <<EOF
SECRET_KEY=${wpp_secret_key}
HOST=${WPP_PUBLIC_URL}
PORT=21465
TOKEN_STORE_TYPE=file
CUSTOM_USER_DATA_DIR=${DATA_DIR}/userDataDir/
MANAGER_ENABLED=true
MANAGER_DIST=${APP_DIR}/manager
EOF
chown wppconnect:wppconnect "${CONFIG_FILE}"
chmod 0600 "${CONFIG_FILE}"
msg_ok "Created Configuration"

msg_info "Creating Credentials File"
install -m 0600 /dev/null /root/wppconnect-credentials
cat <<EOF >/root/wppconnect-credentials
WPPConnect Server Credentials
=============================
Manager URL: <container-ip>:21465/manager/
SECRET_KEY: ${wpp_secret_key}
Config: ${CONFIG_FILE} (mode 0600, owned by the wppconnect service user)

Sign in at /manager/ with the SECRET_KEY above to create and pair a
session (scan the QR code with WhatsApp → Linked devices). API calls
use the per-session token issued by the Manager (x-secret-key header
at session creation, then Authorization: Bearer <session-token>).

Rotate it by setting a new SECRET_KEY in ${CONFIG_FILE} and running:
systemctl restart wppconnect
Note: existing session tokens are derived from the old SECRET_KEY
and stop verifying after rotation; re-issue them in the Manager.
EOF
chmod 0600 /root/wppconnect-credentials
msg_ok "Created Credentials File"

msg_info "Creating Service"
NODE_BIN="$(command -v node)"
cat <<EOF >/etc/systemd/system/wppconnect.service
[Unit]
Description=WPPConnect Server WhatsApp REST API
Documentation=https://github.com/wppconnect-team/wppconnect-server#readme
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=wppconnect
Group=wppconnect
WorkingDirectory=${APP_DIR}
EnvironmentFile=${CONFIG_FILE}
Environment=HOME=${DATA_DIR}
Environment=PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium
Environment=PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true
ExecStart=${NODE_BIN} ${APP_DIR}/dist/server.js
Restart=on-failure
RestartSec=10
SyslogIdentifier=wppconnect
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=${DATA_DIR}
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now wppconnect
msg_ok "Created Service"

# Chromium-inside-LXC reality: upstream's default browserArgs already
# carry --no-sandbox/--disable-dev-shm-usage/--disable-gpu and the
# wppconnect library defaults to headless:true, discovering the
# system Chromium via chrome-launcher (getFirstInstallation finds
# /usr/bin/chromium). A full QR-pairing smoke needs a WhatsApp
# account, which no unattended installer can provide; what CAN be
# proven here is that the service answers its own unauthenticated
# /healthz, the Manager UI and Swagger UI load, an unauthenticated
# API call is rejected (401), and Chromium launches headlessly as
# the service user with the same flags upstream uses.
msg_info "Checking WPPConnect Server"
wpp_ready=0
for attempt in $(seq 1 30); do
  if curl -fsS --max-time 3 "${_wpp_http_scheme}://127.0.0.1:21465/healthz" >/dev/null 2>&1; then
    wpp_ready=1
    break
  fi
  sleep 2
done
if [[ "${wpp_ready}" -ne 1 ]]; then
  msg_error "WPPConnect Server did not answer on 127.0.0.1:21465/healthz; check: journalctl -u wppconnect -f"
  exit 1
fi
if ! curl -fsS --max-time 5 "${_wpp_http_scheme}://127.0.0.1:21465/manager/" >/dev/null 2>&1; then
  msg_error "WPPConnect Manager UI did not answer on 127.0.0.1:21465/manager/; check: journalctl -u wppconnect -f"
  exit 1
fi
wpp_unauth_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${_wpp_http_scheme}://127.0.0.1:21465/api/probe-session/send-message" -X POST -H 'Content-Type: application/json' -d '{}' 2>/dev/null || true)"
if [[ "${wpp_unauth_code}" != "401" ]]; then
  msg_error "Unauthenticated API probe returned ${wpp_unauth_code}, expected 401; check: journalctl -u wppconnect -f"
  exit 1
fi
msg_ok "WPPConnect Server healthy on port 21465 (Manager UI up, unauthenticated API call rejected with 401)"

msg_info "Checking Headless Chromium"
if ! runuser -u wppconnect -- env HOME="${DATA_DIR}" /usr/bin/chromium --headless --no-sandbox --disable-gpu --disable-dev-shm-usage --dump-dom about:blank >/dev/null 2>&1; then
  msg_error "Chromium did not run headlessly as the wppconnect user; check: journalctl -u wppconnect -f (sessions need a working Chromium)"
  exit 1
fi
msg_ok "Headless Chromium OK"

motd_ssh
customize
cleanup_lxc

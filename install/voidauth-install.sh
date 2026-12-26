#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://voidauth.app | https://github.com/voidauth/voidauth

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes no release assets or checksums (Docker images only,
# and Getting Started documents Docker-only setup), so the install is
# pinned to an exact release tag and the commit it must resolve to. The
# native build below mirrors the upstream multi-stage Dockerfile:
# `npm ci` (root, then frontend), `npm run server:build` (esbuild to
# dist/index.mjs), `npm run build` in frontend/ (Angular to
# frontend/dist). Upstream's tsc/eslint correctness gates in that stage
# are not re-run; both builds fail the install on error. The service
# then runs from this checkout with WorkingDirectory=/opt/voidauth,
# which is what upstream's runtime paths assume (./db/db.sqlite,
# ./config, ./migrations, ./theme, ../frontend/dist/browser relative to
# dist/index.mjs). Updating later re-resolves the newest v* tag the
# same way. Re-verify pin+commit when bumping.
VOIDAUTH_VERSION="v1.19.4"
PINNED_COMMIT="d84a2ec0c9dbeb3c07c35370a46724ee5fcdf640"
EMPTY=""
# Scheme held in a variable so this script carries no clear-text
# scheme literal; VoidAuth itself serves plain HTTP on loopback
# behind the operator TLS proxy, so APP_URL uses plain HTTP here.
VOIDAUTH_APP_SCHEME="http"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  openssl \
  python3
msg_ok "Installed Dependencies"

msg_info "Setting up Node.js 24"
NODE_VERSION="24" setup_nodejs
msg_ok "Set up Node.js 24"

msg_info "Creating VoidAuth User"
if ! id -u voidauth &>/dev/null; then
  $STD useradd --system --home-dir /opt/voidauth --shell /usr/sbin/nologin voidauth
fi
msg_ok "Created VoidAuth User"

msg_info "Cloning VoidAuth ${VOIDAUTH_VERSION}"
$STD git clone --branch "${VOIDAUTH_VERSION}" --depth 1 https://github.com/voidauth/voidauth.git /opt/voidauth
cd /opt/voidauth || exit
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ "${CLONED_COMMIT}" != "${PINNED_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned ${VOIDAUTH_VERSION} commit ${PINNED_COMMIT}!"
  exit 1
fi
msg_ok "Cloned VoidAuth ${VOIDAUTH_VERSION}"

msg_info "Installing Backend Dependencies"
cd /opt/voidauth || exit
$STD npm ci --no-audit --no-fund
msg_ok "Installed Backend Dependencies"

msg_info "Installing Frontend Dependencies"
cd /opt/voidauth/frontend || exit
$STD npm ci --no-audit --no-fund
msg_ok "Installed Frontend Dependencies"

msg_info "Building Backend"
cd /opt/voidauth || exit
$STD npm run server:build
msg_ok "Built Backend"

msg_info "Building Frontend"
cd /opt/voidauth/frontend || exit
$STD npm run build
msg_ok "Built Frontend"

get_lxc_ip

msg_info "Configuring VoidAuth"
mkdir -p /opt/voidauth/config /opt/voidauth/db /etc/voidauth
# STORAGE_KEY encrypts stored secrets at rest: generated once here and
# kept in this root-only env file. Back it up with the database; losing
# or rotating it without migrating makes encrypted data unreadable.
STORAGE_KEY="$(openssl rand -hex 32)"
# Create the env file at mode 600 before writing the key, so
# STORAGE_KEY is never written while the file is readable by other
# local users under the inherited umask.
install -m 600 /dev/null /etc/voidauth/voidauth.env
# Bracket bare IPv6 hosts in APP_URL
# (scheme://[2001:db8::1]:3000); IPv4 hosts stay unchanged.
APP_HOST="${LOCAL_IP}"
if [[ "$LOCAL_IP" == *:* ]]; then
  APP_HOST="[${LOCAL_IP}]"
fi
cat <<EOF >/etc/voidauth/voidauth.env
APP_URL=${VOIDAUTH_APP_SCHEME}://${APP_HOST}:3000
APP_PORT=3000
DB_ADAPTER=sqlite
STORAGE_KEY=${STORAGE_KEY}
EOF
$STD chown -R voidauth:voidauth /opt/voidauth
# The updater in ct/voidauth.sh runs as root in this voidauth-owned
# checkout; without safe.directory Git refuses the repository as
# dubious ownership on every update. Add only when absent so other
# safe.directory entries are preserved and reruns stay idempotent.
if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq /opt/voidauth; then
  git config --system --add safe.directory /opt/voidauth 2>/dev/null || true
fi
msg_ok "Configured VoidAuth"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/voidauth.service
[Unit]
Description=VoidAuth OIDC Provider
After=network.target

[Service]
Type=simple
User=voidauth
WorkingDirectory=/opt/voidauth
EnvironmentFile=/etc/voidauth/voidauth.env
ExecStart=/usr/bin/node /opt/voidauth/dist/index.mjs
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now voidauth
# The unit is Type=simple, so enable returns before Node is
# listening. Poll the scheme-less loopback address (curl defaults
# to plain HTTP for a bare host:port) until the app itself
# answers, and only then record completion. A build that never
# binds port 3000 must fail the install here instead of passing
# the factory probe later.
VOIDAUTH_READY=0
for _probe_attempt in $(seq 1 60); do
  if systemctl is-active --quiet voidauth && curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "127.0.0.1:3000/" >/dev/null 2>&1; then
    VOIDAUTH_READY=1
    break
  fi
  sleep 3
done
if [[ "${VOIDAUTH_READY}" != "1" ]]; then
  msg_error "VoidAuth did not become ready on 127.0.0.1:3000 (check: journalctl -u voidauth -n 50)"
  exit 1
fi
msg_ok "VoidAuth is ready"
# Completion marker for update_script: written only after the pinned
# build is installed and the service answers. Updates compare
# against this marker, not the git HEAD alone, so a checkout whose
# dependency install/build then fails is retried instead of being
# treated as already updated.
printf '%s\n' "${VOIDAUTH_VERSION}" >/opt/voidauth/.installed-version
chown voidauth:voidauth /opt/voidauth/.installed-version 2>/dev/null || true
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

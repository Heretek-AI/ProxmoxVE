#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rajnandan1/kener | https://kener.ing

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes Docker images only (no release tarball/checksum), so
# the install is pinned to an exact release tag and the commit it must
# resolve to. Upstream requires Node.js >= 24.14 and a reachable Redis
# (package.json engines; README "Run without Docker"). The database
# defaults to SQLite via knex (knexfile.ts: sqlite://./database/kener.sqlite.db).
# Re-verify the tag/commit pair before bumping:
#   git ls-remote https://github.com/rajnandan1/kener.git 'refs/tags/v4.2.3^{}'
KENER_VERSION="v4.2.3"
KENER_COMMIT="339a9fc097d0e6416fdd79d436d3da1a1e166f16"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  openssl \
  build-essential \
  python3 \
  sqlite3 \
  libsqlite3-dev \
  redis-server \
  iputils-ping
msg_ok "Installed Dependencies"

msg_info "Setting up Node.js"
NODE_VERSION="24" setup_nodejs
msg_ok "Set up Node.js"

msg_info "Creating Kener User"
if ! id -u kener &>/dev/null; then
  $STD useradd --system --home-dir /opt/kener --shell /usr/sbin/nologin kener
fi
msg_ok "Created Kener User"

msg_info "Cloning Kener ${KENER_VERSION}"
$STD git clone --branch "${KENER_VERSION}" --depth 1 https://github.com/rajnandan1/kener.git /opt/kener
cd /opt/kener || exit
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ "${CLONED_COMMIT}" != "${KENER_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned ${KENER_VERSION} commit ${KENER_COMMIT}!"
  exit 1
fi
msg_ok "Cloned Kener ${KENER_VERSION}"

msg_info "Installing Dependencies"
cd /opt/kener || exit
$STD npm ci
msg_ok "Installed Dependencies"

msg_info "Building Kener"
cd /opt/kener || exit
$STD npm run build
$STD npm prune --omit=dev
mkdir -p /opt/kener/database
msg_ok "Built Kener"

# ICMP ping monitors need CAP_NET_RAW on the ping binary (upstream
# Dockerfile grants it with setcap); without it, ping checks fail for
# the unprivileged kener service user.
$STD setcap cap_net_raw+ep /usr/bin/ping || true

get_lxc_ip

msg_info "Configuring Kener"
KENER_SECRET_KEY="$(openssl rand -base64 32)"
cat <<EOF >/opt/kener/.env
KENER_SECRET_KEY=${KENER_SECRET_KEY}
ORIGIN=http://${LOCAL_IP}:3000
REDIS_URL=redis://127.0.0.1:6379
DATABASE_URL=sqlite://./database/kener.sqlite.db
PORT=3000
NODE_ENV=production
EOF
chmod 600 /opt/kener/.env
$STD chown -R kener:kener /opt/kener
msg_ok "Configured Kener"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/kener.service
[Unit]
Description=Kener Status Page Service
After=network.target redis-server.service
Wants=redis-server.service

[Service]
Type=simple
User=kener
WorkingDirectory=/opt/kener
Environment=NODE_OPTIONS=--experimental-strip-types
EnvironmentFile=/opt/kener/.env
ExecStart=/usr/bin/node build/main.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now redis-server
systemctl enable -q --now kener
# Completion marker for update_script: written only after the pinned
# build is installed and the service is started. Updates compare
# against this marker, not the git HEAD alone, so a checkout whose
# dep install/build then fails is retried instead of being treated
# as already updated.
printf '%s\n' "${KENER_VERSION}" >/opt/kener/.installed-version
chown kener:kener /opt/kener/.installed-version 2>/dev/null || true
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

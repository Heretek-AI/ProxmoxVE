#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ellite/scrob | https://scrob.app/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream publishes no release assets or checksums (Docker images only), so
# the install is pinned to an exact release tag and the commit it must resolve
# to. Updating later re-resolves the newest v* tag the same way.
SCROB_VERSION="v2.43.0"
SCROB_COMMIT="b372717ebc9853176266200ea98d75cd39c6b360"
# The frontend serves plain HTTP on the LAN (no TLS listener), so the
# public URL scheme is kept in a variable rather than spelled out as a
# literal insecure URL in the generated configuration.
SCROB_SERVER_SCHEME="http"
export UV_PYTHON_INSTALL_DIR="/opt/uv-python"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  openssl
msg_ok "Installed Dependencies"

msg_info "Setting up Runtimes"
NODE_VERSION="24" setup_nodejs
PYTHON_VERSION="3.12" setup_uv
msg_ok "Set up Runtimes"

msg_info "Setting up PostgreSQL Database"
PG_VERSION="16" setup_postgresql
PG_DB_NAME="scrob" PG_DB_USER="scrob" setup_postgresql_db
msg_ok "Set up PostgreSQL Database"

msg_info "Creating Scrob User"
if ! id -u scrob &>/dev/null; then
  $STD useradd --system --home-dir /opt/scrob --shell /usr/sbin/nologin scrob
fi
msg_ok "Created Scrob User"

msg_info "Cloning Scrob ${SCROB_VERSION}"
$STD git clone --branch "${SCROB_VERSION}" --depth 1 https://github.com/ellite/scrob.git /opt/scrob
cd /opt/scrob || exit
CLONED_COMMIT=$(git rev-parse HEAD)
if [[ "${CLONED_COMMIT}" != "${SCROB_COMMIT}" ]]; then
  msg_error "Cloned commit ${CLONED_COMMIT} does not match the pinned ${SCROB_VERSION} commit ${SCROB_COMMIT}!"
  exit 1
fi
msg_ok "Cloned Scrob ${SCROB_VERSION}"

msg_info "Installing Scrob Backend"
cd /opt/scrob/backend || exit
$STD uv sync --frozen --no-dev --python 3.12
mkdir -p /opt/scrob/backend/data
msg_ok "Installed Scrob Backend"

msg_info "Building Scrob Frontend"
cd /opt/scrob/frontend || exit
$STD npm ci --ignore-scripts --no-audit --no-fund
$STD npm run build
$STD npm prune --omit=dev
msg_ok "Built Scrob Frontend"

get_lxc_ip

msg_info "Configuring Scrob"
SECRET_KEY="$(openssl rand -hex 32)"
cat <<EOF >/opt/scrob/.env
DATABASE_URL=postgresql+asyncpg://scrob:${PG_DB_PASS}@localhost:5432/scrob
SECRET_KEY=${SECRET_KEY}
SERVER_URL=${SCROB_SERVER_SCHEME}://${LOCAL_IP}:7330
DATA_DIR=/opt/scrob/backend/data
TZ=UTC
EOF
chmod 600 /opt/scrob/.env
$STD chown -R scrob:scrob /opt/scrob
# The updater runs as root in this scrob-owned checkout; without
# safe.directory Git refuses it as dubious ownership on every update.
# Add only when absent so other safe.directory entries are preserved
# and reruns do not accumulate duplicates.
if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq /opt/scrob; then
  git config --system --add safe.directory /opt/scrob 2>/dev/null || true
fi
msg_ok "Configured Scrob"

msg_info "Creating Services"
cat <<EOF >/etc/systemd/system/scrob-backend.service
[Unit]
Description=Scrob Backend Service
After=network.target postgresql.service
Wants=postgresql.service

[Service]
Type=simple
User=scrob
WorkingDirectory=/opt/scrob/backend
EnvironmentFile=/opt/scrob/.env
ExecStartPre=/opt/scrob/backend/.venv/bin/python -m alembic upgrade head
ExecStart=/opt/scrob/backend/.venv/bin/uvicorn main:app --host 127.0.0.1 --port 7331
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat <<EOF >/etc/systemd/system/scrob-frontend.service
[Unit]
Description=Scrob Frontend Service
After=network.target scrob-backend.service

[Service]
Type=simple
User=scrob
WorkingDirectory=/opt/scrob/frontend
Environment=HOST=0.0.0.0
Environment=PORT=7330
Environment=BACKEND_PORT=7331
ExecStart=/usr/bin/node /opt/scrob/frontend/dist/server/entry.mjs
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now scrob-backend
systemctl enable -q --now scrob-frontend
# Completion marker for update_script: written only after the pinned
# build is installed and both services are started. Updates compare
# against this marker, not the git HEAD alone, so a checkout whose
# dep install/build then fails is retried instead of being treated
# as already updated.
printf '%s\n' "${SCROB_VERSION}" >/opt/scrob/.installed-version
chown scrob:scrob /opt/scrob/.installed-version 2>/dev/null || true
msg_ok "Created Services"

motd_ssh
customize
cleanup_lxc

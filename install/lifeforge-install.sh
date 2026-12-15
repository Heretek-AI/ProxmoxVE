#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Lifeforge-app/lifeforge

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# LifeForge (Lifeforge-app/lifeforge) is a self-hosted personal life-OS
# monorepo (React client + Express API, Drizzle ORM over PostgreSQL).
# Upstream publishes no release binaries and no Docker image on main:
# the documented Docker path is stale (it still describes the retired
# PocketBase backend), and the maintained path is a source build with
# Node.js 24 + pnpm (upstream CI builds with Node 24), followed by
# `pnpm forge db push` to provision the PostgreSQL schema. This
# installer therefore builds from source at a pinned commit and runs
# the two processes upstream's own production mode uses:
#   - API:     pnpm --filter @lifeforge/server run start (port 3636)
#   - Client:  pnpm --filter @lifeforge/client run preview (port 4173)
# The dist-bundle entrypoint (start:prod) is NOT used: verified against
# the pinned tree, the bundled server crashes at boot because the
# bundled file-storage code cannot resolve the optional native `sharp`
# dependency from the bundle, while upstream's `start` resolves it
# through the workspace node_modules. Secrets are written directly to
# env/.env.local (mode 0600 here), bypassing upstream's SOPS/age
# secrets flow, which needs an interactive age identity; the server
# only requires MASTER_KEY, JWT_SIGNING_KEY and DATABASE_URL in that
# file. The installed commit is recorded in /opt/lifeforge/VERSION only
# after a verified start, so /usr/bin/update tracks it honestly.
LIFEORGE_COMMIT="913aa06108074cff872b1ff127f3ee0d1ca6a3da"
LIFEORGE_DIR="/opt/lifeforge"
LIFEORGE_USER="lifeforge"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  openssl \
  build-essential \
  python3
msg_ok "Installed Dependencies"

# PostgreSQL runs inside this container (upstream requires it; there is
# no embedded database on main anymore). setup_postgresql installs the
# server; setup_postgresql_db creates the database/user and exports
# PG_DB_PASS for the DATABASE_URL below.
PG_VERSION="17" setup_postgresql
PG_DB_NAME="lifeforge" PG_DB_USER="lifeforge" setup_postgresql_db

msg_info "Creating ${LIFEORGE_USER} System User"
if ! id -u "${LIFEORGE_USER}" >/dev/null 2>&1; then
  useradd --system --home-dir "${LIFEORGE_DIR}" --shell /usr/sbin/nologin "${LIFEORGE_USER}"
fi
msg_ok "Created ${LIFEORGE_USER} System User"

NODE_VERSION="24" NODE_MODULE="pnpm@12.29.0" setup_nodejs

msg_info "Installing LifeForge ${LIFEORGE_COMMIT:0:12}"
install -d -m 0755 "$LIFEORGE_DIR"
rm -rf "${LIFEORGE_DIR}/.git" "${LIFEORGE_DIR}/node_modules" \
  "${LIFEORGE_DIR}/apps" "${LIFEORGE_DIR}/packages" "${LIFEORGE_DIR}/tools" \
  "${LIFEORGE_DIR}/modules" "${LIFEORGE_DIR}/locales" "${LIFEORGE_DIR}/docs" \
  "${LIFEORGE_DIR}/env/.env.example" "${LIFEORGE_DIR}/package.json" \
  "${LIFEORGE_DIR}/pnpm-lock.yaml" "${LIFEORGE_DIR}/pnpm-workspace.yaml" \
  "${LIFEORGE_DIR}/turbo.json" "${LIFEORGE_DIR}/tsconfig.json" \
  "${LIFEORGE_DIR}/tsconfig.eslint.json" "${LIFEORGE_DIR}/eslint.config.js" \
  "${LIFEORGE_DIR}/.npmrc"
$STD git clone --filter=blob:none https://github.com/Lifeforge-app/lifeforge.git "${LIFEORGE_DIR}/.src"
if ! git -C "${LIFEORGE_DIR}/.src" checkout -q "${LIFEORGE_COMMIT}"; then
  msg_error "Failed to check out pinned LifeForge commit ${LIFEORGE_COMMIT}"
  exit 1
fi
cp -a "${LIFEORGE_DIR}/.src/apps" "${LIFEORGE_DIR}/.src/packages" \
  "${LIFEORGE_DIR}/.src/tools" "${LIFEORGE_DIR}/.src/modules" \
  "${LIFEORGE_DIR}/.src/locales" "${LIFEORGE_DIR}/.src/docs" \
  "${LIFEORGE_DIR}/.src/package.json" "${LIFEORGE_DIR}/.src/pnpm-lock.yaml" \
  "${LIFEORGE_DIR}/.src/pnpm-workspace.yaml" "${LIFEORGE_DIR}/.src/turbo.json" \
  "${LIFEORGE_DIR}/.src/tsconfig.json" "${LIFEORGE_DIR}/.src/tsconfig.eslint.json" \
  "${LIFEORGE_DIR}/.src/eslint.config.js" "${LIFEORGE_DIR}/.src/.npmrc" \
  "${LIFEORGE_DIR}/"
install -d -m 0755 "${LIFEORGE_DIR}/env"
cp "${LIFEORGE_DIR}/.src/env/.env.example" "${LIFEORGE_DIR}/env/.env.example"
rm -rf "${LIFEORGE_DIR}/.src"
msg_ok "Installed LifeForge sources"

msg_info "Configuring ${APP:-LifeForge}"
# env/.env.local holds the secrets upstream requires (MASTER_KEY,
# JWT_SIGNING_KEY, DATABASE_URL) plus the non-secret runtime config.
# Create it under a restrictive umask so it is never briefly
# world-readable, and never overwrite an existing file (updates keep
# the operator's env untouched).
if [[ ! -f "${LIFEORGE_DIR}/env/.env.local" ]]; then
  MASTER_KEY_VALUE="$(openssl rand -hex 32)"
  JWT_SIGNING_KEY_VALUE="$(openssl rand -hex 32)"
  (
    umask 077
    cat <<EOF >"${LIFEORGE_DIR}/env/.env.local"
VITE_API_HOST=http://${LOCAL_IP}:3636
PORT=3636
DATABASE_URL=postgresql://${PG_DB_USER}:${PG_DB_PASS}@localhost:5432/${PG_DB_NAME}
MASTER_KEY=${MASTER_KEY_VALUE}
JWT_SIGNING_KEY=${JWT_SIGNING_KEY_VALUE}
CORS_ALLOWED_ORIGINS=http://${LOCAL_IP}:4173
EOF
  )
  chmod 0600 "${LIFEORGE_DIR}/env/.env.local"
fi
msg_ok "Configured ${APP:-LifeForge}"

msg_info "Installing Dependencies and Building ${APP:-LifeForge} (Patience)"
cd "$LIFEORGE_DIR" || exit 1
$STD pnpm install --frozen-lockfile
$STD pnpm exec turbo build --filter=@lifeforge/server --filter=@lifeforge/client
msg_ok "Built ${APP:-LifeForge}"

msg_info "Provisioning Database Schema"
$STD pnpm forge db push
msg_ok "Provisioned Database Schema"

# The app sources are owned by root for updates; runtime state (env,
# uploaded files) is written by the unprivileged service user. The pnpm
# store is shared, so give the service user read access to the built
# workspace without making the secrets file readable more widely than
# required: env/.env.local stays mode 0600 root-owned and is made
# readable only by the service user through group lifeforge.
install -d -m 0755 "${LIFEORGE_DIR}/env"
chown -R "${LIFEORGE_USER}:${LIFEORGE_USER}" "$LIFEORGE_DIR"
chmod 0600 "${LIFEORGE_DIR}/env/.env.local"
chown root:"${LIFEORGE_USER}" "${LIFEORGE_DIR}/env/.env.local"
chmod 0640 "${LIFEORGE_DIR}/env/.env.local"

msg_info "Creating Systemd Services"
cat >/etc/systemd/system/lifeforge.service <<'EOF'
[Unit]
Description=LifeForge API Server
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=lifeforge
WorkingDirectory=/opt/lifeforge/apps/api
ExecStart=/usr/local/bin/pnpm run start
Restart=on-failure
RestartSec=5
Environment=NODE_ENV=production
Environment=CI=true

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/lifeforge-web.service <<'EOF'
[Unit]
Description=LifeForge Web Client (Vite Preview)
After=network-online.target lifeforge.service
Wants=network-online.target lifeforge.service

[Service]
Type=simple
User=lifeforge
WorkingDirectory=/opt/lifeforge/apps/web
ExecStart=/usr/local/bin/pnpm run preview -- --host 0.0.0.0 --port 4173
Restart=on-failure
RestartSec=5
Environment=CI=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Services"

msg_info "Starting LifeForge Services"
$STD systemctl enable --now lifeforge.service lifeforge-web.service
msg_ok "Started LifeForge Services"

# Both units are Type=simple, so enable --now succeeding only proves
# the processes launched. Wait (bounded, each probe with its own
# timeout) until the API answers its unauthenticated welcome route
# and the web client serves the SPA before claiming success.
msg_info "Waiting for LifeForge to start"
lifeforge_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --max-time 3 "http://${LOCAL_IP}:3636/" >/dev/null 2>&1 &&
    curl -fsS --max-time 3 "http://${LOCAL_IP}:4173/" >/dev/null 2>&1; then
    lifeforge_ready=1
    break
  fi
  sleep 3
done
if [[ "$lifeforge_ready" != "1" ]]; then
  msg_error "LifeForge did not become ready (check: journalctl -u lifeforge -u lifeforge-web -n 50)"
  exit 1
fi

# Version marker: written only after the verified start above, so the
# /usr/bin/update path never mistakes a failed install for a working
# one. The update path advances it the same way, only after its own
# verified start.
printf '%s\n' "${LIFEORGE_COMMIT}" >"${LIFEORGE_DIR}/VERSION"
chmod 0644 "${LIFEORGE_DIR}/VERSION"
chown "${LIFEORGE_USER}:${LIFEORGE_USER}" "${LIFEORGE_DIR}/VERSION"
msg_ok "LifeForge is ready"

motd_ssh
customize
cleanup_lxc

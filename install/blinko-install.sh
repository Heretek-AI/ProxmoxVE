#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/blinkospace/blinko

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  build-essential \
  python3 \
  pkg-config \
  openssl \
  libssl-dev
msg_ok "Installed Dependencies"

PG_VERSION="16" PG_MODULES="pgvector" setup_postgresql
PG_DB_NAME="blinko" PG_DB_USER="blinko" PG_DB_EXTENSIONS="vector" setup_postgresql_db

NODE_VERSION="20" setup_nodejs

msg_info "Installing Bun"
export BUN_INSTALL="/root/.bun"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://bun.sh/install | $STD bash
ln -sf /root/.bun/bin/bun /usr/local/bin/bun
ln -sf /root/.bun/bin/bunx /usr/local/bin/bunx
msg_ok "Installed Bun"

fetch_and_deploy_gh_release "blinko" "blinkospace/blinko" "tarball"

# fetch_and_deploy_gh_release records the new version in ~/.blinko
# immediately. Hold it back until the build and migrations below
# succeed, so a failed install is retried instead of being mistaken
# for a completed one.
BLINKO_VERSION_FILE="$HOME/.blinko"
BLINKO_NEW_VERSION=""
if [[ -f "$BLINKO_VERSION_FILE" ]]; then
  BLINKO_NEW_VERSION="$(cat "$BLINKO_VERSION_FILE")"
  rm -f "$BLINKO_VERSION_FILE"
fi

msg_info "Configuring ${APP:-Blinko}"
NEXTAUTH_SECRET_VALUE=$(openssl rand -hex 32)
mkdir -p /opt/blinko/.blinko
# .env holds secrets: create it under a restrictive umask so it is
# never briefly world-readable before the chmod below.
(
  umask 077
  cat <<EOF >/opt/blinko/.env
NODE_ENV=production
NEXTAUTH_URL=http://${LOCAL_IP}:1111
NEXT_PUBLIC_BASE_URL=http://${LOCAL_IP}:1111
NEXTAUTH_SECRET=${NEXTAUTH_SECRET_VALUE}
DATABASE_URL=postgresql://${PG_DB_USER}:${PG_DB_PASS}@localhost:5432/${PG_DB_NAME}
EOF
)
chmod 600 /opt/blinko/.env
msg_ok "Configured ${APP:-Blinko}"

msg_info "Building ${APP:-Blinko} (Patience)"
cd /opt/blinko
$STD bun install --unsafe-perm
$STD bunx prisma generate
$STD bun run build:web
$STD bun run build:seed
msg_ok "Built ${APP:-Blinko}"

msg_info "Assembling Runtime"
mkdir -p /opt/blinko-runtime/server /opt/blinko-runtime/node_modules/.prisma
cp -r /opt/blinko/dist/. /opt/blinko-runtime/server/
cp /opt/blinko/server/lute.min.js /opt/blinko-runtime/server/lute.min.js
cp -r /opt/blinko/prisma /opt/blinko-runtime/prisma
cp -r /opt/blinko/node_modules/.prisma/client /opt/blinko-runtime/node_modules/.prisma/client
ln -sfn /opt/blinko/.blinko /opt/blinko-runtime/.blinko
ln -sfn /opt/blinko/.env /opt/blinko-runtime/.env
cd /opt/blinko-runtime
$STD npm install @node-rs/crc32 lightningcss sharp@0.34.1 prisma@5.21.1
$STD npm install sqlite3@5.1.7
$STD npm install --legacy-peer-deps llamaindex @langchain/community@0.3.40
$STD npm install @libsql/client @libsql/core
$STD npx prisma generate
rm -rf /opt/blinko/node_modules /opt/blinko/dist
msg_ok "Assembled Runtime"

msg_info "Running Migrations"
set -a
# shellcheck disable=SC1091
source /opt/blinko/.env
set +a
$STD npx prisma migrate deploy
$STD node server/seed.js
msg_ok "Ran Migrations"

# Build and migrations succeeded: record the deployed version now.
if [[ -n "$BLINKO_NEW_VERSION" ]]; then
  printf '%s\n' "$BLINKO_NEW_VERSION" >"$BLINKO_VERSION_FILE"
fi

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/blinko.service
[Unit]
Description=Blinko Service
After=network.target postgresql.service
Wants=postgresql.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/blinko-runtime
EnvironmentFile=/opt/blinko/.env
ExecStart=/usr/bin/node server/index.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now blinko
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wsj-br/duplistatus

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
  python3 \
  jq \
  curl
msg_ok "Installed Dependencies"

NODE_VERSION="24" NODE_MODULE="corepack" setup_nodejs

fetch_and_deploy_gh_release "duplistatus" "wsj-br/duplistatus" "tarball"

# fetch_and_deploy_gh_release records the new version in
# ~/.duplistatus immediately. Hold it back until the build below
# succeeds and the services are running, so a failed install is
# retried instead of being mistaken for a completed one.
DUPLISTATUS_VERSION_FILE="$HOME/.duplistatus"
DUPLISTATUS_NEW_VERSION=""
if [[ -f "$DUPLISTATUS_VERSION_FILE" ]]; then
  DUPLISTATUS_NEW_VERSION="$(cat "$DUPLISTATUS_VERSION_FILE")"
  rm -f "$DUPLISTATUS_VERSION_FILE"
fi

msg_info "Creating Service User"
if ! id duplistatus >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --home-dir /opt/duplistatus-runtime --shell /usr/sbin/nologin duplistatus
fi
msg_ok "Created Service User"

msg_info "Configuring ${APP:-Duplistatus}"
TZ_VALUE="UTC"
if [[ -f /etc/timezone ]]; then
  TZ_VALUE="$(cat /etc/timezone)"
fi
mkdir -p /opt/duplistatus/data
# The env file carries no secrets, but create it under a restrictive
# umask anyway so its mode is never briefly world-readable; systemd
# reads it as root before dropping to the service user.
(
  umask 077
  cat <<EOF >/opt/duplistatus/.env
NODE_ENV=production
HOSTNAME=0.0.0.0
PORT=9666
CRON_PORT=9667
CRON_BIND_HOST=127.0.0.1
TZ=${TZ_VALUE}
PWD_ENFORCE=true
PWD_MIN_LEN=8
NEXT_TELEMETRY_DISABLED=1
EOF
)
chmod 600 /opt/duplistatus/.env
msg_ok "Configured ${APP:-Duplistatus}"

msg_info "Building ${APP:-Duplistatus} (Patience)"
cd /opt/duplistatus
PNPM_VERSION=$(jq -r '.packageManager | ltrimstr("pnpm@")' /opt/duplistatus/package.json)
$STD corepack prepare "pnpm@${PNPM_VERSION}" --activate
$STD corepack enable
$STD pnpm install --frozen-lockfile
$STD pnpm run build
$STD npm install -g --allow-scripts=esbuild esbuild@0.25.1
NODE_PATH="$(npm root -g)" node scripts/bundle-cron-service.cjs
msg_ok "Built ${APP:-Duplistatus}"

msg_info "Assembling Runtime"
# Mirror upstream's Dockerfile runner layout natively (no Docker in
# the LXC): the Next.js standalone output at the runtime root, static
# assets and public files alongside it, the bundled cron service in
# dist/, and peer-ip.cjs in scripts/. The application resolves its
# data directory from the working directory, so runtime/data links
# to /opt/duplistatus/data, which persists across updates.
rm -rf /opt/duplistatus-runtime
mkdir -p /opt/duplistatus-runtime/.next/static /opt/duplistatus-runtime/dist /opt/duplistatus-runtime/scripts /opt/duplistatus-runtime/public
cp -r /opt/duplistatus/.next/standalone/. /opt/duplistatus-runtime/
cp -r /opt/duplistatus/.next/static/. /opt/duplistatus-runtime/.next/static/
cp -r /opt/duplistatus/public/. /opt/duplistatus-runtime/public/
cp /opt/duplistatus/dist/cron-service.cjs /opt/duplistatus-runtime/dist/cron-service.cjs
cp /opt/duplistatus/scripts/peer-ip.cjs /opt/duplistatus-runtime/scripts/peer-ip.cjs
rm -rf /opt/duplistatus-runtime/data
ln -sfn /opt/duplistatus/data /opt/duplistatus-runtime/data
chown -R duplistatus:duplistatus /opt/duplistatus-runtime /opt/duplistatus/data
msg_ok "Assembled Runtime"

msg_info "Creating Services"
cat <<EOF >/etc/systemd/system/duplistatus.service
[Unit]
Description=Duplistatus Service
After=network.target

[Service]
Type=simple
User=duplistatus
Group=duplistatus
WorkingDirectory=/opt/duplistatus-runtime
EnvironmentFile=/opt/duplistatus/.env
ExecStart=/usr/bin/node --require ./scripts/peer-ip.cjs server.js
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
cat <<EOF >/etc/systemd/system/duplistatus-cron.service
[Unit]
Description=Duplistatus Cron Service
After=network.target duplistatus.service
Wants=duplistatus.service

[Service]
Type=simple
User=duplistatus
Group=duplistatus
WorkingDirectory=/opt/duplistatus-runtime
EnvironmentFile=/opt/duplistatus/.env
ExecStart=/usr/bin/node dist/cron-service.cjs
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q --now duplistatus
systemctl enable -q --now duplistatus-cron
msg_ok "Created Services"

msg_info "Waiting for ${APP:-Duplistatus} to become ready"
for attempt in $(seq 1 30); do
  if curl -fsS http://127.0.0.1:9666/api/health >/dev/null 2>&1; then
    msg_ok "Duplistatus is ready"
    break
  fi
  if [[ "$attempt" == "30" ]]; then
    msg_warn "Duplistatus did not answer on http://127.0.0.1:9666/api/health within 30s; check: journalctl -u duplistatus -u duplistatus-cron"
  fi
  sleep 1
done

# Rotate the upstream-seeded default admin password. Upstream seeds
# admin / Duplistatus09 (bcrypt, must_change_password=1) on first DB
# init with no env override; this installer binds 0.0.0.0:9666, so a
# fresh install must not accept that published password on the network.
# If the stored hash still verifies against the published default,
# replace it (services stopped, consistent DB) with a per-install
# generated password delivered only via the mode-0600 credentials file;
# must_change_password stays 1 so first login forces a change. If the
# hash no longer matches the default (already rotated), leave it alone.
DUPLISTATUS_CREDENTIALS_FILE="/root/duplistatus-credentials.txt"
if [[ ! -f "$DUPLISTATUS_CREDENTIALS_FILE" && -f /opt/duplistatus/data/backups.db ]]; then
  msg_info "Rotating the seeded default admin password"
  DUPLISTATUS_ADMIN_PASSWORD="Aa1!$(openssl rand -hex 12)"
  export DUPLISTATUS_ADMIN_PASSWORD
  systemctl stop duplistatus-cron duplistatus
  set +e
  NODE_PATH="/opt/duplistatus/node_modules" node -e '
const Database = require("better-sqlite3");
const bcrypt = require("bcrypt");
const db = new Database("/opt/duplistatus/data/backups.db");
const row = db.prepare("SELECT password_hash FROM users WHERE username = ?").get("admin");
if (!row) { console.error("admin user not found"); process.exit(1); }
if (!bcrypt.compareSync("Duplistatus09", row.password_hash)) {
  console.log("admin password already rotated; leaving unchanged");
  process.exit(3);
}
const hash = bcrypt.hashSync(process.env.DUPLISTATUS_ADMIN_PASSWORD, 12);
const info = db.prepare("UPDATE users SET password_hash = ?, must_change_password = 1, failed_login_attempts = 0, locked_until = NULL, updated_at = CURRENT_TIMESTAMP WHERE username = ?").run(hash, "admin");
if (info.changes !== 1) { console.error("admin password update affected no row"); process.exit(1); }
db.prepare("UPDATE audit_log SET details = replace(details, ?, ?) WHERE CAST(details AS TEXT) LIKE ?").run("Duplistatus09", "<rotated>", "%Duplistatus09%");
console.log("admin password rotated");
'
  rotate_rc=$?
  set -e
  if [[ "$rotate_rc" == "1" || "$rotate_rc" == "2" ]]; then
    unset DUPLISTATUS_ADMIN_PASSWORD
    msg_error "Failed to rotate the seeded default admin password; services left stopped. Fix manually (journalctl -u duplistatus) — the published default password must not remain valid."
    exit 1
  fi
  if [[ "$rotate_rc" == "0" ]]; then
    (
      umask 077
      cat <<EOF >"$DUPLISTATUS_CREDENTIALS_FILE"
Duplistatus initial admin credential (keep private; change on first login)
Username: admin
Password: ${DUPLISTATUS_ADMIN_PASSWORD}
EOF
    )
    chmod 600 "$DUPLISTATUS_CREDENTIALS_FILE"
  fi
  unset DUPLISTATUS_ADMIN_PASSWORD
  systemctl start duplistatus duplistatus-cron
  msg_ok "Admin credential ready (see ${DUPLISTATUS_CREDENTIALS_FILE})"
fi

# Build succeeded and the services are running: record the deployed
# version now.
if [[ -n "$DUPLISTATUS_NEW_VERSION" ]]; then
  printf '%s\n' "$DUPLISTATUS_NEW_VERSION" >"$DUPLISTATUS_VERSION_FILE"
fi

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/orangecoding/fredy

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
  ca-certificates \
  curl \
  fonts-freefont-ttf \
  fonts-ipafont-gothic \
  fonts-liberation \
  fonts-noto-color-emoji \
  fonts-tlwg-loma-otf \
  fonts-unifont \
  fonts-wqy-zenhei \
  git \
  libasound2t64 \
  libatk-bridge2.0-0t64 \
  libatk1.0-0t64 \
  libcups2t64 \
  libdbus-1-3 \
  libdrm2 \
  libegl1 \
  libgbm1 \
  libgtk-3-0t64 \
  libnspr4 \
  libnss3 \
  libx11-xcb1 \
  libxcomposite1 \
  libxdamage1 \
  libxrandr2 \
  xz-utils \
  xdg-utils
msg_ok "Installed Dependencies"

msg_info "Installing Build Tools"
$STD apt-get install -y \
  build-essential \
  python3
msg_ok "Installed Build Tools"

NODE_VERSION="24" NODE_MODULE="yarn" setup_nodejs

msg_info "Creating Fredy User"
if ! id fredy >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/fredy --create-home --shell /usr/sbin/nologin fredy
fi
mkdir -p /var/lib/fredy/db /var/lib/fredy/conf /var/lib/fredy/.cache
chown -R fredy:fredy /var/lib/fredy
chmod 0750 /var/lib/fredy
msg_ok "Created Fredy User"

msg_info "Installing Fredy"
fredy_version="${var_fredy_version:-latest}"
if [[ "${fredy_version}" != "latest" ]]; then
  fredy_version="${fredy_version#v}"
fi
fetch_and_deploy_gh_release "fredy" "orangecoding/fredy" "tarball" "${fredy_version}" "/opt/fredy"
msg_ok "Installed Fredy"

# Fredy resolves its SQLite directory as <cwd>/<sqlitepath without leading
# slash>, so with WorkingDirectory=/opt/fredy a config of "/db" lands on
# /opt/fredy/db. The Docker image symlinks /fredy/db -> /db and
# /fredy/conf -> /conf; mirror that layout so /var/lib/fredy holds the real
# database and config across updates.
msg_info "Linking Fredy Data Directories"
if [[ -d /opt/fredy/db && ! -L /opt/fredy/db ]]; then
  shopt -s nullglob dotglob
  db_entries=(/opt/fredy/db/*)
  shopt -u nullglob dotglob
  db_has_data=0
  for db_entry in "${db_entries[@]}"; do
    if [[ "${db_entry##*/}" != ".gitkeep" ]]; then
      db_has_data=1
      break
    fi
  done
  if [[ "${db_has_data}" -eq 1 ]]; then
    cp -a /opt/fredy/db/. /var/lib/fredy/db/ || {
      msg_error "Failed to move existing Fredy database into /var/lib/fredy/db"
      exit 1
    }
  fi
  rm -rf /opt/fredy/db
fi
if [[ -d /opt/fredy/conf && ! -L /opt/fredy/conf ]]; then
  if [[ -n "$(ls -A /opt/fredy/conf 2>/dev/null)" ]]; then
    cp -a /opt/fredy/conf/. /var/lib/fredy/conf/ || {
      msg_error "Failed to move existing Fredy config into /var/lib/fredy/conf"
      exit 1
    }
  fi
  rm -rf /opt/fredy/conf
fi
if [[ ! -e /opt/fredy/db && ! -L /opt/fredy/db ]]; then
  ln -s /var/lib/fredy/db /opt/fredy/db
fi
if [[ ! -e /opt/fredy/conf && ! -L /opt/fredy/conf ]]; then
  ln -s /var/lib/fredy/conf /opt/fredy/conf
fi
mkdir -p /var/lib/fredy/db /var/lib/fredy/conf
# Upstream ships conf/config.json with {"sqlitepath":"/db"} and recreates it
# with that default when missing; write it explicitly so a fresh install
# never depends on the tarball carrying it.
if [[ ! -f /var/lib/fredy/conf/config.json ]]; then
  printf '%s\n' '{"sqlitepath":"/db"}' >/var/lib/fredy/conf/config.json
fi
chown -R fredy:fredy /var/lib/fredy
chmod 0644 /var/lib/fredy/conf/config.json
msg_ok "Linked Fredy Data Directories"

msg_info "Building Fredy (Patience)"
cd /opt/fredy || exit 1
$STD yarn install --frozen-lockfile --network-timeout 600000
$STD yarn build:frontend
msg_ok "Built Fredy"

msg_info "Purging Build Tools"
$STD apt-get purge -y python3 make g++
$STD apt-get autoremove -y
msg_ok "Purged Build Tools"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/fredy.service
[Unit]
Description=Fredy (self-hosted real estate finder)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=fredy
Group=fredy
Environment=NODE_ENV=production
Environment=HOME=/var/lib/fredy
Environment=XDG_CACHE_HOME=/var/lib/fredy/.cache
WorkingDirectory=/opt/fredy
ExecStart=/usr/bin/node index.js
Restart=on-failure
RestartSec=5
ReadWritePaths=/var/lib/fredy
CapabilityBoundingSet=
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateTmp=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload

# Replace Fredy's known bootstrap password before the service can
# accept connections: on a fresh database Fredy creates admin/admin
# (accepted by the login route with no forced change) and listens on
# 0.0.0.0:9998, so anyone reaching the port before the owner signs in
# owns the instance. Run upstream's own storage init headlessly (no
# HTTP listener): migrations + ensureAdminUserExists create the admin
# account exactly as first start would, then the password is replaced
# only if it still verifies as the known default - an existing
# operator password is never rotated. The generated password travels
# in the environment only (never argv) and is saved mode 600 only when
# actually applied. Any failure refuses to enable the service instead
# of exposing the known default.
FREDY_CREDS_FILE="/root/.fredy-credentials"
if [[ ! -f "${FREDY_CREDS_FILE}" ]]; then
  msg_info "Setting Fredy Administrator Password"
  FREDY_NODE_BIN="$(command -v node || true)"
  if [[ -z "${FREDY_NODE_BIN}" ]]; then
    msg_error "Node.js not found; refusing to enable fredy with the known default administrator password"
    exit 1
  fi
  FREDY_TEMP_CRED="$(mktemp)"
  chmod 600 "${FREDY_TEMP_CRED}"
  if ! openssl rand -base64 24 | tr -d '\n' | tr '+/' '-_' >"${FREDY_TEMP_CRED}"; then
    msg_error "Failed to generate the Fredy administrator password; refusing to enable fredy with the known default administrator password"
    rm -f "${FREDY_TEMP_CRED}"
    exit 1
  fi
  FREDY_BOOTSTRAP_PASSWORD="$(cat "${FREDY_TEMP_CRED}")"
  if [[ -z "${FREDY_BOOTSTRAP_PASSWORD}" || "${#FREDY_BOOTSTRAP_PASSWORD}" -lt 12 ]]; then
    msg_error "Generated Fredy administrator password is too short; refusing to enable fredy with the known default administrator password"
    rm -f "${FREDY_TEMP_CRED}"
    unset FREDY_BOOTSTRAP_PASSWORD
    exit 1
  fi
  FREDY_BOOTSTRAP_RC=0
  FREDY_BOOTSTRAP_OUT="$(
    export FREDY_BOOTSTRAP_PASSWORD="${FREDY_BOOTSTRAP_PASSWORD}"
    cd /opt/fredy || exit 1
    runuser -u fredy -- env HOME=/var/lib/fredy NODE_ENV=production "${FREDY_NODE_BIN}" --input-type=module -e '
const pw = process.env.FREDY_BOOTSTRAP_PASSWORD;
if (!pw || pw.length < 12) { console.error("bootstrap password missing or too short"); process.exit(2); }
const SqliteConnection = (await import("file:///opt/fredy/lib/services/storage/SqliteConnection.js")).default;
const { runMigrations } = await import("file:///opt/fredy/lib/services/storage/migrations/migrate.js");
const userStorage = await import("file:///opt/fredy/lib/services/storage/userStorage.js");
const hasher = await import("file:///opt/fredy/lib/services/security/hash.js");
await SqliteConnection.init();
await runMigrations();
await userStorage.ensureAdminUserExists();
const admin = userStorage.getUserWithSecretsByUsername(userStorage.ADMIN_USERNAME);
if (!admin || !(await hasher.verify(userStorage.DEFAULT_ADMIN_PASSWORD, admin.password))) {
  console.log("FREDY_BOOTSTRAP_PRESERVED");
} else {
  userStorage.updatePasswordHash({ userId: admin.id, passwordHash: await hasher.hash(pw) });
  const updated = userStorage.getUserWithSecretsByUsername(userStorage.ADMIN_USERNAME);
  if (!updated || !(await hasher.verify(pw, updated.password))) {
    console.error("bootstrap password verification failed");
    process.exit(3);
  }
  console.log("FREDY_BOOTSTRAP_APPLIED");
}
' 2>&1
  )" || FREDY_BOOTSTRAP_RC=$?
  if [[ "${FREDY_BOOTSTRAP_RC}" != 0 || "${FREDY_BOOTSTRAP_OUT}" != *"FREDY_BOOTSTRAP_"* ]]; then
    msg_error "Failed to replace the Fredy default administrator password (exit ${FREDY_BOOTSTRAP_RC}); refusing to enable fredy with the known default administrator password. Output: ${FREDY_BOOTSTRAP_OUT}"
    rm -f "${FREDY_TEMP_CRED}"
    unset FREDY_BOOTSTRAP_PASSWORD
    exit 1
  fi
  if [[ "${FREDY_BOOTSTRAP_OUT}" == *"FREDY_BOOTSTRAP_APPLIED"* ]]; then
    {
      printf 'Fredy administrator credentials (generated at install)\n'
      printf 'Username: admin\n'
      printf 'Password: %s\n' "${FREDY_BOOTSTRAP_PASSWORD}"
      printf '\nSign in and change this password immediately, then delete this file.\n'
    } >"${FREDY_CREDS_FILE}"
    chmod 600 "${FREDY_CREDS_FILE}"
    msg_ok "Wrote Fredy Credentials to ${FREDY_CREDS_FILE} (mode 600)"
  else
    msg_warn "Existing Fredy administrator password preserved (no known-default password replaced); no credentials file written"
  fi
  rm -f "${FREDY_TEMP_CRED}"
  unset FREDY_BOOTSTRAP_PASSWORD
fi

$STD systemctl enable --now fredy
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

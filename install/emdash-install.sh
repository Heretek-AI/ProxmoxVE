#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/emdash-cms/emdash

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# EmDash is not a standalone server binary: it is an Astro integration
# (npm package "emdash") that ships inside a scaffolded Astro site
# created by `npm create emdash` (create-emdash). The honest native
# install is therefore the documented Node.js path
# (docs.emdashcms.com/deployment/nodejs): scaffold the Node starter
# template, apply the documented production data paths, build, and
# run `node ./dist/server/entry.mjs` under systemd. No Docker, no
# Cloudflare account, no separate database server.
#
# Pinned scaffold (verified live 2026-12-15):
#   create-emdash@1.8.0  (--platform node --template starter --pm npm)
#   emdash@1.8.0         (framework, npm registry "latest" at pin time)
#   Node.js >=22.23.4 required by the deployment docs; provisioned
#   here as Node 24 via setup_nodejs, like ct/strapi.sh.
# The scaffolder writes a generated EMDASH_ENCRYPTION_KEY to the
# site's .env (mode 0600 below, owned by the service user). That key
# is generated inside the guest at install time; it is never committed
# anywhere. Back it up with the site data: without it, plugin secrets
# cannot be decrypted.
EMDASH_VERSION="1.8.0"
CREATE_EMDASH_VERSION="1.8.0"
EMDASH_ROOT="/opt/emdash"
EMDASH_SITE="${EMDASH_ROOT}/site"
EMDASH_MARKER_DIR="/opt/emdash"
EMDASH_PORT="4321"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

NODE_VERSION="24" setup_nodejs

# Dedicated service user. The site is built as root (npm install and
# astro build need the toolchain), then handed to this user; the
# systemd unit runs Node as emdash (not root) with the usual
# hardening. SQLite lives in the site's data/ directory and media in
# data/uploads/, both owned by this user.
msg_info "Creating EmDash service user"
if ! id -u emdash >/dev/null 2>&1; then
  useradd --system --create-home --home-dir /var/lib/emdash --shell /usr/sbin/nologin emdash
fi
msg_ok "Created EmDash service user"

# Scaffold the pinned Node starter site. Non-interactive flags are
# the create-emdash documented contract (--platform node
# --template starter --pm npm --install --yes --force); the project
# name "." scaffolds into the empty staging directory.
msg_info "Scaffolding EmDash ${EMDASH_VERSION} starter site (Node, SQLite)"
install -d -m 0755 "$EMDASH_ROOT" "$EMDASH_SITE"
if ! (cd "$EMDASH_SITE" && npm create "emdash@${CREATE_EMDASH_VERSION}" . -- --platform node --template starter --pm npm --install --yes --force); then
  msg_error "Scaffolding the EmDash site with create-emdash@${CREATE_EMDASH_VERSION} failed; check journalctl output above and npm registry reachability."
  exit 1
fi
if [[ ! -f "${EMDASH_SITE}/package.json" || ! -f "${EMDASH_SITE}/astro.config.mjs" ]]; then
  msg_error "Scaffolded site is incomplete (package.json/astro.config.mjs missing); the create-emdash output layout changed?"
  exit 1
fi
msg_ok "Scaffolded EmDash starter site"

# Pin the framework to the exact version this installer was verified
# against. The template declares "emdash": "^1.7.0", which npm
# resolved to 1.8.0 at pin time; install the pinned version
# explicitly so a later registry release cannot silently change
# what a fresh install gets. The /usr/bin/update path in
# ct/emdash.sh resolves newer versions from the npm registry and
# refuses downgrades.
msg_info "Pinning EmDash framework ${EMDASH_VERSION}"
if ! (cd "$EMDASH_SITE" && npm install "emdash@${EMDASH_VERSION}"); then
  msg_error "Installing emdash@${EMDASH_VERSION} failed; refusing to continue with an unpinned framework."
  exit 1
fi
msg_ok "Pinned EmDash framework ${EMDASH_VERSION}"

# Production data paths per docs.emdashcms.com/deployment/nodejs:
# the template's astro.config.mjs points SQLite at file:./data.db
# and media at ./uploads (development defaults). Rewrite both to
# the documented single data directory so database, WAL files and
# media back up -- and survive updates -- as one tree. Verified by
# building and running the rewritten scaffold (health endpoint 200,
# admin redirects to the setup wizard).
msg_info "Configuring EmDash production data paths"
sed -i \
  -e 's|file:./data.db|file:./data/emdash.db|' \
  -e 's|directory: "./uploads"|directory: "./data/uploads"|' \
  "${EMDASH_SITE}/astro.config.mjs"
if ! grep -q 'file:./data/emdash.db' "${EMDASH_SITE}/astro.config.mjs"; then
  msg_error "SQLite path rewrite did not apply to astro.config.mjs; the template layout changed - refusing to install with development data paths."
  exit 1
fi
if ! grep -q 'directory: "./data/uploads"' "${EMDASH_SITE}/astro.config.mjs"; then
  msg_error "Media directory rewrite did not apply to astro.config.mjs; the template layout changed - refusing to install with development media paths."
  exit 1
fi
install -d -m 0755 "${EMDASH_SITE}/data/uploads"
msg_ok "Configured EmDash production data paths"

# The scaffolder writes EMDASH_ENCRYPTION_KEY into .env. The
# standalone Node entry does not load .env by itself
# (docs.emdashcms.com/deployment/nodejs), so the systemd unit below
# reads it via EnvironmentFile and Node is started with
# --env-file as well for local parity. Lock the file down: it holds
# the plugin-secret encryption key.
if [[ ! -f "${EMDASH_SITE}/.env" ]]; then
  msg_error "The scaffolder did not write ${EMDASH_SITE}/.env (EMDASH_ENCRYPTION_KEY); refusing to install without an encryption key."
  exit 1
fi
chmod 0600 "${EMDASH_SITE}/.env"
msg_ok "Secured EmDash encryption-key file (0600)"

# Production build. EmDash's own Dockerfile raises the Node heap for
# the build (NODE_OPTIONS=--max-old-space-size=4096); 3072 is enough
# for the starter template on the default 4096 MB container and
# leaves headroom for the OS, mirroring ct/strapi.sh.
msg_info "Building EmDash site"
if ! (cd "$EMDASH_SITE" && NODE_OPTIONS=--max-old-space-size=3072 npm run build); then
  msg_error "Building the EmDash site failed; check the build output above."
  exit 1
fi
if [[ ! -f "${EMDASH_SITE}/dist/server/entry.mjs" ]]; then
  msg_error "Build did not produce dist/server/entry.mjs; the Astro node adapter output layout changed?"
  exit 1
fi
msg_ok "Built EmDash site"

# Ownership: the whole site tree (code, node_modules, build output,
# .env, data/) belongs to the service user. Granted only after the
# scaffold/build edits above so the installer's edits are not
# overwritten by a later chown race.
msg_info "Setting EmDash ownership"
chown -R emdash:emdash "$EMDASH_ROOT"
msg_ok "Set EmDash ownership"

# Systemd unit, following the documented Node.js deployment:
# standalone entry on HOST/PORT 4321, .env via EnvironmentFile and
# --env-file, restart on failure, and a stop timeout above the
# ~5 s EmDash needs to flush open co-editing rooms on SIGTERM
# (docs: give the process more than 5 seconds to stop). First
# request runs pending migrations and seeds a fresh database, so
# the first start can take a little longer than a warm restart.
msg_info "Creating Systemd Service"
cat >/etc/systemd/system/emdash.service <<'EOF'
[Unit]
Description=EmDash CMS (Astro + Node.js)
After=network.target

[Service]
Type=simple
User=emdash
Group=emdash
WorkingDirectory=/opt/emdash/site
EnvironmentFile=/opt/emdash/site/.env
Environment=HOST=0.0.0.0
Environment=PORT=4321
ExecStart=/usr/bin/node --env-file=/opt/emdash/site/.env ./dist/server/entry.mjs
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=/opt/emdash/site/data

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Starting EmDash Service"
$STD systemctl enable --now emdash
msg_ok "Started EmDash Service"

# Bounded readiness probe: EmDash serves GET /_emdash/api/health
# (HTTP 200 with product name and version) once the Node server is
# up. First request also applies migrations and seeds the database,
# hence the generous window; each probe carries its own timeout.
msg_info "Waiting for EmDash to start"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --max-time 3 "http://127.0.0.1:${EMDASH_PORT}/_emdash/api/health" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "EmDash did not become ready (check: journalctl -u emdash -n 50)"
  exit 1
fi

# Version marker: written only after the verified start above, so
# the /usr/bin/update path never mistakes a failed install for a
# working one. It lives in /opt/emdash (outside the site tree).
install -d -m 0755 "$EMDASH_MARKER_DIR"
printf '%s\n' "${EMDASH_VERSION}" >"${EMDASH_MARKER_DIR}/VERSION"
chmod 0644 "${EMDASH_MARKER_DIR}/VERSION"
msg_ok "EmDash is ready"

motd_ssh
customize
cleanup_lxc

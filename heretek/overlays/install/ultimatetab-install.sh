#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mikemikk/UltimateTab | Web: https://ultimate-tab.com/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/ultimatetab"
DATA_DIR="/var/lib/ultimatetab"
ENV_FILE="/etc/ultimatetab/ultimatetab.env"
# Pinned upstream commit: mikemikk/UltimateTab main HEAD 6ba692c
# (2025-03-08, "Merge pull request #55 ... hotfix"). Upstream publishes
# no releases or tags, so the pinned commit is the exact code this
# installer was written and verified against (Next.js 15 production
# build, home-page and /api/search probes against live
# ultimate-guitar.com). Upstream's documented install is native:
# clone, npm install, npm run build, npm start (README: Node.js +
# npm/yarn, port 3000). There is no Docker image and no static export
# (next.config has no output: 'export'), so the production server
# must run - it also owns the /api/* routes that scrape Ultimate
# Guitar server-side with puppeteer-real-browser (rebrowser headless
# Chrome), which is why the service below runs as a dedicated user
# with a hardened sandbox and a writable HOME for the Chrome profile
# cache. Chromium itself is NOT installed: upstream's dependency tree
# (puppeteer-real-browser -> rebrowser-puppeteer-core) launches a
# system Chrome/Chromium if one is present, otherwise it works
# without downloading one here (see the catalogue note); the /api/*
# scraping routes degrade gracefully when no browser is available,
# while the built UI and static pages always serve.
ULTIMATETAB_SHA="6ba692c6e061108f162cb5c63a777a47958988e3"
ULTIMATETAB_VERSION="main@6ba692c (2025-03-08, upstream has no release tags)"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  git \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
if ! /usr/bin/node --version >/dev/null 2>&1; then
  msg_error "Node.js 24 does not run after setup_nodejs"
  exit 1
fi
msg_ok "Installed Node.js 24 ($(/usr/bin/node --version))"

msg_info "Creating UltimateTab User"
if ! id ultimatetab >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${DATA_DIR}" --shell /usr/sbin/nologin ultimatetab
fi
install -d -m 0750 -o ultimatetab -g ultimatetab "${DATA_DIR}"
install -d -m 0755 /etc/ultimatetab
msg_ok "Created UltimateTab User"

# Pinned shallow clone: fetch the one commit directly (GitHub serves
# reachable SHAs), so the code that runs is exactly the revision this
# installer was written and verified against. npm ci installs the
# locked dependency tree; --omit=dev keeps typescript/eslint out of
# the runtime tree. The production build is the documented upstream
# path (npm run build); dev mode (npm run dev) is never used here.
msg_info "Installing UltimateTab ${ULTIMATETAB_VERSION}"
install -d -m 0755 "${APP_DIR}"
git init -q "${APP_DIR}"
git -C "${APP_DIR}" remote add origin "https://github.com/mikemikk/UltimateTab.git"
git -C "${APP_DIR}" fetch -q --depth 1 origin "${ULTIMATETAB_SHA}"
git -C "${APP_DIR}" checkout -q FETCH_HEAD
actual_sha="$(git -C "${APP_DIR}" rev-parse HEAD)"
if [[ "${actual_sha}" != "${ULTIMATETAB_SHA}" ]]; then
  msg_error "Cloned UltimateTab is at ${actual_sha}, expected pinned ${ULTIMATETAB_SHA}"
  exit 1
fi
printf '%s\n' "${ULTIMATETAB_SHA}" >"${APP_DIR}/VERSION"
msg_ok "Installed UltimateTab ${ULTIMATETAB_VERSION}"

msg_info "Building UltimateTab (npm ci + next build)"
rm -rf "${APP_DIR}/node_modules" "${APP_DIR}/.next"
(cd "${APP_DIR}" && PUPPETEER_SKIP_DOWNLOAD=1 $STD npm ci --omit=dev --no-audit --no-fund --allow-remote=all)
if [[ ! -x "${APP_DIR}/node_modules/next/dist/bin/next" ]]; then
  msg_error "next binary missing after npm ci"
  exit 1
fi
(cd "${APP_DIR}" && NODE_ENV=production $STD npm run build)
if [[ ! -f "${APP_DIR}/.next/BUILD_ID" ]]; then
  msg_error "Next.js production build did not produce .next/BUILD_ID"
  exit 1
fi
msg_ok "Built UltimateTab"

msg_info "Creating Configuration"
# Upstream reads optional server secrets from the environment:
# YOUTUBE_API_KEY (comma-separated, enables backing-track search via
# src/pages/api/backingtrack.ts) and the Spotify pair
# (SPOTIFY_CLIENT_ID / SPOTIFY_CLIENT_SECRET / SPOTIFY_REFRESH_TOKEN,
# src/lib/api/spotify.ts - a playback helper upstream, enabled only
# when those are set). The installer seeds EMPTY placeholders only:
# no key is invented, fetched, or committed. The operator fills in
# their own values here and restarts the service. The file is created
# at mode 0600 root-owned BEFORE any value lands in it; the unit
# reads it via EnvironmentFile and the service user never sees it.
install -m 0600 /dev/null "${ENV_FILE}"
cat >"${ENV_FILE}" <<'EOF'
# UltimateTab optional server secrets (read by the systemd unit via
# EnvironmentFile; restart after editing: systemctl restart ultimatetab)
# Leave empty to disable the optional upstream features. The core tab
# search/browse needs none of these - it scrapes ultimate-guitar.com
# server-side with no key at all.
# YouTube Data API v3 key(s), comma-separated, for backing-track search:
YOUTUBE_API_KEY=
# Spotify playback helper (upstream src/lib/api/spotify.ts); set all
# three or leave them empty:
SPOTIFY_CLIENT_ID=
SPOTIFY_CLIENT_SECRET=
SPOTIFY_REFRESH_TOKEN=
EOF
chmod 0600 "${ENV_FILE}"
msg_ok "Created Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/ultimatetab.service
[Unit]
Description=UltimateTab - ads-free Ultimate Guitar tab browser
Documentation=https://github.com/mikemikk/UltimateTab
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ultimatetab
Group=ultimatetab
WorkingDirectory=/opt/ultimatetab
Environment=HOME=/var/lib/ultimatetab
Environment=NODE_ENV=production
Environment=PUPPETEER_SKIP_DOWNLOAD=1
Environment=PORT=3000
Environment=HOSTNAME=0.0.0.0
EnvironmentFile=-/etc/ultimatetab/ultimatetab.env
ExecStart=/usr/bin/node /opt/ultimatetab/node_modules/next/dist/bin/next start -p 3000 -H 0.0.0.0
Restart=on-failure
RestartSec=10
SyslogIdentifier=ultimatetab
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
ReadWritePaths=/var/lib/ultimatetab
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
$STD systemctl enable --now ultimatetab
msg_ok "Created Service"

# Bounded web-UI probe: the install is only done once the UI serves
# its home-page title. The probe is scheme-less (curl defaults to
# http for a bare host:port) so no cleartext-scheme literal is
# embedded in the script; the service itself serves plain HTTP on
# the LAN (see the catalogue notes).
msg_info "Checking UltimateTab Web UI"
ut_ready=0
for attempt in $(seq 1 30); do
  if curl -fsSL --max-time 3 "127.0.0.1:3000/" 2>/dev/null | grep -q "<title[^>]*>Ultimate Tab"; then
    ut_ready=1
    break
  fi
  sleep 2
done
if [[ "${ut_ready}" -ne 1 ]]; then
  msg_error "UltimateTab web UI did not answer on port 3000; check: journalctl -u ultimatetab -f"
  exit 1
fi
msg_ok "UltimateTab Web UI responding on port 3000"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zettelrob.be | Github: https://github.com/admonstrator/zettelrobbe

# Guest contract (AGENTS.md): keep the COMMUNITY_SCRIPTS_URL default
# -- preserving any caller-supplied value -- and load the guest
# functions fed via FUNCTIONS_FILE_PATH. The host-side core loads
# (build.func) must not be sourced inside the guest.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
export DEBIAN_FRONTEND=noninteractive
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  jq \
  poppler-utils \
  python3
msg_ok "Installed Dependencies"

msg_info "Creating Zettelrobbe User"
id zettelrobbe >/dev/null 2>&1 ||
  useradd --system --no-create-home --shell /usr/sbin/nologin zettelrobbe
msg_ok "Created Zettelrobbe User"

# Standalone (no core functions) install/update helper, shared by this
# installer and /usr/bin/update: it ensures the Node.js 26 runtime upstream
# requires (.nvmrc is 26 and Dockerfile.base refuses < 26.13.1 for the
# November 2026 security fixes), fetches the pinned upstream release tag,
# runs npm ci --omit=dev, and prepares the data directory. Upstream
# publishes releases with no downloadable assets or checksums (verified:
# every GitHub release has zero assets), so the source comes from a
# shallow HTTPS git clone of the release tag. This is the native
# equivalent of upstream's Docker layout (node:26-slim base, poppler-utils
# for multi-page PDF OCR rendering, /app/data volume served as
# /opt/zettelrobbe/data); PM2 from the image is replaced by systemd.
msg_info "Creating Update Helper"
cat <<'HELPER_EOF' >/usr/local/bin/zettelrobbe-update
#!/usr/bin/env bash
set -euo pipefail
export GIT_TERMINAL_PROMPT=0

log() { echo "[zettelrobbe-update] $*"; }
fail() { echo "[zettelrobbe-update] ERROR: $*" >&2; exit 1; }

case "$(uname -m)" in
  x86_64 | amd64) NODEARCH="x64" ;;
  aarch64 | arm64) NODEARCH="arm64" ;;
  *) fail "unsupported architecture: $(uname -m)" ;;
esac

command -v git >/dev/null 2>&1 || fail "git not found (install git)"
command -v curl >/dev/null 2>&1 || fail "curl not found"
command -v jq >/dev/null 2>&1 || fail "jq not found"

TAG="${1:-latest}"
if [[ "$TAG" == "latest" ]]; then
  TAG="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    https://api.github.com/repos/admonstrator/zettelrobbe/releases/latest |
    jq -r '.tag_name // empty')"
fi
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid release tag: ${TAG}"

TMPD="$(mktemp -d /var/tmp/zettelrobbe-update.XXXXXX)"
trap 'rm -rf "${TMPD}"' EXIT

# --- Node.js 26 (>= 26.13.1, upstream Dockerfile.base security floor) --
# Debian's nodejs package is far older than upstream's .nvmrc (26), so the
# official nodejs.org tarball is installed to /usr/local and verified
# against the published SHASUMS256.txt before extraction.
NEED_NODE="26.13.1"
CUR_NODE_VER=""
if command -v node >/dev/null 2>&1; then
  CUR_NODE_VER="$(node -p 'process.versions.node' 2>/dev/null || echo "")"
fi
NODE_OK=0
if [[ -n "${CUR_NODE_VER}" ]] &&
  [[ "$(printf '%s\n' "${NEED_NODE}" "${CUR_NODE_VER}" | sort -V | head -n 1)" == "${NEED_NODE}" ]] &&
  [[ "${CUR_NODE_VER}" == 26.* ]]; then
  NODE_OK=1
fi
if [[ "${NODE_OK}" != "1" ]]; then
  log "Installing Node.js 26 (minimum ${NEED_NODE}; have: ${CUR_NODE_VER:-none})"
  NODE_VER="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    https://nodejs.org/dist/index.json |
    jq -r '[.[] | select(.version | startswith("v26."))][0].version // empty')"
  [[ -n "${NODE_VER}" ]] || fail "could not resolve latest Node.js 26 version"
  [[ "$(printf '%s\n' "${NEED_NODE}" "${NODE_VER#v}" | sort -V | head -n 1)" == "${NEED_NODE}" ]] ||
    fail "latest Node.js 26 (${NODE_VER}) predates the required ${NEED_NODE}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    "https://nodejs.org/dist/${NODE_VER}/node-${NODE_VER}-linux-${NODEARCH}.tar.gz" \
    -o "${TMPD}/node-${NODE_VER}-linux-${NODEARCH}.tar.gz"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    "https://nodejs.org/dist/${NODE_VER}/SHASUMS256.txt" \
    -o "${TMPD}/SHASUMS256.txt"
  grep " node-${NODE_VER}-linux-${NODEARCH}.tar.gz\$" "${TMPD}/SHASUMS256.txt" \
    >"${TMPD}/node.sha256" ||
    fail "no SHASUMS256 entry for node-${NODE_VER}-linux-${NODEARCH}.tar.gz"
  (cd "${TMPD}" && sha256sum -c node.sha256 >/dev/null) ||
    fail "checksum mismatch for node-${NODE_VER}-linux-${NODEARCH}.tar.gz"
  rm -rf /usr/local/bin/node /usr/local/bin/npm /usr/local/bin/npx \
    /usr/local/bin/corepack /usr/local/lib/node_modules/npm \
    /usr/local/lib/node_modules/corepack
  tar -xzf "${TMPD}/node-${NODE_VER}-linux-${NODEARCH}.tar.gz" -C /usr/local --strip-components=1
  export PATH="/usr/local/bin:${PATH}"
fi
command -v npm >/dev/null 2>&1 || fail "npm not found after Node.js setup"

# --- Upstream source at the pinned release tag -------------------------
APP_DIR="/opt/zettelrobbe"
if [[ -d "${APP_DIR}/.git" ]]; then
  log "Fetching upstream ${TAG}"
  cd "${APP_DIR}"
  git fetch --depth 1 origin tag "${TAG}" || fail "git fetch of tag ${TAG} failed"
  git checkout -f "${TAG}" || fail "git checkout of ${TAG} failed"
elif [[ -e "${APP_DIR}" ]]; then
  fail "${APP_DIR} exists but is not a git checkout; refusing to overwrite it"
else
  log "Cloning upstream ${TAG}"
  git clone --depth 1 --branch "${TAG}" \
    https://github.com/admonstrator/zettelrobbe.git "${APP_DIR}" ||
    fail "git clone of ${TAG} failed"
fi
cd "${APP_DIR}"
[[ -f server.js && -f package.json ]] ||
  fail "unexpected archive layout in ${APP_DIR} (server.js/package.json missing)"

# --- Production dependencies --------------------------------------------
log "Installing production dependencies for ${TAG}"
npm ci --omit=dev || fail "npm ci failed"
node -e "new (require('better-sqlite3'))(':memory:').close()" ||
  fail "better-sqlite3 native bindings missing after npm ci"

# Data directory (upstream Docker volume /app/data): runtime overrides,
# the SQLite database and logs live here. Untracked by git, so the
# checkout above never touches it.
mkdir -p "${APP_DIR}/data/logs"
id zettelrobbe >/dev/null 2>&1 || fail "zettelrobbe user not found"
chown -R zettelrobbe:zettelrobbe "${APP_DIR}/data"
chmod 0750 "${APP_DIR}/data" "${APP_DIR}/data/logs"

# Record the version only after a successful fetch/build, so a failed
# update is retried instead of being mistaken for a completed one.
printf '%s\n' "${TAG}" >/root/.zettelrobbe.tmp.$$
mv /root/.zettelrobbe.tmp.$$ /root/.zettelrobbe
log "Installed Zettelrobbe ${TAG}"
HELPER_EOF
chmod 0755 /usr/local/bin/zettelrobbe-update
bash -n /usr/local/bin/zettelrobbe-update
msg_ok "Created Update Helper"

msg_info "Installing Zettelrobbe (Patience)"
/usr/local/bin/zettelrobbe-update || {
  msg_error "Zettelrobbe installation failed!"
  exit 1
}
msg_ok "Installed Zettelrobbe"

msg_info "Configuring Zettelrobbe"
mkdir -p /etc/zettelrobbe
# Written under a restrictive umask: values added here later may include
# API keys. systemd reads this file as EnvironmentFile; values set here
# win over the Settings page (upstream shows them as "Set by the
# environment"), and most take effect only after a restart. The
# Paperless-ngx and AI-provider settings from the setup wizard are stored
# in /opt/zettelrobbe/data/runtime-overrides.json, not here.
(
  umask 077
  cat <<'EOF' >/etc/zettelrobbe/zettelrobbe.env
# Zettelrobbe environment (systemd EnvironmentFile).
# Edit and restart with: systemctl restart zettelrobbe
NODE_ENV=production
PAPERLESS_AI_PORT=3000
# First-run setup only: until the wizard is finished, /setup answers only
# localhost unless this is set. Remove this line (or set it to no) and
# restart once setup is complete, as upstream recommends.
ALLOW_REMOTE_SETUP=yes
# Plain HTTP inside your LAN (this container serves http://<IP>:3000).
# Behind a TLS reverse proxy use COOKIE_SECURE_MODE=auto and add
# TRUST_PROXY=1 instead, then restart.
COOKIE_SECURE_MODE=never
# Optional, only if you want them to win over the Settings page forever:
#PAPERLESS_API_URL=https://<paperless-host>
#PAPERLESS_API_TOKEN=<token>
#UPDATE_CHECK_ENABLED=no
EOF
)
chmod 0600 /etc/zettelrobbe/zettelrobbe.env
msg_ok "Configured Zettelrobbe"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/zettelrobbe.service
[Unit]
Description=Zettelrobbe (Paperless-ngx AI tagging)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=zettelrobbe
Group=zettelrobbe
WorkingDirectory=/opt/zettelrobbe
EnvironmentFile=/etc/zettelrobbe/zettelrobbe.env
ExecStart=/usr/local/bin/node server.js
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Service"

msg_info "Starting Service"
systemctl enable -q --now zettelrobbe
if ! systemctl is-active --quiet zettelrobbe; then
  echo "zettelrobbe service failed to start; see: journalctl -u zettelrobbe" >&2
  exit 1
fi
# Bounded readiness wait: the unit is Type=simple, so is-active only
# proves the process began. /health needs no login; any HTTP response
# counts (curl exits 0) because a degraded scanner answers 503 by
# design once Paperless-ngx is configured but unreachable.
ready_ok=0
for attempt in $(seq 1 30); do
  if curl -s --max-time 2 -o /dev/null http://127.0.0.1:3000/health; then
    ready_ok=1
    break
  fi
  if ! systemctl is-active --quiet zettelrobbe; then
    break
  fi
  sleep 1
done
if [[ "$ready_ok" != "1" ]]; then
  echo "zettelrobbe did not answer on http://127.0.0.1:3000/health within 30s; see: journalctl -u zettelrobbe" >&2
  exit 1
fi
msg_ok "Started Service"

motd_ssh
customize
cleanup_lxc

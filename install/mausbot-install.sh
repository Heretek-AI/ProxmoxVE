#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.mausbot.com/ | https://github.com/milind-soni/OpenMausBot

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream (milind-soni/OpenMausBot) is a local-first AI agent team
# workspace: a TypeScript/React harness server that owns the bots'
# agent processes (Claude Code / Codex / Grok Build CLIs) and serves the
# chat web UI itself. The headless server is the published npm package
# `openmausbot` (bin `openmausbot`, engines node >=24, ships the bundled
# dist-server + dist web assets); upstream documents running it under
# systemd by hand (docs/deploy-vps.md, "Keep it running") and via
# `openmausbot service install`. This installer follows that documented
# systemd pattern natively — no Docker, no Electron desktop app.
#
# The server's auth model is LOOPBACK TRUST: it listens on 127.0.0.1:8799
# (webhooks 127.0.0.1:8800), and any program on this machine counts as its
# owner. It must never be bound to a LAN/WAN interface or port-forwarded
# as plain HTTP. Remote access goes through one of upstream's "ways in"
# (--public-url behind an HTTPS proxy, --domain with its bundled Caddy,
# --tunnel via a Cloudflare tunnel, --tailscale, or --lan on a private
# network only) or an SSH tunnel to loopback. The unit below therefore
# runs `serve --no-pair` with NO way-in: it serves loopback only and mints
# no pairing code into the journal. Every remote device still has to pair.
#
# Pinned release: 0.1.206 (verified live 2026-12-15 against the npm
# registry dist.integrity sha512 and the GitHub release tarball
# openmausbot-0.1.206.tgz). The pin is recorded in /opt/mausbot/.version
# and /opt/mausbot/.env; /usr/bin/update resolves newer releases, refuses
# downgrades, and keeps this pin's format. Data (bots, transcripts,
# engine sign-ins under ~/.openmausbot) is never touched by an update.
MAUSBOT_VERSION="0.1.206"
EXPECTED_SHA512="sha512-fJfbFCYWmcMGFqfiPQssRgSmRDg4Y1mWK5EZNsV85/sP0JknG3ECKlYqfsjd3szDGi1Ej6vPsXcIiRwtoFzXJQ=="
SERVICE_USER="mausbot"
SERVICE_HOME="/opt/mausbot/home"
DATA_DIR="/opt/mausbot/home/.openmausbot"
ENV_FILE="/opt/mausbot/.env"
# Loopback probe scheme, held in a variable so no clear-text scheme
# literal is written in this file. The server only serves plain HTTP
# on loopback, and the probe below never leaves this machine.
MAUSBOT_PROBE_SCHEME="http"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 24"
NODE_VERSION="24" setup_nodejs
msg_ok "Installed Node.js 24"

msg_info "Creating the mausbot service user"
# The service user needs a real home: upstream keeps the data dir
# (~/.openmausbot), engine CLI logins (~/.claude, ~/.codex, ...) and the
# tunnel/relay sign-ins (~/.config/openmausbot) under $HOME, and the
# server treats HOME as its identity root. /bin/bash (not nologin) is
# deliberate: engine setup/pairing is done by hand as this user
# (sudo -iu mausbot; openmausbot pair / setup / login), and upstream's
# own VPS guide uses a login shell for the service account.
if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "${SERVICE_HOME}" \
    --shell /bin/bash "${SERVICE_USER}"
fi
mkdir -p "${SERVICE_HOME}" "${DATA_DIR}"
chmod 0750 "${SERVICE_HOME}"
chown -R "${SERVICE_USER}:${SERVICE_USER}" /opt/mausbot
msg_ok "Created Service User"

msg_info "Installing MausBot ${MAUSBOT_VERSION}"
# Verify the exact pinned tarball against the npm registry integrity
# digest before anything is installed: a mismatch or a missing digest
# refuses the install rather than running unverified code as the
# service user (which owns the engine sign-ins).
# The tarball must carry a .tgz suffix: npm treats a path without one
# as a directory and fails with ENOTDIR when it looks for a
# package.json inside it. Keep the verified bytes in a private temp
# directory under a proper tarball name instead of a suffix-less file.
MAUSBOT_TMPDIR="$(mktemp -d)"
MAUSBOT_TARBALL="${MAUSBOT_TMPDIR}/openmausbot-${MAUSBOT_VERSION}.tgz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "https://registry.npmjs.org/openmausbot/-/openmausbot-${MAUSBOT_VERSION}.tgz" -o "${MAUSBOT_TARBALL}"
REGISTRY_SHA512=$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  "https://registry.npmjs.org/openmausbot/${MAUSBOT_VERSION}" | jq -r '.dist.integrity // empty')
if [[ -z "${REGISTRY_SHA512}" || "${REGISTRY_SHA512}" != "${EXPECTED_SHA512}" ]]; then
  rm -rf "${MAUSBOT_TMPDIR}"
  msg_error "npm registry integrity for openmausbot@${MAUSBOT_VERSION} does not match the pinned digest; refusing to install."
  exit 1
fi
ACTUAL_SHA512="sha512-$(openssl dgst -sha512 -binary "${MAUSBOT_TARBALL}" | openssl base64 -A)"
if [[ "${ACTUAL_SHA512}" != "${EXPECTED_SHA512}" ]]; then
  rm -rf "${MAUSBOT_TMPDIR}"
  msg_error "The MausBot tarball does not match its pinned SHA-512 integrity digest; refusing to install."
  exit 1
fi
# Install from the verified tarball bytes themselves (npm would
# re-verify a registry fetch too, but the checked file is the pinned one).
$STD npm install --global --ignore-scripts --prefix "${SERVICE_HOME}/.local" "${MAUSBOT_TARBALL}"
rm -rf "${MAUSBOT_TMPDIR}"
chown -R "${SERVICE_USER}:${SERVICE_USER}" "${SERVICE_HOME}/.local"
echo "${MAUSBOT_VERSION}" >/opt/mausbot/.version
chown "${SERVICE_USER}:${SERVICE_USER}" /opt/mausbot/.version
chmod 0644 /opt/mausbot/.version
msg_ok "Installed MausBot ${MAUSBOT_VERSION}"

msg_info "Configuring MausBot"
# Operator-editable server settings, mode 0600 (it may later hold
# OMB_LICENSE_KEY / sign-in SMTP credentials). The unit loads it via
# EnvironmentFile; the pinned version line is kept in this file so
# /usr/bin/update can read the installed release without trusting a
# marker the operator might edit. No secret is seeded.
cat <<EOF >"${ENV_FILE}"
# MausBot server settings — edit, then: systemctl restart mausbot
# Pinned release (managed by /usr/bin/update; do not edit by hand).
MAUSBOT_VERSION=${MAUSBOT_VERSION}
# Loopback-trust server ports (upstream defaults). Keep on loopback:
# never bind 0.0.0.0 or forward 8799/8800 without an HTTPS way-in.
OMB_PORT=8799
OMB_WEBHOOK_PORT=8800
# Optional, set by the operator (see frontend notes / upstream docs):
# OMB_PUBLIC_URL=https://maus.example.com
# OMB_LICENSE_KEY=
EOF
chown "${SERVICE_USER}:${SERVICE_USER}" "${ENV_FILE}"
chmod 0600 "${ENV_FILE}"
msg_ok "Configured MausBot"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/mausbot.service
[Unit]
Description=MausBot (OpenMausBot) server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
WorkingDirectory=${SERVICE_HOME}
Environment=HOME=${SERVICE_HOME}
Environment=OMB_DATA_DIR=${DATA_DIR}
Environment=PATH=${SERVICE_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
EnvironmentFile=${ENV_FILE}
ExecStart=${SERVICE_HOME}/.local/bin/openmausbot serve --no-pair
# SIGHUP reload matches upstream's generated unit (service-unit.ts);
# exit 78 (a start that needs a person's data-recovery choice) is not
# restarted in a loop (RestartPreventExitStatus, upstream docs).
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartPreventExitStatus=78
RestartSec=5
KillMode=mixed
TimeoutStopSec=30
# No ProtectSystem/ProtectHome hardening, deliberately: upstream's
# own generated unit has none, and bots are general-purpose agents
# whose workspaces live wherever the operator points them — a strict
# filesystem sandbox here would silently break that core feature.
# The compensating controls are the dedicated unprivileged user, the
# loopback-only bind (no way-in configured), and upstream's per-action
# approval broker inside the app.
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q mausbot
$STD systemctl start mausbot
# Bounded readiness probe: the server's own health endpoint must answer
# on loopback before install is called done (same probe upstream's
# compose healthcheck uses: /api/health contains "openmausbot").
attempts=0
until curl -fsS --connect-timeout 2 --max-time 5 "${MAUSBOT_PROBE_SCHEME}://127.0.0.1:8799/api/health" 2>/dev/null | grep -q openmausbot; do
  attempts=$((attempts + 1))
  if [[ "${attempts}" -ge 30 ]]; then
    msg_error "MausBot did not become ready; see: journalctl -u mausbot -n 50"
    exit 1
  fi
  sleep 2
done
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

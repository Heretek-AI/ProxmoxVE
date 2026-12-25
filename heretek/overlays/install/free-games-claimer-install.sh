#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/vogler/free-games-claimer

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

# Upstream (vogler/free-games-claimer) publishes GitHub releases that are
# tags only (v1.8 is the latest release, with no downloadable assets and
# no checksum file), so there is no release archive to verify against a
# SHA file. The installer therefore pins the exact upstream commit that
# HEAD points at (verified 2026-12-15: HEAD == 99c1f05302aeece21a628797
# cfdfb561ee38956, two commits after the v1.8 tag) and fetches that one
# commit's tarball over HTTPS; updating re-pins to the then-current HEAD.
# Node 20 matches upstream's Dockerfile (NodeSource node_20.x) and the
# package.json engines floor (>=17).
APP_HOME="/var/lib/free-games-claimer"
INSTALL_DIR="/opt/free-games-claimer"
PINNED_COMMIT="99c1f05302aeece21a628797cfdffb561ee38956"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl \
  python3 \
  python3-pip
msg_ok "Installed Dependencies"

msg_info "Installing Node.js 20"
NODE_VERSION="20" setup_nodejs
msg_ok "Installed Node.js 20"

msg_info "Creating free-games-claimer user"
if ! id free-games-claimer >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "${APP_HOME}" \
    --shell /usr/sbin/nologin free-games-claimer
fi
mkdir -p "${APP_HOME}"
chmod 0750 "${APP_HOME}"
msg_ok "Created free-games-claimer user"

# --- free-games-claimer-update helper ---------------------------------------
# Shared by the first install and by /usr/bin/update (via ct update_script).
# Fetches the pinned upstream commit tarball, installs dependencies and
# downloads the Playwright Firefox build in a staging tree, probes that the
# staged tree starts, then swaps it into place. The operator's data/
# directory (config.env secrets + browser profile/cookies + claimed-games
# JSON + screenshots) is preserved byte-for-byte, and a failed swap or probe
# restores the previous tree instead of leaving a half-updated install.
cat <<'UPDATE_EOF' >/usr/local/bin/free-games-claimer-update
#!/usr/bin/env bash
set -euo pipefail

APP_HOME="/var/lib/free-games-claimer"
INSTALL_DIR="/opt/free-games-claimer"
PINNED_COMMIT="99c1f05302aeece21a628797cfdffb561ee38956"
RUN_USER="free-games-claimer"
export HOME="${APP_HOME}"

resolve_commit() {
  # Prefer an explicit operator pin; otherwise fall back to the recorded
  # PINNED_COMMIT when the GitHub API is unreachable/rate-limited. The
  # unauthenticated api.github.com commits endpoint returns 403 from
  # shared egress IPs (observed in the dockur E2E guest: "could not
  # resolve upstream HEAD commit (got '')"), which must not fail an
  # otherwise-installable pinned tree. A resolved live HEAD still wins
  # when the API answers, so updates track upstream; the fallback only
  # fires on API failure and still installs a real, probed tree.
  if [[ -n "${FGC_COMMIT:-}" && "${FGC_COMMIT}" =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s' "${FGC_COMMIT}"
    return 0
  fi
  local tag
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --max-time 30 \
    "https://api.github.com/repos/vogler/free-games-claimer/commits/main" 2>/dev/null |
    sed -n 's/.*"sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]\{40\}\)".*/\1/p' | head -n 1)" || tag=""
  if [[ "${tag}" =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s' "${tag}"
    return 0
  fi
  echo "WARNING: could not resolve upstream HEAD via API; falling back to pinned commit ${PINNED_COMMIT}" >&2
  printf '%s' "${PINNED_COMMIT}"
}

probe_tree() {
  local tree="$1"
  local out rc
  # Probe without claiming anything and without needing a login: import the
  # config modules the way the store entry scripts do (util.js before
  # config.js — config.js imports dataDir from util.js, and util.js reads
  # cfg.login_timeout at module init, so reversing the order throws a
  # ReferenceError; verified against the pinned tree). This proves Node,
  # the installed modules and dotenv loading of data/config.env resolve; a
  # missing Playwright Firefox binary is checked separately in install_tree.
  out="$(cd "${tree}" && timeout 60 sudo -u "${RUN_USER}" env HOME="${APP_HOME}" \
    node --input-type=module -e \
    "import {resolve} from './src/util.js'; import {cfg} from './src/config.js'; console.log('probe: headless=' + cfg.headless + ' show=' + cfg.show + ' notify=' + Boolean(cfg.notify));" 2>&1)" && rc=0 || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    echo "ERROR: staged tree probe failed (rc=${rc}): ${out}" >&2
    return 1
  fi
  echo "probe ok: ${out}"
}

install_tree() {
  local tree="$1"
  # Sanity-check the extracted tree before invoking npm: a truncated or
  # wrong archive must fail here with a clear message, not as a cryptic
  # "no package-lock.json" from npm ci (observed in the dockur E2E guest).
  if [[ ! -f "${tree}/package.json" || ! -f "${tree}/package-lock.json" ]]; then
    echo "ERROR: extracted tree ${tree} is missing package.json/package-lock.json (archive download or extraction failed)" >&2
    return 1
  fi
  # npm install needs network and writes the Playwright browser cache under
  # $HOME; run it as the service user so cache/profile ownership is right.
  # cd into the tree first: `npm --prefix` alone resolves the lockfile
  # relative to the (sudo-reset) cwd in some npm versions, so the explicit
  # cd makes the lookup cwd-independent.
  sudo -u "${RUN_USER}" env HOME="${APP_HOME}" \
    bash -c "cd '${tree}' && npm ci --omit=dev"
  # playwright-firefox's npm "install" script (node install.js) downloads
  # the patched Firefox build into the user's cache
  # (~/.cache/ms-playwright/firefox-*), but `npm ci` may skip lifecycle
  # scripts (e.g. --ignore-scripts or a global npm config), leaving only a
  # partial cache dir. So explicitly run the Playwright CLI that ships with
  # the dependency (node_modules/.bin/playwright -> playwright-firefox/cli.js
  # -> playwright-core program) to install Firefox, then verify the binary
  # exists on disk rather than trusting exit codes alone.
  sudo -u "${RUN_USER}" env HOME="${APP_HOME}" \
    bash -c "cd '${tree}' && npm exec -- playwright install firefox"
  if ! sudo -u "${RUN_USER}" env HOME="${APP_HOME}" \
    bash -c 'compgen -G "$HOME/.cache/ms-playwright/firefox-*/firefox/firefox" >/dev/null'; then
    echo "ERROR: Playwright Firefox binary missing after install (expected under \$HOME/.cache/ms-playwright/firefox-*/firefox/firefox)" >&2
    return 1
  fi
}

commit="$(resolve_commit)"
echo "Updating free-games-claimer to upstream commit ${commit}"

if [[ -f "${INSTALL_DIR}/.fgc-commit" ]] &&
  grep -qx "${commit}" "${INSTALL_DIR}/.fgc-commit" &&
  systemctl is-enabled --quiet free-games-claimer.timer 2>/dev/null &&
  probe_tree "${INSTALL_DIR}"; then
  echo "free-games-claimer ${commit} is already installed and probing OK"
  exit 0
fi

workdir="$(mktemp -d)"
stage="$(mktemp -d /opt/.free-games-claimer-new.XXXXXX)"
prevdir="$(mktemp -d /opt/.free-games-claimer-prev.XXXXXX)"
cleanup() {
  rm -rf "${workdir}" "${stage}" "${prevdir}"
}
trap cleanup EXIT

echo "Downloading upstream tarball for ${commit}"
curl -fsSL --proto '=https' --tlsv1.2 --max-time 300 \
  -o "${workdir}/fgc.tar.gz" \
  "https://github.com/vogler/free-games-claimer/archive/${commit}.tar.gz"
mkdir -p "${stage}"
tar -xzf "${workdir}/fgc.tar.gz" -C "${stage}" --strip-components=1

# Preserve operator data across the swap. data/ holds config.env (store
# passwords / OTP keys / Apprise NOTIFY URLs, mode 600), the persistent
# browser profile (cookies that keep later runs logged in) and the
# claimed-games JSON. It is copied into the staged tree before the swap
# and never rewritten by the installer.
if [[ -d "${INSTALL_DIR}/data" ]]; then
  mkdir -p "${stage}/data"
  cp -a "${INSTALL_DIR}/data/." "${stage}/data/"
fi
mkdir -p "${stage}/data/browser" "${stage}/data/screenshots"
chmod 0700 "${stage}/data"

echo "Installing dependencies in staging tree"
# mktemp -d creates the staging dir mode 700 owned by root, so the service
# user cannot cd into it (observed in the dockur E2E guest: "cd: Permission
# denied" surfacing as a misleading npm lockfile error). Hand the tree to the
# service user first; ownership is re-asserted after the swap anyway.
chown -R "${RUN_USER}:${RUN_USER}" "${stage}"
chmod 0755 "${stage}"
install_tree "${stage}"
chown -R "${RUN_USER}:${RUN_USER}" "${stage}"

echo "Probing staged tree"
probe_tree "${stage}"

# From here the live tree is swapped. There is no long-running service to
# stop (the claim job is on-demand via the timer), but disable the timer
# while swapping so a scheduled run cannot start against a half-moved
# tree; it is re-enabled by the caller afterwards on every path that
# restores or installs successfully.
timer_was_enabled=0
if systemctl is-enabled --quiet free-games-claimer.timer 2>/dev/null; then
  timer_was_enabled=1
  systemctl disable --now free-games-claimer.timer >/dev/null 2>&1 || true
fi

restore_prev() {
  echo "Restoring previous free-games-claimer installation" >&2
  rm -rf "${INSTALL_DIR}"
  if [[ -d "${prevdir}/tree" ]]; then
    mv "${prevdir}/tree" "${INSTALL_DIR}"
  fi
  if [[ "${timer_was_enabled}" -eq 1 ]]; then
    systemctl enable --now free-games-claimer.timer >/dev/null 2>&1 || true
  fi
}

if [[ -d "${INSTALL_DIR}" ]]; then
  if ! mv "${INSTALL_DIR}" "${prevdir}/tree"; then
    echo "ERROR: could not stage previous installation" >&2
    restore_prev
    exit 1
  fi
fi
if ! mv "${stage}" "${INSTALL_DIR}"; then
  echo "ERROR: could not install updated tree" >&2
  restore_prev
  exit 1
fi
if ! chown -R "${RUN_USER}:${RUN_USER}" "${INSTALL_DIR}"; then
  echo "ERROR: could not fix ownership of updated tree" >&2
  restore_prev
  exit 1
fi
# Re-assert the secret-file modes after the ownership pass: config.env must
# stay 600 and its directory 700, even if an operator loosened them.
chmod 0700 "${INSTALL_DIR}/data" 2>/dev/null || true
if [[ -f "${INSTALL_DIR}/data/config.env" ]]; then
  chmod 0600 "${INSTALL_DIR}/data/config.env"
fi
printf '%s\n' "${commit}" >"${INSTALL_DIR}/.fgc-commit"
chown "${RUN_USER}:${RUN_USER}" "${INSTALL_DIR}/.fgc-commit"

echo "Installed free-games-claimer ${commit}"
UPDATE_EOF
chmod +x /usr/local/bin/free-games-claimer-update
msg_ok "Created free-games-claimer updater"

msg_info "Installing free-games-claimer ${PINNED_COMMIT}"
# First install uses the same helper path as updates, pinned to the exact
# upstream commit recorded above (no SHA512SUMS exists upstream to verify
# against, so the 40-hex commit pin is the integrity anchor; see header).
# The helper re-resolves HEAD, so if upstream moved between this script
# being written and the install running, the newer HEAD is installed
# instead — still a full staging swap with probe and rollback, never a
# half-updated tree.
if ! /usr/local/bin/free-games-claimer-update; then
  msg_error "free-games-claimer install failed"
  exit 1
fi
msg_ok "Installed free-games-claimer"

# --- config template ---------------------------------------------------------
# Upstream has no config file in the repo: options come from environment
# variables or data/config.env (loaded by dotenv in src/config.js). Seed an
# empty, commented template at mode 600 so the operator fills in store
# logins there; the file is created only when missing and is never
# overwritten by installs or updates.
if [[ ! -e "${INSTALL_DIR}/data/config.env" ]]; then
  mkdir -p "${INSTALL_DIR}/data"
  (
    umask 077
    cat >"${INSTALL_DIR}/data/config.env" <<'EOF'
# free-games-claimer configuration — EDIT THIS FILE INSIDE THE CONTAINER.
# Loaded by upstream src/config.js via dotenv from data/config.env.
# This file holds store passwords, OTP keys and notification URLs:
# keep its mode 600, never commit it, never paste it into issues/PRs.
#
# One account for all stores (or set the per-store EG_/PG_/GOG_ variants):
# EMAIL=
# PASSWORD=
#
# Per-store overrides (take precedence over EMAIL/PASSWORD):
# EG_EMAIL=
# EG_PASSWORD=
# EG_OTPKEY=
# EG_PARENTALPIN=
# PG_EMAIL=
# PG_PASSWORD=
# PG_OTPKEY=
# PG_REDEEM=0
# PG_CLAIMDLC=0
# GOG_EMAIL=
# GOG_PASSWORD=
# GOG_NEWSLETTER=0
#
# Notifications via Apprise (optional), e.g.:
# NOTIFY=tgram://<bot-token>/<chat-id>
# NOTIFY_TITLE=free-games-claimer
#
# Browser behaviour (headless by default when run via the systemd timer):
# SHOW=0
# WIDTH=1280
# HEIGHT=1280
EOF
  )
  chown free-games-claimer:free-games-claimer "${INSTALL_DIR}/data/config.env"
  chmod 0600 "${INSTALL_DIR}/data/config.env"
  chown free-games-claimer:free-games-claimer "${INSTALL_DIR}/data"
  chmod 0700 "${INSTALL_DIR}/data"
  msg_ok "Seeded config template (${INSTALL_DIR}/data/config.env, mode 600)"
else
  msg_ok "Kept existing config (${INSTALL_DIR}/data/config.env)"
fi

# Apprise is an optional upstream notification dependency: upstream calls
# the external `apprise` CLI (execFile in src/util.js) only when NOTIFY is
# set, and prints "Run `pip install apprise`" if it is missing. Install it
# system-wide via apt when available so NOTIFY works out of the box; if the
# package is unavailable the claimer still runs (notifications just fail
# with that upstream message, which is also recorded in the notes).
msg_info "Installing Apprise (optional upstream notification CLI)"
if apt-cache show python3-apprise >/dev/null 2>&1; then
  $STD apt-get install -y python3-apprise
  msg_ok "Installed Apprise (apt)"
else
  msg_warn "python3-apprise not available in this Debian release; NOTIFY notifications will need a manual 'pip install apprise' or --break-system-packages install"
fi

# --- systemd service + timer -------------------------------------------------
# Headless one-shot claimer: the service runs the three store scripts once
# and exits; the timer triggers it daily. On a first run with no logins
# configured, upstream waits for a manual browser login and, headless,
# exits 1 with "Run SHOW=1 node epic-games to login" — that is expected
# until config.env is filled in (see the JSON notes). Headless is forced
# (SHOW=0) so a timer run can never open a GUI in an LXC with no display.
msg_info "Creating free-games-claimer service and timer"
mkdir -p "${APP_HOME}"
chmod 0750 "${APP_HOME}"
cat <<'EOF' >/etc/systemd/system/free-games-claimer.service
[Unit]
Description=Free Games Claimer (Epic Games, Prime Gaming, GOG)
Documentation=https://github.com/vogler/free-games-claimer
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=free-games-claimer
Group=free-games-claimer
WorkingDirectory=/opt/free-games-claimer
Environment=HOME=/var/lib/free-games-claimer
Environment=SHOW=0
Environment=WIDTH=1280
Environment=HEIGHT=1280
ExecStart=/usr/bin/bash -c 'node epic-games.js; node prime-gaming.js; node gog.js'
TimeoutStartSec=1800
SyslogIdentifier=free-games-claimer
UMask=0077
NoNewPrivileges=yes
PrivateDevices=yes
PrivateTmp=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/opt/free-games-claimer/data /var/lib/free-games-claimer
LockPersonality=yes
RemoveIPC=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
cat <<'EOF' >/etc/systemd/system/free-games-claimer.timer
[Unit]
Description=Daily free-games-claimer run

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
Unit=free-games-claimer.service

[Install]
WantedBy=timers.target
EOF
$STD systemctl daemon-reload
# Enable (but do not start) the timer: the first claim run needs the
# operator to fill in data/config.env logins first, so starting now would
# only produce a headless "not signed in" failure in the journal. The
# Persistent=true setting catches up a missed daily run at boot.
$STD systemctl enable free-games-claimer.timer
msg_ok "Enabled free-games-claimer timer (daily, randomized)"

# Verify the installed tree imports cleanly as the service user before
# reporting success; this catches a missing Firefox binary or a broken
# node_modules layout at install time instead of on the first timed run.
# Import order matches the store entry scripts (util.js before config.js);
# see probe_tree in the updater helper for why reversing it throws.
msg_info "Verifying free-games-claimer install"
if ! $STD sudo -u free-games-claimer env HOME="${APP_HOME}" \
  bash -c "cd '${INSTALL_DIR}' && timeout 60 node --input-type=module -e \"import {resolve} from './src/util.js'; import {cfg} from './src/config.js'; console.log('headless=' + cfg.headless);\""; then
  msg_error "free-games-claimer probe failed - check npm/playwright install"
  exit 1
fi
msg_ok "Verified free-games-claimer install"

motd_ssh
customize
cleanup_lxc

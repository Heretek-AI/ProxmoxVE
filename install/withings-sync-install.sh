#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jaroslawhartman/withings-sync

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/withings-sync"
CONFIG_DIR="${APP_DIR}/config"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

msg_info "Creating withings-sync User"
id withings &>/dev/null || useradd -r -M -d "$APP_DIR" -s /usr/sbin/nologin withings
mkdir -p "$CONFIG_DIR"
chmod 0700 "$CONFIG_DIR"
chown -R withings:withings "$APP_DIR"
msg_ok "Created withings-sync User"

# Pinned upstream PyPI release. The SHA-256 is the digest of the
# withings_sync-6.1.0-py3-none-any.whl wheel published on PyPI; the
# installer verifies it before installing into the venv, and updates
# (ct/withings-sync.sh) resolve the newest wheel + digest from the
# PyPI JSON API and verify the same way before replacing the package.
WITHINGS_VERSION="6.1.0"
WITHINGS_WHEEL="withings_sync-${WITHINGS_VERSION}-py3-none-any.whl"
WITHINGS_SHA256="7751d3ac56ea64bbadbdff6f9b8f66e1de7b988864f6c9ae100482d939965035"
WITHINGS_URL="https://files.pythonhosted.org/packages/py3/w/withings-sync/${WITHINGS_WHEEL}"

msg_info "Installing withings-sync ${WITHINGS_VERSION}"
# Stage the wheel under its complete filename in a private directory:
# pip rejects a suffixless path and validates the wheel filename, and a
# bare mktemp file is root-owned 0600, unreadable by the withings user
# pip runs as. Hand the staging directory to withings after the checksum
# check (permissions stay restrictive; removed after pip).
WHEEL_DIR=$(mktemp -d)
WHEEL_TMP="${WHEEL_DIR}/${WITHINGS_WHEEL}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "$WITHINGS_URL" -o "$WHEEL_TMP"
echo "${WITHINGS_SHA256}  ${WHEEL_TMP}" | sha256sum -c --quiet - || {
  msg_error "The withings-sync wheel does not match its SHA-256"
  rm -rf "$WHEEL_DIR"
  exit 1
}
chown -R withings:withings "$WHEEL_DIR"
runuser -u withings -- env HOME="$APP_DIR" \
  python3 -m venv "${APP_DIR}/venv"
runuser -u withings -- env HOME="$APP_DIR" \
  "${APP_DIR}/venv/bin/pip" install --quiet "$WHEEL_TMP"
rm -rf "$WHEEL_DIR"
echo "$WITHINGS_VERSION" >"${APP_DIR}/VERSION"
chown withings:withings "${APP_DIR}/VERSION"
ln -sf "${APP_DIR}/venv/bin/withings-sync" /usr/local/bin/withings-sync
runuser -u withings -- env HOME="$APP_DIR" \
  "${APP_DIR}/venv/bin/withings-sync" --version
msg_ok "Installed withings-sync ${WITHINGS_VERSION}"

msg_info "Creating Credentials Template"
# No credentials are installed: the user fills these in (mode 0600) before
# the one-time interactive authorization run. Account passwords are only
# needed for the first Garmin/TrainerRoad login; afterwards upstream
# reuses the saved session tokens in the config folder.
cat <<'EOF2' >"${APP_DIR}/withings-sync.env"
# withings-sync credentials (systemd EnvironmentFile, mode 0600).
# Fill in the accounts you sync to, then run the one-time authorization.
# The CLI reads credentials from its process environment, so the env file
# must be loaded into the environment first (the systemd service does this
# via EnvironmentFile; interactively, source it as below):
#   pct exec <CTID> -- runuser -u withings -- bash -c \
#     'set -a; . /opt/withings-sync/withings-sync.env && set +a && cd /opt/withings-sync/config && exec env HOME=/opt/withings-sync /opt/withings-sync/venv/bin/withings-sync --config-folder /opt/withings-sync/config'
# (cd into the config dir first: --output <basename> writes relative to
# the cwd inherited from pct exec, which the withings user may not be
# able to write; the systemd service sets WorkingDirectory instead.)
# single-quote every value below (e.g. GARMIN_PASSWORD=''): bash expands
# $VAR inside unquoted values when this file is sourced, while systemd's
# EnvironmentFile
# loader keeps them literal, so unquoted secrets would reach the CLI
# differently on the two paths.
# If a value contains an apostrophe, single-quoting alone breaks: close
# the quote, add the apostrophe in double quotes, and reopen it, e.g.
# GARMIN_PASSWORD='pa'"'"'ss$HOME' keeps the apostrophe and the literal
# $HOME intact for both loaders.
#GARMIN_USERNAME=''
#GARMIN_PASSWORD=''
#TRAINERROAD_USERNAME=''
#TRAINERROAD_PASSWORD=''
EOF2
chmod 0600 "${APP_DIR}/withings-sync.env"
chown withings:withings "${APP_DIR}/withings-sync.env"
msg_ok "Created Credentials Template"

msg_info "Creating withings-sync Service and Timer"
cat <<'EOF2' >/etc/systemd/system/withings-sync.service
[Unit]
Description=withings-sync - sync Withings metrics to Garmin Connect / TrainerRoad
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=withings
Group=withings
Environment=HOME=/opt/withings-sync
EnvironmentFile=-/opt/withings-sync/withings-sync.env
WorkingDirectory=/opt/withings-sync/config
ExecStart=/opt/withings-sync/venv/bin/withings-sync --config-folder /opt/withings-sync/config
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/opt/withings-sync

[Install]
WantedBy=multi-user.target
EOF2
cat <<'EOF2' >/etc/systemd/system/withings-sync.timer
[Unit]
Description=Run withings-sync every 3 hours

[Timer]
OnCalendar=*-*-* 00/3:00:00
RandomizedDelaySec=10min
Persistent=true
Unit=withings-sync.service

[Install]
WantedBy=timers.target
EOF2
$STD systemctl daemon-reload
msg_ok "Created withings-sync Service and Timer"

# The timer is deliberately installed but NOT enabled: the first
# withings-sync run is interactive (Withings OAuth code pasted within
# 30 seconds, plus a possible Garmin MFA prompt), so it cannot run
# unattended from cron/systemd until the user authorizes once by hand.
# The completion message and the JSON notes document the exact steps;
# there is no daemon to fake-start here.
msg_info "Skipping timer enablement until manual authorization is done"
msg_ok "Install complete - run the one-time authorization, then: systemctl enable --now withings-sync.timer"

motd_ssh
customize
cleanup_lxc

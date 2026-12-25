#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rembo10/headphones

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/headphones"
DATA_DIR="/var/lib/headphones"
CONFIG_FILE="${DATA_DIR}/config.ini"
# Pinned upstream commit: tag v0.6.4 (2025-07-01) points at master HEAD
# 62757c0 (2025-06-01, "Merge pull request #3367 from confor/fix-deps"),
# which carries the May 2025 py3.13 support commits (vendored cgi/imghdr
# backports in lib/). Upstream has no runtime requirements.txt: every
# dependency is vendored under lib/ and Headphones.py puts lib/ first on
# sys.path, so the documented Linux install (wiki/Installation: git
# clone to /opt/headphones, then `python3 Headphones.py` on port 8181)
# needs no pip installs. The venv below only isolates the interpreter.
HEADPHONES_SHA="62757c0fcf3f679d5779c5589620b46ce550b093"
HEADPHONES_TAG="v0.6.4"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  git \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

msg_info "Creating Headphones User"
if ! id headphones >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${DATA_DIR}" --shell /usr/sbin/nologin headphones
fi
install -d -m 0750 -o headphones -g headphones "${DATA_DIR}"
msg_ok "Created Headphones User"

# Pinned shallow clone: fetch the one commit directly (GitHub serves
# reachable SHAs), so the code that runs is exactly the revision this
# installer was written and verified against.
msg_info "Installing Headphones ${HEADPHONES_TAG} (${HEADPHONES_SHA})"
install -d -m 0755 "${APP_DIR}"
git init -q "${APP_DIR}"
git -C "${APP_DIR}" remote add origin "https://github.com/rembo10/headphones.git"
git -C "${APP_DIR}" fetch -q --depth 1 origin "${HEADPHONES_SHA}"
git -C "${APP_DIR}" checkout -q FETCH_HEAD
actual_sha="$(git -C "${APP_DIR}" rev-parse HEAD)"
if [[ "${actual_sha}" != "${HEADPHONES_SHA}" ]]; then
  msg_error "Cloned Headphones is at ${actual_sha}, expected pinned ${HEADPHONES_SHA}"
  exit 1
fi
printf '%s\n' "${HEADPHONES_SHA}" >"${APP_DIR}/VERSION"
msg_ok "Installed Headphones ${HEADPHONES_TAG}"

msg_info "Creating Python Venv"
$STD python3 -m venv "${APP_DIR}/venv"
if ! "${APP_DIR}/venv/bin/python" --version >/dev/null 2>&1; then
  msg_error "Venv python does not run"
  exit 1
fi
msg_ok "Created Python Venv (${APP_DIR}/venv/bin/python)"

msg_info "Creating Configuration"
# Seeds a minimal [General] config; upstream fills in every other
# default (cache_dir/log_dir under the datadir, the full section set)
# on first start and rewrites the file on shutdown. Deliberate choices:
# bind 0.0.0.0:8181 (upstream default host is localhost, unreachable
# from the LAN), no browser launch, GitHub version checks off (this is
# a pinned install; updates go through /usr/bin/update, and the app's
# own updater could not replace the root-owned code tree anyway), the
# HTTP API off (upstream default; enable it in the UI and set an API
# key yourself if a companion app needs it).
# Create the file at mode 0600 owned by the service user BEFORE
# writing any secret: a plain redirection would create it at the
# inherited umask (0644 under the common 022) and leave it
# world-readable until a later chmod.
hp_username="admin"
hp_password="$(openssl rand -hex 16)"
if [[ -z "${hp_password}" ]]; then
  msg_error "Failed to generate Headphones web password"
  exit 1
fi
install -m 0600 -o headphones -g headphones /dev/null "${CONFIG_FILE}"
cat >"${CONFIG_FILE}" <<EOF
[General]
http_host = 0.0.0.0
http_port = 8181
launch_browser = 0
check_github = 0
check_github_on_startup = 0
api_enabled = 0
http_username = ${hp_username}
http_password = ${hp_password}
EOF
chown -R headphones:headphones "${DATA_DIR}"
chmod 0600 "${CONFIG_FILE}"
msg_ok "Created Configuration"

msg_info "Creating Credentials File"
install -m 0600 /dev/null /root/headphones-credentials
cat <<EOF >/root/headphones-credentials
Headphones Credentials
======================
Web UI URL: <container-ip>:8181
Username: ${hp_username}
Password: ${hp_password}
Config: ${CONFIG_FILE} (mode 0600, owned by the headphones service user)

Rotate it in the web UI (Settings) or by editing http_username /
http_password in the config and restarting: systemctl restart headphones
EOF
chmod 0600 /root/headphones-credentials
msg_ok "Created Credentials File"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/headphones.service
[Unit]
Description=Headphones Automatic Music Downloader
Documentation=https://github.com/rembo10/headphones/wiki/Installation
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=headphones
Group=headphones
WorkingDirectory=/opt/headphones
Environment=HOME=/var/lib/headphones
Environment=PYTHONUNBUFFERED=1
ExecStart=/opt/headphones/venv/bin/python /opt/headphones/Headphones.py --datadir /var/lib/headphones --config /var/lib/headphones/config.ini --nolaunch
Restart=on-failure
RestartSec=10
SyslogIdentifier=headphones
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
ReadWritePaths=/var/lib/headphones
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
$STD systemctl enable --now headphones
msg_ok "Created Service"

# Bounded web-UI probe with the generated credentials: the install is
# only done once the UI redirects / -> /home and serves its title.
# The root-owned code tree and read-only /opt under ProtectSystem=
# mean the app's own updater cannot replace the installation in
# place; updates go through /usr/bin/update (see ct/headphones.sh).
msg_info "Checking Headphones Web UI"
hp_ready=0
for attempt in $(seq 1 30); do
  if curl -fsSL -u "${hp_username}:${hp_password}" --max-time 3 http://127.0.0.1:8181/ 2>/dev/null | grep -q "<title>Headphones"; then
    hp_ready=1
    break
  fi
  sleep 2
done
if [[ "${hp_ready}" -ne 1 ]]; then
  msg_error "Headphones web UI did not answer on port 8181; check: journalctl -u headphones -f"
  exit 1
fi
msg_ok "Headphones Web UI responding on port 8181"

motd_ssh
customize
cleanup_lxc

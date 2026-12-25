#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/natankeddem/autopve

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/autopve"
DATA_DIR="/var/lib/autopve"
# Pinned upstream commit: main HEAD 3ba8f924 (2026-12-15). The newest
# numbered release is v2.3.1 (e7b49da, 2026-03-25); main is four
# commits ahead and those commits are only dependency/security bumps
# (including the starlette CVE-2026-48710 fix) plus the upstream move
# of its Docker image to Python 3.14. This revision was verified to
# install from requirements.txt and to serve on Debian 13 Python
# 3.13, which is what the LXC ships. Updates via /usr/bin/update
# track upstream main HEAD (see ct/autopve.sh).
AUTOPVE_SHA="3ba8f9241f51ea3b7dc8f81dda2ef8c986b9db98"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  git \
  openssh-client \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

msg_info "Creating AutoPVE User"
if ! id autopve >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${DATA_DIR}" --shell /usr/sbin/nologin autopve
fi
# Persistent state tree: answers (data/storage-general.json),
# playbooks (data/playbooks), uploaded first-boot files
# (data/files), the generated SSH key (data/id_rsa) and logs (logs).
# Code in /opt/autopve symlinks data/ and logs/ here so updates
# never touch state.
install -d -m 0750 -o autopve -g autopve "${DATA_DIR}"
install -d -m 0750 -o autopve -g autopve "${DATA_DIR}/data" "${DATA_DIR}/data/playbooks" "${DATA_DIR}/data/files" "${DATA_DIR}/logs"
install -d -m 0700 -o autopve -g autopve "${DATA_DIR}/.ssh"
msg_ok "Created AutoPVE User"

# Pinned shallow clone: fetch the one commit directly (GitHub serves
# reachable SHAs), so the code that runs is exactly the revision this
# installer was written and verified against.
msg_info "Installing AutoPVE (${AUTOPVE_SHA})"
install -d -m 0755 "${APP_DIR}"
git init -q "${APP_DIR}"
git -C "${APP_DIR}" remote add origin "https://github.com/natankeddem/autopve.git"
git -C "${APP_DIR}" fetch -q --depth 1 origin "${AUTOPVE_SHA}"
git -C "${APP_DIR}" checkout -q FETCH_HEAD
actual_sha="$(git -C "${APP_DIR}" rev-parse HEAD)"
if [[ "${actual_sha}" != "${AUTOPVE_SHA}" ]]; then
  msg_error "Cloned AutoPVE is at ${actual_sha}, expected pinned ${AUTOPVE_SHA}"
  exit 1
fi
printf '%s\n' "${AUTOPVE_SHA}" >"${APP_DIR}/VERSION"
if [[ ! -e "${APP_DIR}/data" && ! -L "${APP_DIR}/data" ]]; then
  ln -s "${DATA_DIR}/data" "${APP_DIR}/data"
fi
if [[ ! -e "${APP_DIR}/logs" && ! -L "${APP_DIR}/logs" ]]; then
  ln -s "${DATA_DIR}/logs" "${APP_DIR}/logs"
fi
msg_ok "Installed AutoPVE"

msg_info "Creating Python Venv"
$STD python3 -m venv "${APP_DIR}/venv"
if ! "${APP_DIR}/venv/bin/python" --version >/dev/null 2>&1; then
  msg_error "Venv python does not run"
  exit 1
fi
msg_ok "Created Python Venv (${APP_DIR}/venv/bin/python)"

# Upstream installs requirements.txt into a venv in its own
# documented LXC flow (pve-install.yml) and into the Docker image;
# requirements.txt pins NiceGUI/FastAPI and ansible (the playbook
# webhook executes ansible-playbook as a subprocess), so the venv
# bin directory is put on the service PATH below.
msg_info "Installing AutoPVE Dependencies"
$STD "${APP_DIR}/venv/bin/python" -m pip install --no-cache-dir -r "${APP_DIR}/requirements.txt"
if [[ ! -x "${APP_DIR}/venv/bin/ansible-playbook" ]]; then
  msg_error "ansible-playbook was not installed into the venv - the post-installation playbook webhook needs it"
  exit 1
fi
msg_ok "Installed AutoPVE Dependencies"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/autopve.service
[Unit]
Description=AutoPVE Proxmox Answer File Server
Documentation=https://github.com/natankeddem/autopve
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=autopve
Group=autopve
WorkingDirectory=/opt/autopve
Environment=HOME=/var/lib/autopve
Environment=PATH=/opt/autopve/venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=PYTHONUNBUFFERED=1
ExecStart=/opt/autopve/venv/bin/python /opt/autopve/main.py
Restart=on-failure
RestartSec=10
SyslogIdentifier=autopve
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
ReadWritePaths=/var/lib/autopve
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
$STD systemctl enable --now autopve
msg_ok "Created Service"

# Bounded probes, scheme-less (the app serves plain HTTP on its
# local listen address and curl defaults to http for a bare
# host:port): the install is only done once the GUI home page
# serves its title and POST /answer returns the seeded Default
# answer TOML the PVE installer consumes.
msg_info "Checking AutoPVE Web UI"
ap_ready=0
for attempt in $(seq 1 30); do
  if curl -fsSL --max-time 3 "127.0.0.1:8080/" 2>/dev/null | grep -q "<title>autopve"; then
    ap_ready=1
    break
  fi
  sleep 2
done
if [[ "${ap_ready}" -ne 1 ]]; then
  msg_error "AutoPVE web UI did not answer on port 8080; check: journalctl -u autopve -f"
  exit 1
fi
if ! curl -fsS --max-time 3 -X POST -H "Content-Type: application/json" -d '{"product":{"fullname":"Proxmox VE"}}' "127.0.0.1:8080/answer" 2>/dev/null | grep -q "root-password"; then
  msg_error "AutoPVE /answer endpoint did not serve an answer file; check: journalctl -u autopve -f"
  exit 1
fi
msg_ok "AutoPVE Web UI and /answer endpoint responding on port 8080"

echo -e "${INFO}${YW}IMPORTANT: AutoPVE has no GUI login and upstream seeds the Default answer with root-password 123456 - change it in the GUI before the first install, and keep port 8080 on a trusted LAN/VPN only.${CL}"

motd_ssh
customize
cleanup_lxc

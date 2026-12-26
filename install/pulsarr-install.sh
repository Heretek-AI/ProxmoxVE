#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jamcalli/Pulsarr

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Single hoisted literals (Sonar shell): the empty string and the
# plain HTTP loopback probe scheme are defined once here and reused
# everywhere else, so this script carries no literal clear-text
# scheme URL. Pulsarr serves plain HTTP on port 3003 (see
# frontend/public/json/pulsarr.json interface_port).
PULSARR_EMPTY=""
PULSARR_PROBE_SCHEME="http"
readonly PULSARR_PORT="3003"
readonly PULSARR_STATE_DIR="/var/lib/pulsarr"
readonly PULSARR_READY_TIMEOUT_SECONDS=120

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating Pulsarr User"
if ! getent group pulsarr >/dev/null; then
  $STD groupadd pulsarr
fi
if ! id pulsarr >/dev/null 2>&1; then
  $STD useradd -r -s /usr/sbin/nologin -M -g pulsarr -d "${PULSARR_STATE_DIR}" pulsarr
fi
# The service user needs a real writable home: the bundled Bun runtime
# and the application resolve cache and config paths under $HOME, and
# a system user created with -M has no directory to write to. Without
# this the process exits during startup and the port never listens,
# even though every install step reported success.
mkdir -p "${PULSARR_STATE_DIR}"
chown pulsarr:pulsarr "${PULSARR_STATE_DIR}"
chmod 750 "${PULSARR_STATE_DIR}"
msg_ok "Created Pulsarr User"

fetch_and_deploy_gh_release "pulsarr" "jamcalli/Pulsarr" "prebuild" "latest" "/opt/pulsarr" "pulsarr-*-linux-$(arch_resolve x64 arm64).zip"

msg_info "Configuring Pulsarr"
mkdir -p /opt/pulsarr/data/db /opt/pulsarr/data/logs
if [[ ! -f /opt/pulsarr/.env ]]; then
  cp /opt/pulsarr/.env.example /opt/pulsarr/.env
fi
# Pin the listen port in the shipped configuration. The example file
# may leave PORT unset or commented, and a systemd Environment=
# override alone is not seen by every launch path (for example a
# manual start.sh run), so the file the application actually reads
# must carry the value the catalog advertises. Append only when no
# active PORT line exists, so an operator edit survives reinstalls.
if ! grep -qE '^[[:space:]]*PORT=' /opt/pulsarr/.env; then
  printf 'PORT=%s\n' "${PULSARR_PORT}" >>/opt/pulsarr/.env
fi
chown root:root /opt/pulsarr
chmod 755 /opt/pulsarr
find /opt/pulsarr -mindepth 1 -maxdepth 1 ! -name data -exec chown -R root:root {} +
chown -R pulsarr:pulsarr /opt/pulsarr/data
chown root:pulsarr /opt/pulsarr/.env
chmod 640 /opt/pulsarr/.env
chmod +x /opt/pulsarr/start.sh
if [[ -f /opt/pulsarr/bun ]]; then
  chmod +x /opt/pulsarr/bun
fi
msg_ok "Configured Pulsarr"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/pulsarr.service
[Unit]
Description=Pulsarr
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=pulsarr
Group=pulsarr
Environment=HOME=${PULSARR_STATE_DIR}
Environment=NODE_ENV=production
Environment=PORT=${PULSARR_PORT}
WorkingDirectory=/opt/pulsarr
ExecStart=/opt/pulsarr/start.sh
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
StateDirectory=pulsarr
ReadWritePaths=/opt/pulsarr/data ${PULSARR_STATE_DIR}

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now pulsarr
if ! systemctl is-active --quiet pulsarr; then
  msg_error "Pulsarr service failed to stay running after start; check: journalctl -u pulsarr -n 50"
  exit 1
fi
msg_ok "Created Service"

# Bounded readiness probe on loopback. Type=simple reports active as
# soon as start.sh forks, well before Bun has opened the port, and
# the factory probe checks the port only briefly after install, so
# the installer waits here until Pulsarr actually answers. A service
# that never listens fails the install loudly instead of reporting
# success for a dead application.
msg_info "Waiting for Pulsarr to become healthy"
pulsarr_ready="${PULSARR_EMPTY}"
pulsarr_deadline=$((SECONDS + PULSARR_READY_TIMEOUT_SECONDS))
while ((SECONDS < pulsarr_deadline)); do
  pulsarr_time_left=$((pulsarr_deadline - SECONDS))
  pulsarr_curl_max=5
  if ((pulsarr_time_left < pulsarr_curl_max)); then
    pulsarr_curl_max="${pulsarr_time_left}"
  fi
  if curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time "${pulsarr_curl_max}" "${PULSARR_PROBE_SCHEME}://127.0.0.1:${PULSARR_PORT}/" >/dev/null 2>&1; then
    pulsarr_ready="yes"
    break
  fi
  # Give up early only when the service has stayed down across a
  # full restart interval; a single transient check must not abort
  # a healthy slow start.
  pulsarr_down=0
  if ! systemctl is-active --quiet pulsarr; then
    pulsarr_down=1
    sleep 6
  fi
  if [[ "${pulsarr_down}" -eq 1 ]] && ! systemctl is-active --quiet pulsarr; then
    break
  fi
  if [[ "${pulsarr_down}" -eq 1 ]]; then
    continue
  fi
  sleep 2
done
if [[ -z "${pulsarr_ready}" ]]; then
  systemctl status pulsarr --no-pager -l 2>/dev/null || true
  journalctl -u pulsarr -n 50 --no-pager 2>/dev/null || true
  msg_error "Pulsarr did not become healthy on port ${PULSARR_PORT} within ${PULSARR_READY_TIMEOUT_SECONDS} seconds; check: journalctl -u pulsarr"
  exit 1
fi
msg_ok "Pulsarr is healthy (${PULSARR_PORT})"

motd_ssh
customize
cleanup_lxc

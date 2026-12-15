#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://nats.io/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

NATS_VERSION="2.15.3"
NATS_SHA256_AMD64="c22081911d759d886655491c30a9ce676813dd3f4c4e9d64c7ed91239069d9fe"
NATS_SHA256_ARM64="603e102b4d06b7ca1cf82316c66646510578f413f215c18fc0ea5fd3ba0e4758"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64)
  NATS_ARCH="amd64"
  NATS_SHA256="$NATS_SHA256_AMD64"
  ;;
arm64)
  NATS_ARCH="arm64"
  NATS_SHA256="$NATS_SHA256_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

msg_info "Installing NATS server ${NATS_VERSION}"
# The upstream .deb ships only the nats-server binary (/usr/bin/nats-server);
# it contains no systemd unit and no configuration file, so both are
# created below by this installer.
NATS_DEB="nats-server-v${NATS_VERSION}-${NATS_ARCH}.deb"
NATS_URL="https://github.com/nats-io/nats-server/releases/download/v${NATS_VERSION}/${NATS_DEB}"
NATS_TMP="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits for.
# Replacing it (and then clearing it) would break that reporting, so
# every failure branch below cleans up NATS_TMP explicitly instead.
if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${NATS_TMP}/${NATS_DEB}" "$NATS_URL"; then
  msg_error "Download of ${NATS_DEB} failed; refusing to install"
  rm -rf "$NATS_TMP"
  exit 1
fi
if ! echo "${NATS_SHA256}  ${NATS_TMP}/${NATS_DEB}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for ${NATS_DEB}; refusing to install"
  rm -rf "$NATS_TMP"
  exit 1
fi
msg_ok "Verified NATS server package checksum"
$STD dpkg -i "${NATS_TMP}/${NATS_DEB}"
$STD apt-get install -f -y
rm -rf "$NATS_TMP"
msg_ok "Installed NATS server ${NATS_VERSION}"

msg_info "Creating NATS User and Directories"
if ! id nats >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin nats
fi
mkdir -p /etc/nats /var/lib/nats/jetstream
chown nats:nats /var/lib/nats /var/lib/nats/jetstream
chmod 750 /var/lib/nats
msg_ok "Created NATS User and Directories"

# Write the default configuration only when none exists yet, so a
# reinstall never clobbers operator edits. The file may later hold
# auth tokens, so it is root:nats 0640.
if [[ ! -f /etc/nats/nats.conf ]]; then
  msg_info "Writing default NATS configuration"
  cat <<'EOF' >/etc/nats/nats.conf
# NATS server configuration. See https://docs.nats.io/reference/reference-nats-server/configuration
# Edit, validate with: nats-server -t -c /etc/nats/nats.conf
# Apply changes with:  systemctl restart nats-server

server_name: nats

host: 0.0.0.0
port: 4222

# HTTP monitoring endpoint (unauthenticated). Keep on a trusted network.
monitor_port: 8222

jetstream {
  store_dir: /var/lib/nats/jetstream
  max_memory_store: 512MB
  max_file_store: 2GB
}
EOF
  chown root:nats /etc/nats/nats.conf
  chmod 640 /etc/nats/nats.conf
  msg_ok "Wrote default NATS configuration to /etc/nats/nats.conf"
fi

msg_info "Validating NATS Configuration"
$STD /usr/bin/nats-server -t -c /etc/nats/nats.conf
msg_ok "NATS configuration is valid"

msg_info "Creating NATS Service"
cat <<EOF >/etc/systemd/system/nats-server.service
[Unit]
Description=NATS messaging server
Documentation=https://docs.nats.io/
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=nats
Group=nats
ExecStart=/usr/bin/nats-server -c /etc/nats/nats.conf
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/var/lib/nats

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now nats-server
msg_ok "Created NATS Service"

msg_info "Waiting for NATS server to become healthy"
NATS_HEALTHY=""
NATS_HEALTH_DEADLINE=$((SECONDS + 30))
while ((SECONDS < NATS_HEALTH_DEADLINE)); do
  NATS_TIME_LEFT=$((NATS_HEALTH_DEADLINE - SECONDS))
  if ((NATS_TIME_LEFT <= 0)); then
    break
  fi
  NATS_CURL_MAX_TIME="${NATS_TIME_LEFT}"
  if ((NATS_CURL_MAX_TIME > 5)); then
    NATS_CURL_MAX_TIME=5
  fi
  if curl -fsS --connect-timeout 2 --max-time "${NATS_CURL_MAX_TIME}" "http://127.0.0.1:8222/healthz" >/dev/null 2>&1; then
    NATS_HEALTHY="yes"
    break
  fi
  NATS_TIME_LEFT=$((NATS_HEALTH_DEADLINE - SECONDS))
  if ((NATS_TIME_LEFT > 1)); then
    NATS_TIME_LEFT=1
  fi
  if ((NATS_TIME_LEFT > 0)); then
    sleep "${NATS_TIME_LEFT}"
  fi
done
if [[ -n "$NATS_HEALTHY" ]]; then
  msg_ok "NATS server is healthy (monitor: http://127.0.0.1:8222/healthz)"
else
  msg_error "NATS server did not become healthy within 30 seconds. Check: journalctl -u nats-server"
  exit 1
fi

motd_ssh
customize
cleanup_lxc

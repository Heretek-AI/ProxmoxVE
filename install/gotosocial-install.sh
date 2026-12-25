#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://codeberg.org/superseriousbusiness/gotosocial

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

GOTOSOCIAL_VERSION="0.22.6"
GOTOSOCIAL_SHA256_AMD64="a5a587fe04a6b24fa41409c5630a8580103a2b01f4056167fa6465a8f329c88b"
GOTOSOCIAL_SHA256_ARM64="949e6b4fca26530308774c3cf27f359ef6a0c7889d340886e702cb5fb36534ca"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64)
  GOTOSOCIAL_ARCH="linux_amd64"
  GOTOSOCIAL_SHA256="$GOTOSOCIAL_SHA256_AMD64"
  ;;
arm64 | aarch64)
  GOTOSOCIAL_ARCH="linux_arm64"
  GOTOSOCIAL_SHA256="$GOTOSOCIAL_SHA256_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y curl ca-certificates
msg_ok "Installed Dependencies"

# The official release tarball (Codeberg: superseriousbusiness/
# gotosocial) ships the gotosocial binary, the web/template and
# web/assets trees and example/config.yaml +
# example/gotosocial.service at its top level. It is extracted
# into /opt/gotosocial,
# which becomes the service WorkingDirectory; the operator config
# is seeded from example/config.yaml below and never overwritten
# on reinstall (the tarball contains no config.yaml).
msg_info "Installing GoToSocial ${GOTOSOCIAL_VERSION}"
GOTOSOCIAL_TARBALL="gotosocial_${GOTOSOCIAL_VERSION}_${GOTOSOCIAL_ARCH}.tar.gz"
GOTOSOCIAL_URL="https://codeberg.org/superseriousbusiness/gotosocial/releases/download/v${GOTOSOCIAL_VERSION}/${GOTOSOCIAL_TARBALL}"
GOTOSOCIAL_TMP="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits for.
# Replacing it (and then clearing it) would break that reporting, so
# every failure branch below cleans up GOTOSOCIAL_TMP explicitly instead.
if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${GOTOSOCIAL_TMP}/${GOTOSOCIAL_TARBALL}" "$GOTOSOCIAL_URL"; then
  msg_error "Download of ${GOTOSOCIAL_TARBALL} failed; refusing to install"
  rm -rf "$GOTOSOCIAL_TMP"
  exit 1
fi
if ! echo "${GOTOSOCIAL_SHA256}  ${GOTOSOCIAL_TMP}/${GOTOSOCIAL_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for ${GOTOSOCIAL_TARBALL}; refusing to install"
  rm -rf "$GOTOSOCIAL_TMP"
  exit 1
fi
msg_ok "Verified GoToSocial package checksum"

mkdir -p /opt/gotosocial/storage
if ! id -u gotosocial >/dev/null 2>&1; then
  $STD useradd --system --home-dir /opt/gotosocial --shell /usr/sbin/nologin gotosocial
fi
$STD tar -xzf "${GOTOSOCIAL_TMP}/${GOTOSOCIAL_TARBALL}" -C /opt/gotosocial
rm -rf "$GOTOSOCIAL_TMP"
chmod 0755 /opt/gotosocial/gotosocial
msg_ok "Installed GoToSocial ${GOTOSOCIAL_VERSION}"

# Seed config.yaml from the upstream example only when no operator
# config exists, so a reinstall never clobbers operator edits.
# host/protocol default to the container LAN address over http for
# local testing (upstream ships host "localhost" + protocol
# "https"); set var_gotosocial_host to your public domain before
# container creation to seed real federation values instead. Per
# upstream, host/protocol must not be changed after the server has
# run once. No secrets are seeded: db-password/smtp-password stay
# empty and the database defaults to SQLite; switch db-type to
# "postgres" in config.yaml (db-address/db-user/db-password/
# db-database) for PostgreSQL. TLS is left to a reverse proxy
# (letsencrypt-enabled stays false).
if [[ ! -f /opt/gotosocial/config.yaml ]]; then
  msg_info "Writing default GoToSocial configuration"
  GOTOSOCIAL_HOST="${var_gotosocial_host:-$(hostname -I 2>/dev/null | awk '{print $1}')}"
  if [[ -z "$GOTOSOCIAL_HOST" ]]; then
    GOTOSOCIAL_HOST="127.0.0.1"
  fi
  # The host value is interpolated into config.yaml below; refuse
  # anything outside a plain hostname/IP allowlist rather than
  # letting quotes, whitespace or sed metacharacters corrupt it.
  if [[ ! "$GOTOSOCIAL_HOST" =~ ^[A-Za-z0-9._-]+$ ]]; then
    msg_error "Invalid GoToSocial host value: ${GOTOSOCIAL_HOST}"
    exit 1
  fi
  cp /opt/gotosocial/example/config.yaml /opt/gotosocial/config.yaml
  sed -i "s|^host:.*|host: \"${GOTOSOCIAL_HOST}\"|" /opt/gotosocial/config.yaml
  sed -i "s|^protocol:.*|protocol: \"http\"|" /opt/gotosocial/config.yaml
  sed -i "s|^db-address:.*|db-address: \"/opt/gotosocial/sqlite.db\"|" /opt/gotosocial/config.yaml
  sed -i "s|^storage-local-base-path:.*|storage-local-base-path: \"/opt/gotosocial/storage\"|" /opt/gotosocial/config.yaml
  sed -i "s|^letsencrypt-cert-dir:.*|letsencrypt-cert-dir: \"/opt/gotosocial/storage/certs\"|" /opt/gotosocial/config.yaml
  sed -i "s|^web-template-base-dir:.*|web-template-base-dir: \"/opt/gotosocial/web/template/\"|" /opt/gotosocial/config.yaml
  sed -i "s|^web-asset-base-dir:.*|web-asset-base-dir: \"/opt/gotosocial/web/assets/\"|" /opt/gotosocial/config.yaml
  msg_ok "Wrote default GoToSocial configuration"
fi

# The tree belongs to the dedicated gotosocial system user;
# config.yaml is mode 0600 so a later db-password/smtp-password added by
# the operator is not world-readable.
$STD chown -R gotosocial:gotosocial /opt/gotosocial
chmod 0600 /opt/gotosocial/config.yaml

msg_info "Creating GoToSocial Service"
cat <<'EOF' >/etc/systemd/system/gotosocial.service
[Unit]
Description=GoToSocial Server
After=network-online.target
Wants=network-online.target

[Service]
User=gotosocial
Group=gotosocial
Type=exec
Restart=on-failure
WorkingDirectory=/opt/gotosocial
ExecStart=/opt/gotosocial/gotosocial --config-path /opt/gotosocial/config.yaml server start

# Sandboxing options to harden security (adapted from the upstream
# example/gotosocial.service shipped in the release tarball).
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
RestrictNamespaces=yes
RestrictRealtime=yes
DevicePolicy=closed
ProtectSystem=full
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
LockPersonality=yes
SystemCallFilter=~@clock @debug @module @mount @obsolete @reboot @setuid @swap
CapabilityBoundingSet=~CAP_RAWIO CAP_MKNOD
CapabilityBoundingSet=~CAP_AUDIT_CONTROL CAP_AUDIT_READ CAP_AUDIT_WRITE
CapabilityBoundingSet=~CAP_SYS_BOOT CAP_SYS_TIME CAP_SYS_MODULE CAP_SYS_PACCT
CapabilityBoundingSet=~CAP_LEASE CAP_LINUX_IMMUTABLE CAP_IPC_LOCK
CapabilityBoundingSet=~CAP_BLOCK_SUSPEND CAP_WAKE_ALARM
CapabilityBoundingSet=~CAP_SYS_TTY_CONFIG
CapabilityBoundingSet=~CAP_MAC_ADMIN CAP_MAC_OVERRIDE
CapabilityBoundingSet=~CAP_NET_ADMIN CAP_NET_BROADCAST CAP_NET_RAW
CapabilityBoundingSet=~CAP_SYS_ADMIN CAP_SYS_PTRACE CAP_SYSLOG

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q gotosocial
if ! $STD systemctl restart gotosocial; then
  msg_error "Failed to start GoToSocial. Check: journalctl -u gotosocial"
  exit 1
fi
msg_ok "Created GoToSocial Service"

msg_info "Waiting for GoToSocial to become healthy"
# Readiness: service active AND the configured port accepting TCP
# connections. The port is parsed from the operator config when
# present (default 8080 otherwise), so an operator who changed the
# port in a preserved config is still probed on the port the daemon
# actually listens on. First start can take a while (Wazero artifact
# compilation), hence the 60 second deadline.
GOTOSOCIAL_PORT="8080"
if [[ -f /opt/gotosocial/config.yaml ]]; then
  parsed_port="$(sed -n 's/^port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' /opt/gotosocial/config.yaml | head -n 1)"
  if [[ "$parsed_port" =~ ^[0-9]+$ ]] && ((10#${parsed_port} >= 1 && 10#${parsed_port} <= 65535)); then
    GOTOSOCIAL_PORT="$parsed_port"
  fi
fi
GOTOSOCIAL_HEALTHY=""
GOTOSOCIAL_HEALTH_DEADLINE=$((SECONDS + 60))
while ((SECONDS < GOTOSOCIAL_HEALTH_DEADLINE)); do
  if systemctl is-active --quiet gotosocial &&
    timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${GOTOSOCIAL_PORT}" 2>/dev/null; then
    GOTOSOCIAL_HEALTHY="yes"
    break
  fi
  sleep 1
done
if [[ -n "$GOTOSOCIAL_HEALTHY" ]]; then
  msg_ok "GoToSocial is healthy (port: ${GOTOSOCIAL_PORT})"
else
  msg_error "GoToSocial did not become healthy within 60 seconds. Check: journalctl -u gotosocial"
  exit 1
fi

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://znc.in

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating ZNC Updater"
cat <<'EOF' >/usr/local/bin/znc-update
#!/usr/bin/env bash
# Downloads and verifies the official Debian znc package, and installs it
# only after the download and its Debian repository SHA-256 hash check both
# succeed. On a failed or pinned-version-unavailable update the running
# service is restarted and left serving the previous binary untouched.
# Usage: znc-update [latest | <version>]
# <version> is a Debian package version (e.g. 1.9.1-2+deb13u1), optionally
# prefixed with "znc-".
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" != "latest" ]]; then
  requested="${requested#znc-}"
fi
[[ "${requested}" == "latest" || "${requested}" =~ ^[0-9A-Za-z.+:~-]+$ ]] || {
  echo "ERROR: invalid znc version: ${requested}" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

# Download the package archive first. An unpinned update resolves the
# newest package in the Debian archive; a pinned update fetches exactly
# that version (apt-get download accepts a full <name>=<version> spec).
apt-get update -qq
if [[ "${requested}" == "latest" ]]; then
  apt-get download -qq znc -o Dir::Cache="${tmpdir}"
else
  apt-get download -qq "znc=${requested}" -o Dir::Cache="${tmpdir}"
fi

deb="$(find "${tmpdir}" -maxdepth 1 -type f -name 'znc_*.deb' -print -quit)"
[[ -n "${deb}" && -f "${deb}" ]] || {
  echo "ERROR: znc package download failed" >&2
  exit 1
}

# Verify the .deb against the SHA-256 hash published in the Debian archive
# index before anything is installed. apt-get download already checks this,
# but verify explicitly so a corrupted or tampered package cannot slip in.
expected_hash="$(apt-cache show znc 2>/dev/null | awk '/^SHA256:/{print $2; exit}')"
actual_hash="$(sha256sum "${deb}" | awk '{print $1}')"
if [[ -z "${expected_hash}" || "${expected_hash}" != "${actual_hash}" ]]; then
  echo "ERROR: SHA-256 verification failed for ${deb}" >&2
  exit 1
fi

# Download and verification are complete and the running service is
# untouched until here. Stop it only for the swap, and restart it on any
# failure after the stop (EXIT trap) so a failed update leaves the previous
# binary serving instead of a stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start znc 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

was_active=0
if systemctl is-active --quiet znc 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop znc
fi
apt-get install -y --no-install-recommends "${deb}"
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start znc
  service_stopped=0
fi
echo "Installed znc $(dpkg-query -W -f='${Version}' znc)"
EOF
chmod +x /usr/local/bin/znc-update
msg_ok "Created ZNC Updater"

msg_info "Installing ZNC"
$STD /usr/local/bin/znc-update "${var_znc_version:-latest}"
msg_ok "Installed ZNC"

msg_info "Creating ZNC User"
if ! id znc >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/znc --shell /usr/sbin/nologin znc
fi
msg_ok "Created ZNC User"

msg_info "Creating ZNC Config"
# ZNC refuses to start as root with a relative --datadir, so the data dir is
# absolute. The admin password is generated here, hashed with salted SHA-256
# (the format `znc --makepass` emits), and written only to the mode-600
# credentials file below; the hash never appears in a log line or unit.
ZNC_ADMIN_USER="admin"
ZNC_ADMIN_PASSWORD="$(openssl rand -hex 24)"
ZNC_SALT="$(openssl rand -hex 10)"
ZNC_PASS_HASH="$(printf '%s' "${ZNC_ADMIN_PASSWORD}${ZNC_SALT}" | openssl dgst -sha256 -r | awk '{print $1}')"
if [[ -z "${ZNC_PASS_HASH}" || "${#ZNC_PASS_HASH}" -ne 64 ]]; then
  msg_error "Failed to hash the generated ZNC admin password; refusing to continue."
  exit 1
fi

mkdir -p /var/lib/znc/configs /var/lib/znc/modules
cat >/var/lib/znc/configs/znc.conf <<EOF
// Written by the ZNC LXC installer. Keep this file private: it contains
// the salted password hash for user "${ZNC_ADMIN_USER}".
Version = $(dpkg-query -W -f='${Version}' znc)
<Listener 6697>
	Port = 6697
	IPv4 = true
	IPv6 = false
	SSL = true
</Listener>
LoadModule = webadmin
LoadModule = chansaver

<User ${ZNC_ADMIN_USER}>
	Pass = sha256#${ZNC_PASS_HASH}#${ZNC_SALT}#
	Admin = true
	Nick = ${ZNC_ADMIN_USER}
	Ident = ${ZNC_ADMIN_USER}
	realname = ZNC admin
</User>
EOF
chmod 0600 /var/lib/znc/configs/znc.conf
chown -R znc:znc /var/lib/znc
msg_ok "Created ZNC Config"

msg_info "Generating TLS Certificate"
$STD runuser -u znc -- /usr/bin/znc --makepem --datadir /var/lib/znc >/dev/null 2>&1
if [[ ! -f /var/lib/znc/znc.pem ]]; then
  msg_error "ZNC failed to generate its TLS certificate (/var/lib/znc/znc.pem); refusing to continue."
  exit 1
fi
chmod 0600 /var/lib/znc/znc.pem
chown znc:znc /var/lib/znc/znc.pem
msg_ok "Generated TLS Certificate"

msg_info "Writing Admin Credentials"
cat <<EOF >/root/znc.creds
ZNC IRC Bouncer Credentials
URL: https://<container-ip>:6697 (self-signed certificate; expect a browser warning)
Username: ${ZNC_ADMIN_USER}
Password: ${ZNC_ADMIN_PASSWORD}
Config: /var/lib/znc/configs/znc.conf
EOF
chmod 600 /root/znc.creds
msg_ok "Wrote Admin Credentials"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/znc.service
[Unit]
Description=ZNC IRC bouncer
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=znc
Group=znc
ExecStart=/usr/bin/znc --foreground --datadir /var/lib/znc
Restart=on-failure
RestartSec=5
ReadWritePaths=/var/lib/znc
CapabilityBoundingSet=
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateTmp=true
PrivateDevices=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now znc
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

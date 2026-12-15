#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://simplex.chat/docs/xftp-server.html

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. Upstream publishes no checksum/signature assets
# for this release (verified against the v7.1.0 release asset list), so the
# download is TLS-only from GitHub. Re-verify before bumping: compare the
# download against the SHA-256 values documented on the PR for this pin.
SIMPLEX_VERSION="v7.1.0"
SIMPLEX_RELEASE="https://github.com/simplex-chat/simplexmq/releases/download/${SIMPLEX_VERSION}"
SIMPLEX_SCRIPTS="https://raw.githubusercontent.com/simplex-chat/simplexmq/${SIMPLEX_VERSION}/scripts/main"

# Dedicated users (upstream creates separate `smp` and `xftp` system users).
# Created with system IDs and a nologin shell, mirroring upstream.
msg_info "Creating Users"
id -u smp >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin smp
id -u xftp >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin xftp
msg_ok "Created Users"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  file \
  openssl \
  libgmp10 \
  libssl3t64 \
  zlib1g \
  libzstd1
msg_ok "Installed Dependencies"

ARCH_SUFFIX="x86-64"
if [[ "$(uname -m)" == "aarch64" ]]; then
  ARCH_SUFFIX="aarch64"
fi

download_binary() {
  local name="$1" dest="$2"
  msg_info "Downloading ${name} ${SIMPLEX_VERSION}"
  curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "$dest.tmp" \
    "${SIMPLEX_RELEASE}/${name}-ubuntu-24_04-${ARCH_SUFFIX}"
  if ! file "$dest.tmp" | grep -q "ELF"; then
    msg_error "Downloaded ${name} is not an ELF binary; refusing to install."
    rm -f "$dest.tmp"
    exit 1
  fi
  chmod +x "$dest.tmp"
  mv "$dest.tmp" "$dest"
  msg_ok "Installed ${name}"
}

msg_info "Installing SimpleX Servers"
install -d -m 0755 /opt/simplexmq
download_binary "smp-server" "/opt/simplexmq/smp-server"
download_binary "xftp-server" "/opt/simplexmq/xftp-server"

# Upstream helper scripts (update + stopscript backup). The upstream
# installer and updater hard-reject non-Ubuntu releases, so the update path
# here is the small pinned re-download wrapper installed below; these two
# upstream scripts are kept verbatim for the systemd ExecStopPost backup
# hook and for reference.
install -d -m 0755 /usr/local/bin
helper="simplex-servers-stopscript"
curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "/usr/local/bin/${helper}.tmp" \
  "${SIMPLEX_SCRIPTS}/${helper}"
head -1 "/usr/local/bin/${helper}.tmp" | grep -q '^#!/usr/bin/env sh$' ||
  {
    msg_error "Downloaded ${helper} failed sanity check."; exit 1
  }
chmod +x "/usr/local/bin/${helper}.tmp"
mv "/usr/local/bin/${helper}.tmp" "/usr/local/bin/${helper}"
ln -sf /opt/simplexmq/smp-server /usr/local/bin/smp-server
ln -sf /opt/simplexmq/xftp-server /usr/local/bin/xftp-server
msg_ok "Installed SimpleX Servers"

# Pinned re-download updater used by `update_script` in ct/simplex-xftp.sh.
# Upstream's own updater refuses Debian, so this mirrors its shape
# (stop, replace binary, start) with the v7.1.0 pin and ELF sanity check.
cat >/opt/simplexmq/simplex-servers-update-src <<'UPDATEEOF'
#!/usr/bin/env sh
set -eu
VERSION="v7.1.0"
RELEASE="https://github.com/simplex-chat/simplexmq/releases/download/${VERSION}"
ARCH_SUFFIX="x86-64"
[ "$(uname -m)" = "aarch64" ] && ARCH_SUFFIX="aarch64"

update_one() {
  name="$1"
  dest="/opt/simplexmq/${name}"
  [ -e "${dest}" ] || { printf 'No %s installation found.\n' "${name}"; return 0; }
  tmp="${dest}.tmp.$$"
  # Remove the PID-named temp file on any exit path (curl failure under
  # set -e, ELF check, systemctl failure); --remove-on-error also makes
  # curl itself unlink a partial download.
  trap 'rm -f "${tmp}"' EXIT
  printf 'Updating %s to %s...\n' "${name}" "${VERSION}"
  curl --proto '=https' --tlsv1.2 -fsSL --remove-on-error -o "${tmp}" \
    "${RELEASE}/${name}-ubuntu-24_04-${ARCH_SUFFIX}"
  if ! file "${tmp}" | grep -q 'ELF'; then
    printf 'Downloaded %s is not an ELF binary; refusing to install.\n' "${name}" >&2
    exit 1
  fi
  chmod +x "${tmp}"
  systemctl stop "${name}" 2>/dev/null || true
  mv "${tmp}" "${dest}"
  if ! systemctl start "${name}"; then
    printf 'Failed to start %s after update; check journalctl -u %s.\n' "${name}" "${name}" >&2
    exit 1
  fi
}

case "${1:-all}" in
  smp-server) update_one smp-server ;;
  xftp-server) update_one xftp-server ;;
  all|"") update_one smp-server; update_one xftp-server ;;
  *) printf 'Usage: %s [smp-server|xftp-server|all]\n' "$0" >&2; exit 2 ;;
esac
UPDATEEOF
chmod +x /opt/simplexmq/simplex-servers-update-src

msg_info "Creating Directories"
install -d -m 0755 /etc/opt/simplex /var/opt/simplex \
  /etc/opt/simplex-xftp /var/opt/simplex-xftp /srv/xftp
chown -R smp:smp /etc/opt/simplex /var/opt/simplex
chown -R xftp:xftp /etc/opt/simplex-xftp /var/opt/simplex-xftp /srv/xftp
msg_ok "Created Directories"

# Server FQDN is baked into the self-signed TLS certificate CN at init and
# printed in the server address clients must use. Prompt for it (or take
# var_simplex_fqdn) and fall back to the container IP when unattended.
SIMPLEX_FQDN="${var_simplex_fqdn:-}"
if [[ -z "$SIMPLEX_FQDN" ]]; then
  read -rp "${TAB3}Enter the server FQDN or IP for the TLS certificate (e.g. smp.example.com): " SIMPLEX_FQDN || SIMPLEX_FQDN=""
fi
if [[ -z "$SIMPLEX_FQDN" ]]; then
  SIMPLEX_FQDN="${IP:-127.0.0.1}"
  msg_warn "No FQDN given; using ${SIMPLEX_FQDN}. Re-init with a public FQDN before exposing the servers."
fi
if [[ ! "$SIMPLEX_FQDN" =~ ^[A-Za-z0-9._-]+$ ]]; then
  msg_error "Invalid FQDN/IP: ${SIMPLEX_FQDN}"
  exit 1
fi

# XFTP storage quota for uploaded (encrypted) files. Default keeps a small
# slice of the 4 GB disk free; enlarge the disk or edit file-server.ini
# afterwards for public relays.
SIMPLEX_XFTP_QUOTA="${var_simplex_xftp_quota:-2gb}"
if [[ ! "$SIMPLEX_XFTP_QUOTA" =~ ^[0-9]+(gb|mb)$ ]]; then
  msg_warn "Invalid quota '${SIMPLEX_XFTP_QUOTA}', falling back to 2gb."
  SIMPLEX_XFTP_QUOTA="2gb"
fi

msg_info "Initializing Servers"
if [[ ! -f /etc/opt/simplex/smp-server.ini ]]; then
  # --disable-web: the embedded HTTPS info page needs a Let's Encrypt
  # cert/key (web.crt/web.key); without a web server it errors on start.
  # The SMP transport still serves 5223 and 443 with the self-signed cert.
  su -s /bin/sh smp -c "/opt/simplexmq/smp-server init -y -l --fqdn ${SIMPLEX_FQDN} --no-password --disable-web"
fi
if [[ ! -f /etc/opt/simplex-xftp/file-server.ini ]]; then
  su -s /bin/sh xftp -c "/opt/simplexmq/xftp-server init -l --fqdn ${SIMPLEX_FQDN} -p /srv/xftp -q ${SIMPLEX_XFTP_QUOTA}"
fi
msg_ok "Initialized Servers"

msg_info "Creating Services"
cat >/etc/systemd/system/smp-server.service <<'EOF'
[Unit]
Description=SMP server

[Service]
User=smp
Group=smp
Type=simple

ExecStart=/opt/simplexmq/smp-server start +RTS -N -RTS
ExecStopPost=/usr/local/bin/simplex-servers-stopscript smp-server

LimitNOFILE=65535
KillSignal=SIGINT

TimeoutStartSec=infinity
TimeoutStopSec=infinity

Restart=on-failure
RestartSec=10s
StartLimitBurst=3
StartLimitInterval=60s

AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/xftp-server.service <<'EOF'
[Unit]
Description=XFTP server

[Service]
User=xftp
Group=xftp
Type=simple

ExecStart=/opt/simplexmq/xftp-server start +RTS -N -RTS
ExecStopPost=/usr/local/bin/simplex-servers-stopscript xftp-server

LimitNOFILE=65535
KillSignal=SIGINT

TimeoutStartSec=infinity
TimeoutStopSec=infinity

Restart=on-failure
RestartSec=10s
StartLimitBurst=3
StartLimitInterval=60s

AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable -q --now smp-server xftp-server ||
  msg_warn "Services installed but failed to start; check journalctl -u smp-server -u xftp-server."
msg_ok "Created Services"

motd_ssh
customize
cleanup_lxc

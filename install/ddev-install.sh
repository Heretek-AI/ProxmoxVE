#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ddev/ddev

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  curl \
  ca-certificates \
  libnss3-tools \
  sudo
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
$STD systemctl enable --now docker
msg_ok "Installed Docker"

msg_info "Creating DDEV User"
if id ddev >/dev/null 2>&1; then
  usermod -aG docker ddev
else
  useradd -m -s /bin/bash -G docker ddev
fi
msg_ok "Created DDEV User"

msg_info "Installing DDEV"
RELEASE=$(get_latest_github_release "ddev/ddev")
case "$(dpkg --print-architecture)" in
amd64 | arm64) DEB_ARCH=$(dpkg --print-architecture) ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture)"
  exit 1
  ;;
esac
DDEV_DEB="ddev_${RELEASE}_linux_${DEB_ARCH}.deb"
TMP_DIR=$(mktemp -d)
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$TMP_DIR/$DDEV_DEB" "https://github.com/ddev/ddev/releases/download/v${RELEASE}/$DDEV_DEB"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$TMP_DIR/checksums.txt" "https://github.com/ddev/ddev/releases/download/v${RELEASE}/checksums.txt"
EXPECTED=$(awk -v f="$DDEV_DEB" '$2 == f {print $1}' "$TMP_DIR/checksums.txt")
ACTUAL=$(sha256sum "$TMP_DIR/$DDEV_DEB" | awk '{print $1}')
if [[ -z "$EXPECTED" || "$EXPECTED" != "$ACTUAL" ]]; then
  msg_error "Checksum verification failed for $DDEV_DEB"
  rm -rf "$TMP_DIR"
  exit 1
fi
msg_ok "Verified DDEV ${RELEASE} checksum"
$STD apt-get install -y "$TMP_DIR/$DDEV_DEB"
rm -rf "$TMP_DIR"
msg_ok "Installed DDEV"

msg_info "Initializing mkcert for ddev user"
# Create the ddev-owned CA in its CAROOT, then install it into the system
# trust store as root here (this installer already runs as root). Running
# "mkcert -install" as the ddev user would instead shell out to sudo for
# "tee"/"update-ca-certificates"; doing the system-trust step here keeps
# the ddev sudoers grant scoped to "ddev hostname" only (below).
DDEV_CAROOT="/home/ddev/.local/share/mkcert"
MKCERT_TMP="$(mktemp -d)"
chown ddev:ddev "$MKCERT_TMP"
runuser -u ddev -- env CAROOT="$DDEV_CAROOT" mkcert \
  -cert-file "$MKCERT_TMP/localhost.pem" \
  -key-file "$MKCERT_TMP/localhost-key.pem" localhost
rm -rf "$MKCERT_TMP"
install -D -m 0644 "$DDEV_CAROOT/rootCA.pem" /usr/local/share/ca-certificates/mkcert-ddev-rootCA.crt
$STD update-ca-certificates
msg_ok "Initialized mkcert"

msg_info "Granting scoped sudo for 'ddev hostname'"
DDEV_BIN="$(command -v ddev || true)"
if [[ -z "$DDEV_BIN" ]]; then
  msg_error "ddev binary not found; cannot write scoped sudoers rule"
  exit 1
fi
printf 'ddev ALL=(ALL) NOPASSWD: %s hostname *\n' "$DDEV_BIN" >/etc/sudoers.d/90-ddev-nopasswd
chmod 0440 /etc/sudoers.d/90-ddev-nopasswd
visudo -cf /etc/sudoers.d/90-ddev-nopasswd
msg_ok "Granted scoped sudo for 'ddev hostname'"

motd_ssh
customize
cleanup_lxc

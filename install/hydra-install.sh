#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/hydra | Docs: https://www.ory.sh/hydra/docs/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# Pinned to the v26.2.0 release. Hydra's plain linux_64bit build has no
# SQLite compiled in ("sqlite3 support was not compiled into the binary"),
# so the sqlite variant is used for the default embedded database. SHA-256
# values are taken from the release's checksums.txt.
HYDRA_VERSION="26.2.0"
ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
amd64)
  HYDRA_ASSET="hydra_${HYDRA_VERSION}-linux_sqlite_64bit.tar.gz"
  HYDRA_SHA256="28baf98c6d5da617c905d5ca77826fe863db9f9edab8f72664c69a56bde56b5a"
  ;;
arm64)
  HYDRA_ASSET="hydra_${HYDRA_VERSION}-linux_sqlite_arm64.tar.gz"
  HYDRA_SHA256="18e73ac632d2081b76fbceb03130803a63bdb9b8e2ecc3f06f4a6e6820cabe26"
  ;;
*)
  msg_error "Unsupported architecture: ${ARCH} (only amd64 and arm64 have checksums pinned here)"
  exit 1
  ;;
esac

# Private from the start: hydra.yaml (system secret) and the SQLite
# database (client-secret hashes, session subjects) live here, and chmod
# 600 on hydra.yaml alone cannot stop other local users traversing a
# 0755 directory to read the database.
install -d -m 0700 /opt/hydra

msg_info "Installing Ory Hydra ${HYDRA_VERSION}"
HYDRA_TARBALL=$(mktemp)
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "https://github.com/ory/hydra/releases/download/v${HYDRA_VERSION}/${HYDRA_ASSET}" -o "$HYDRA_TARBALL"
echo "${HYDRA_SHA256}  ${HYDRA_TARBALL}" | sha256sum -c --quiet - || {
  msg_error "The Hydra tarball does not match its SHA-256"
  exit 1
}
tar -xzf "$HYDRA_TARBALL" -C /opt/hydra
rm -f "$HYDRA_TARBALL"
chmod +x /opt/hydra/hydra
msg_ok "Installed Ory Hydra ${HYDRA_VERSION}"

get_lxc_ip

msg_info "Configuring Ory Hydra"
# Generated at install time and stored only in this container's config.
HYDRA_SYSTEM_SECRET=$(openssl rand -hex 32)
cat <<EOF >/opt/hydra/hydra.yaml
# Ory Hydra configuration. Restart the service after editing:
#   systemctl restart hydra
# This file contains the system secret. Keep it private (mode 600).

# No login or consent UI is bundled. Hydra is headless: point these at your
# own login/consent application, or flows will fail with Hydra's fallback
# error page. See https://www.ory.sh/hydra/docs/guides/oauth2-login-consent-app
urls:
  login: http://${LOCAL_IP}:4444/login
  consent: http://${LOCAL_IP}:4444/consent
  logout: http://${LOCAL_IP}:4444/logout
  self:
    # Hydra requires an https issuer unless --dev is set. Behind a TLS
    # reverse proxy, set this to the public https URL instead.
    issuer: https://${LOCAL_IP}:4444/
    public: http://${LOCAL_IP}:4444
    admin: http://${LOCAL_IP}:4445

dsn: sqlite:////opt/hydra/hydra.sqlite?_fk=true&_busy_timeout=5000&_journal_mode=WAL

secrets:
  system:
    - ${HYDRA_SYSTEM_SECRET}

serve:
  public:
    port: 4444
  admin:
    port: 4445
EOF
chmod 600 /opt/hydra/hydra.yaml
msg_ok "Configured Ory Hydra"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/hydra.service
[Unit]
Description=Ory Hydra OAuth2/OpenID server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/hydra
ExecStartPre=/opt/hydra/hydra migrate sql up -e --yes --config /opt/hydra/hydra.yaml
ExecStart=/opt/hydra/hydra serve all --sqa-opt-out --config /opt/hydra/hydra.yaml
Restart=on-failure
RestartSec=10
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now hydra
msg_ok "Created Service"

# Record the installed version for the update checker in ct/hydra.sh,
# which reads $HOME/.hydra via check_for_gh_release (normalized, no v).
printf '%s\n' "$HYDRA_VERSION" >"${HOME}/.hydra"

motd_ssh
customize
cleanup_lxc

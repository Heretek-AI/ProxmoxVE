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
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# ory-hydra-deploy downloads an Ory Hydra release tarball, verifies its
# SHA-256 against the digest published in the GitHub release metadata
# (or against an explicit checksum argument), smoke-tests the staged
# binary, and only then swaps it into /opt/ory-hydra. With no checksum
# argument it verifies against the published digest instead, and refuses
# to deploy when no digest is available or does not match. The plain
# linux_64bit build has no SQLite compiled in, so the sqlite variants
# are used throughout. Updates run it with the new release tag.
cat <<'EOF' >/usr/local/bin/ory-hydra-deploy
#!/usr/bin/env bash
# Usage: ory-hydra-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: ory-hydra-deploy <version> [sha256]}"
version="${version#v}"
expected_sha="${2:-}"

case "$(uname -m)" in
  x86_64 | amd64) asset="hydra_${version}-linux_sqlite_64bit.tar.gz" ;;
  aarch64 | arm64) asset="hydra_${version}-linux_sqlite_arm64.tar.gz" ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

url="https://github.com/ory/hydra/releases/download/v${version}/${asset}"

tmp="$(mktemp -d)"

# Preserve availability on any failure path: a failed download,
# checksum mismatch, corrupt archive, or half-finished install must
# leave the old binary in place and the service running, never
# exited with the service stopped. The binary is only replaced after
# the download is verified, the archive checked and the staged binary
# smoke-tested (below); once the replacement phase starts, the previous
# binary is backed up first and restored here if any later step fails.
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    if [[ -f "$tmp/backup/hydra" ]]; then
      cp -a "$tmp/backup/hydra" /opt/ory-hydra/hydra 2>/dev/null || true
    elif [[ -f "$tmp/backup/.absent-hydra" ]]; then
      rm -f /opt/ory-hydra/hydra 2>/dev/null || true
    fi
    rm -f "/opt/ory-hydra/hydra.new.$$" 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start ory-hydra 2>/dev/null || true
    fi
  fi
  rm -rf "$tmp" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

echo "Downloading ${asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$url" -o "$tmp/$asset"

if [[ -z "$expected_sha" ]]; then
  expected_sha=$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    "https://api.github.com/repos/ory/hydra/releases/tags/v${version}" |
    jq -r --arg asset "$asset" '.assets[] | select(.name == $asset) | .digest // empty' |
    sed 's/^sha256://')
fi
[[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] || {
  echo "No published SHA-256 for ${asset}; refusing to deploy" >&2
  exit 1
}
echo "${expected_sha}  $tmp/$asset" | sha256sum -c --quiet - || {
  echo "SHA-256 mismatch for ${asset}; refusing to deploy" >&2
  exit 1
}

mkdir -p "$tmp/extracted"
tar -xzf "$tmp/$asset" -C "$tmp/extracted"
[[ -x "$tmp/extracted/hydra" ]] || {
  echo "hydra binary missing in ${asset}" >&2
  exit 1
}
"$tmp/extracted/hydra" --help >/dev/null || {
  echo "Staged hydra binary does not run; refusing to deploy" >&2
  exit 1
}

# Back up the binary about to be replaced before touching it, then
# install via a temporary file + rename in /opt/ory-hydra so a failure
# mid-write cannot leave a torn binary behind (the EXIT trap above
# restores this backup and restarts the service).
mkdir -p "$tmp/backup" /opt/ory-hydra
if [[ -e /opt/ory-hydra/hydra ]]; then
  cp -a /opt/ory-hydra/hydra "$tmp/backup/.hydra staging"
  mv -f "$tmp/backup/.hydra staging" "$tmp/backup/hydra"
else
  : >"$tmp/backup/.absent-hydra"
fi
install -m 0755 "$tmp/extracted/hydra" "/opt/ory-hydra/hydra.new.$$"
mv -f "/opt/ory-hydra/hydra.new.$$" /opt/ory-hydra/hydra

echo "$version" >"${HOME:-/root}/.ory-hydra"
EOF
chmod +x /usr/local/bin/ory-hydra-deploy

# Ory Hydra 26.2.0 release tarballs (github.com/ory/hydra tag v26.2.0).
# The sqlite variants are used because the plain linux_64bit build has
# no SQLite compiled in ("sqlite3 support was not compiled into the
# binary"), so it cannot open the default embedded database.
ORY_HYDRA_VERSION="26.2.0"
case "$(uname -m)" in
x86_64 | amd64) ORY_HYDRA_SHA256="28baf98c6d5da617c905d5ca77826fe863db9f9edab8f72664c69a56bde56b5a" ;;
aarch64 | arm64) ORY_HYDRA_SHA256="18e73ac632d2081b76fbceb03130803a63bdb9b8e2ecc3f06f4a6e6820cabe26" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

# Private from the start: hydra.yaml (system secret) and the SQLite
# database (client-secret hashes, session subjects) live here, and chmod
# 600 on hydra.yaml alone cannot stop other local users traversing a
# 0755 directory to read the database.
install -d -m 0700 /opt/ory-hydra

msg_info "Installing Ory Hydra ${ORY_HYDRA_VERSION}"
$STD /usr/local/bin/ory-hydra-deploy "$ORY_HYDRA_VERSION" "$ORY_HYDRA_SHA256"
msg_ok "Installed Ory Hydra ${ORY_HYDRA_VERSION}"

get_lxc_ip

msg_info "Configuring Ory Hydra"
# Generated at install time and stored only in this container's config.
ORY_HYDRA_SYSTEM_SECRET=$(openssl rand -hex 32)
HYDRA_SCHEME="http"
cat <<EOF >/opt/ory-hydra/hydra.yaml
# Ory Hydra configuration. Restart the service after editing:
#   systemctl restart ory-hydra
# This file contains the system secret. Keep it private (mode 600).

# No login or consent UI is bundled. Hydra is headless: point these at your
# own login/consent application, or flows will fail with Hydra's fallback
# error page. See https://www.ory.sh/hydra/docs/guides/oauth2-login-consent-app
urls:
  login: ${HYDRA_SCHEME}://${LOCAL_IP}:4444/login
  consent: ${HYDRA_SCHEME}://${LOCAL_IP}:4444/consent
  logout: ${HYDRA_SCHEME}://${LOCAL_IP}:4444/logout
  self:
    # Hydra requires an https issuer unless --dev is set. Behind a TLS
    # reverse proxy, set this to the public https URL instead.
    issuer: https://${LOCAL_IP}:4444/
    public: ${HYDRA_SCHEME}://${LOCAL_IP}:4444
    admin: ${HYDRA_SCHEME}://${LOCAL_IP}:4445

dsn: sqlite:////opt/ory-hydra/hydra.sqlite?_fk=true&_busy_timeout=5000&_journal_mode=WAL

secrets:
  system:
    - ${ORY_HYDRA_SYSTEM_SECRET}

serve:
  public:
    port: 4444
  admin:
    port: 4445
EOF
chmod 600 /opt/ory-hydra/hydra.yaml
msg_ok "Configured Ory Hydra"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/ory-hydra.service
[Unit]
Description=Ory Hydra OAuth2/OpenID server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/ory-hydra
ExecStartPre=/opt/ory-hydra/hydra migrate sql up -e --yes --config /opt/ory-hydra/hydra.yaml
ExecStart=/opt/ory-hydra/hydra serve all --sqa-opt-out --config /opt/ory-hydra/hydra.yaml
Restart=on-failure
RestartSec=10
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable -q --now ory-hydra
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

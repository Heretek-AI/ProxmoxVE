#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/keto | Docs: https://www.ory.com/docs/keto/reference/configuration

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
  jq
msg_ok "Installed Dependencies"

msg_info "Installing Ory Keto"
# Ory Keto v26.2.0 ships separate goreleaser builds; only the *_sqlite_*
# binaries have sqlite compiled in (the plain linux_64bit build fails with
# "sqlite3 support was not compiled into the binary"), so the sqlite
# flavour is required for the default sqlite DSN below. The sha256 values
# are the digests published with the v26.2.0 GitHub release.
KETO_VERSION="26.2.0"
case "$(dpkg --print-architecture)" in
amd64)
  KETO_ASSET="keto_${KETO_VERSION}-linux_sqlite_64bit.tar.gz"
  KETO_SHA256="37aaa6248eccb337503d618978520b18df4cad979e175134a1b017c291457ad0"
  ;;
arm64)
  KETO_ASSET="keto_${KETO_VERSION}-linux_sqlite_arm64.tar.gz"
  KETO_SHA256="407b5397838f0e5321015d34befdd554d3f32a98c1376afa8a0d76e615be8bfb"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture)"
  exit 1
  ;;
esac

KETO_TMP="$(mktemp -d)"
$STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${KETO_TMP}/${KETO_ASSET}" \
  "https://github.com/ory/keto/releases/download/v${KETO_VERSION}/${KETO_ASSET}"
echo "${KETO_SHA256}  ${KETO_TMP}/${KETO_ASSET}" | sha256sum -c - >/dev/null || {
  msg_error "Checksum mismatch for ${KETO_ASSET}; refusing to install."
  exit 1
}
$STD tar -xzf "${KETO_TMP}/${KETO_ASSET}" -C "${KETO_TMP}" keto

if ! id keto >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --home-dir /opt/keto keto
fi
# /opt/keto stays root-owned: root executes /opt/keto/keto during
# updates, so the keto service user must not be able to replace the
# binary. Only the data directory is writable by keto.
$STD install -d -m 0755 /opt/keto /etc/keto
$STD install -d -o keto -g keto -m 0755 /var/lib/keto
$STD install -m 0755 "${KETO_TMP}/keto" /opt/keto/keto
rm -rf "${KETO_TMP}"
msg_ok "Installed Ory Keto v${KETO_VERSION}"

msg_info "Creating Configuration"
if [[ ! -f /etc/keto/keto.yml ]]; then
  cat <<EOF >/etc/keto/keto.yml
version: v${KETO_VERSION}
dsn: sqlite://file:/var/lib/keto/keto.sqlite?_fk=true
namespaces:
  - id: 0
    name: default
serve:
  read:
    port: 4466
  write:
    port: 4467
EOF
  # 0640 root:keto from the start: operators switch the DSN here to
  # PostgreSQL/MySQL, which can embed a password; the keto user stays
  # able to read the file (migration + service) via its group.
  chown root:keto /etc/keto/keto.yml
  chmod 0640 /etc/keto/keto.yml
fi
msg_ok "Created Configuration"

msg_info "Running Database Migrations"
$STD runuser -u keto -- /opt/keto/keto migrate up -y -c /etc/keto/keto.yml >/dev/null
msg_ok "Ran Database Migrations"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/keto.service
[Unit]
Description=Ory Keto Permissions Server
After=network.target

[Service]
Type=simple
User=keto
WorkingDirectory=/var/lib/keto
ExecStart=/opt/keto/keto serve --config /etc/keto/keto.yml --sqa-opt-out
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable -q --now keto
msg_ok "Created Service"

msg_info "Waiting for Keto Readiness"
for _ in $(seq 1 15); do
  curl -fsS http://127.0.0.1:4466/health/ready >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS http://127.0.0.1:4466/health/ready >/dev/null 2>&1 || {
  msg_error "Keto did not become ready on port 4466; check: journalctl -u keto"
  exit 1
}
msg_ok "Keto is Ready"

motd_ssh
customize
cleanup_lxc

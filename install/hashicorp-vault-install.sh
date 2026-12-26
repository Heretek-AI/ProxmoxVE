#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.vaultproject.io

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
  openssl \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating Vault Updater"
cat <<'EOF' >/usr/local/bin/vault-update
#!/usr/bin/env bash
# Downloads the official HashiCorp Vault release zip from
# releases.hashicorp.com, verifies it against the published SHA256SUMS,
# and installs the binary to /usr/local/bin/vault.
# Usage: vault-update [latest | X.Y.Z]
set -euo pipefail

requested="${1:-latest}"
base_url="https://releases.hashicorp.com/vault"

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "${base_url}/" | grep -oE 'href="/vault/[0-9]+\.[0-9]+\.[0-9]+/"' \
    | sed -E 's#href="/vault/([0-9]+\.[0-9]+\.[0-9]+)/"#\1#' | sort -V | tail -n 1)"
else
  version="${requested#v}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Vault version: ${version}" >&2
  exit 1
}

marker="${HOME:-/root}/.vault"
installed=
if [[ -f "${marker}" ]]; then
  installed="$(cat "${marker}")"
fi
if [[ "${installed}" == "${version}" ]]; then
  echo "Vault ${version} is already installed; nothing to do."
  exit 0
fi

case "$(uname -m)" in
x86_64) target="amd64" ;;
aarch64 | arm64) target="arm64" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="vault_${version}_linux_${target}.zip"
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "${base_url}/${version}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "${base_url}/${version}/vault_${version}_SHA256SUMS" -o "${tmpdir}/SHA256SUMS"

expected_line="$(grep " ${asset}$" "${tmpdir}/SHA256SUMS" | head -n 1)" || {
  echo "ERROR: no SHA256SUMS entry for ${asset}" >&2
  exit 1
}
printf '%s\n' "${expected_line}" >"${tmpdir}/vault.sha256"
(cd "${tmpdir}" && sha256sum -c --quiet vault.sha256) || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

mkdir -p "${tmpdir}/extract"
unzip -o -q "${tmpdir}/${asset}" -d "${tmpdir}/extract"
binary="${tmpdir}/extract/vault"
[[ -x "${binary}" ]] || {
  echo "ERROR: vault binary missing from ${asset}" >&2
  exit 1
}
actual_version="$("${binary}" version)" || {
  echo "ERROR: downloaded vault binary does not run" >&2
  exit 1
}
[[ "${actual_version}" == *"Vault v${version}"* ]] || {
  echo "ERROR: downloaded binary reports '${actual_version}', expected Vault v${version}" >&2
  exit 1
}

# Download, checksum verification, and the version smoke test are complete
# and the running service is untouched until here. Stop it only for the
# binary swap, and restart it on any failure after the stop (EXIT trap) so
# a failed update leaves the previous binary serving instead of a stopped
# service. The service comes back sealed; an operator unseals it.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start vault 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

install -m 0755 "${binary}" "/usr/local/bin/vault.new"
was_active=0
if systemctl is-active --quiet vault 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop vault
fi
mv -f "/usr/local/bin/vault.new" "/usr/local/bin/vault"
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start vault
  service_stopped=0
fi
echo "${version}" >"${marker}"
echo "Installed Vault ${version}"
EOF
chmod +x /usr/local/bin/vault-update
msg_ok "Created Vault Updater"

msg_info "Creating Vault User"
if ! id vault >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /opt/vault --shell /usr/sbin/nologin vault
fi
mkdir -p /etc/vault.d/tls /opt/vault/data
chown vault:vault /opt/vault
chown -R vault:vault /opt/vault/data
chmod 0750 /opt/vault /opt/vault/data
chown root:vault /etc/vault.d /etc/vault.d/tls
chmod 0750 /etc/vault.d /etc/vault.d/tls
msg_ok "Created Vault User"

msg_info "Installing Vault"
$STD /usr/local/bin/vault-update "${var_vault_version:-2.2.2}"
msg_ok "Installed Vault"

msg_info "Creating Server Config"
# Production mode (never -dev): Vault starts sealed after every restart
# and an operator must initialize it once and unseal it after each start.
# This installer never does either and never sees unseal keys or tokens.
cat <<'EOF' >/etc/vault.d/vault.hcl
# HashiCorp Vault — production configuration (never run with -dev).
# Vault starts sealed after every restart; an operator must run
# 'vault operator init' once and 'vault operator unseal' after each start.

storage "file" {
  path = "/opt/vault/data"
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  tls_cert_file   = "/etc/vault.d/tls/vault-cert.pem"
  tls_key_file    = "/etc/vault.d/tls/vault-key.pem"
  tls_min_version = "tls12"
}

# LXC containers normally cannot grant CAP_IPC_LOCK, so mlock is off.
disable_mlock = true

ui = true
EOF
chown root:vault /etc/vault.d/vault.hcl
chmod 0640 /etc/vault.d/vault.hcl
msg_ok "Created Server Config"

msg_info "Creating TLS Certificate"
# Self-signed certificate so the TLS listener works out of the box.
# Replace vault-cert.pem/vault-key.pem with a real certificate for your
# hostname before exposing Vault beyond your LAN.
san="IP:127.0.0.1,DNS:localhost"
container_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
if [[ "${container_ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  san="${san},IP:${container_ip}"
fi
$STD openssl req -x509 -newkey rsa:2048 -nodes -days 825 \
  -keyout /etc/vault.d/tls/vault-key.pem \
  -out /etc/vault.d/tls/vault-cert.pem \
  -subj "/CN=vault" -addext "subjectAltName=${san}"
chown vault:vault /etc/vault.d/tls/vault-key.pem /etc/vault.d/tls/vault-cert.pem
chmod 0600 /etc/vault.d/tls/vault-key.pem
chmod 0644 /etc/vault.d/tls/vault-cert.pem
msg_ok "Created TLS Certificate"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/vault.service
[Unit]
Description=HashiCorp Vault secrets engine
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=vault
Group=vault
ExecStart=/usr/local/bin/vault server -config=/etc/vault.d/vault.hcl
Restart=on-failure
RestartSec=5
ReadWritePaths=/opt/vault/data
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
$STD systemctl enable --now vault
msg_ok "Created Service"

msg_info "Waiting for Vault Listener"
# Vault in production mode starts sealed and listens on 8200 (TLS)
# immediately after startup. Poll the listener with a raw TCP probe so
# a service that failed to bind fails the install loudly here instead
# of leaving a container whose health probe finds no listener. A TCP
# connect needs no credentials and works while Vault is sealed.
vault_ready=""
for _ in $(seq 1 30); do
  if (exec 3<>/dev/tcp/127.0.0.1/8200) 2>/dev/null; then
    vault_ready="yes"
    break
  fi
  sleep 2
done
if [[ -z "${vault_ready}" ]]; then
  msg_error "Vault did not listen on port 8200 within 60s - check: journalctl -u vault -n 100"
  exit 1
fi
msg_ok "Vault Listener Ready"

motd_ssh
customize
cleanup_lxc

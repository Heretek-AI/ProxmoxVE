#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.consul.io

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

msg_info "Creating Consul Updater"
cat <<'EOF' >/usr/local/bin/consul-update
#!/usr/bin/env bash
# Downloads the official HashiCorp Consul release zip from
# releases.hashicorp.com, verifies it against the published SHA256SUMS,
# and installs the binary to /usr/local/bin/consul.
# Usage: consul-update [latest | X.Y.Z]
set -euo pipefail

requested="${1:-latest}"
base_url="https://releases.hashicorp.com/consul"

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "${base_url}/" | grep -oE 'href="/consul/[0-9]+\.[0-9]+\.[0-9]+/"' \
    | sed -E 's#href="/consul/([0-9]+\.[0-9]+\.[0-9]+)/"#\1#' | sort -V | tail -n 1)"
else
  version="${requested#v}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Consul version: ${version}" >&2
  exit 1
}

marker="${HOME:-/root}/.consul"
installed=""
if [[ -f "${marker}" ]]; then
  installed="$(cat "${marker}")"
fi
if [[ "${installed}" == "${version}" ]]; then
  echo "Consul ${version} is already installed; nothing to do."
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

asset="consul_${version}_linux_${target}.zip"
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "${base_url}/${version}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "${base_url}/${version}/consul_${version}_SHA256SUMS" -o "${tmpdir}/SHA256SUMS"

expected_line="$(grep " ${asset}$" "${tmpdir}/SHA256SUMS" | head -n 1)" || {
  echo "ERROR: no SHA256SUMS entry for ${asset}" >&2
  exit 1
}
printf '%s\n' "${expected_line}" >"${tmpdir}/consul.sha256"
(cd "${tmpdir}" && sha256sum -c --quiet consul.sha256) || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

mkdir -p "${tmpdir}/extract"
unzip -o -q "${tmpdir}/${asset}" -d "${tmpdir}/extract"
binary="${tmpdir}/extract/consul"
[[ -x "${binary}" ]] || {
  echo "ERROR: consul binary missing from ${asset}" >&2
  exit 1
}
actual_version="$("${binary}" version)" || {
  echo "ERROR: downloaded consul binary does not run" >&2
  exit 1
}
[[ "${actual_version}" == *"Consul v${version}"* ]] || {
  echo "ERROR: downloaded binary reports '${actual_version}', expected Consul v${version}" >&2
  exit 1
}

# Download, checksum verification, and the version smoke test are complete
# and the running service is untouched until here. Stop it only for the
# binary swap, and restart it on any failure after the stop (EXIT trap) so
# a failed update leaves the previous binary serving instead of a stopped
# service. Data in /opt/consul/data and the configuration in
# /etc/consul.d are never touched by this helper.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start consul 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

install -m 0755 "${binary}" "/usr/local/bin/consul.new"
was_active=0
if systemctl is-active --quiet consul 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop consul
fi
mv -f "/usr/local/bin/consul.new" "/usr/local/bin/consul"
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start consul
  service_stopped=0
fi
echo "${version}" >"${marker}"
echo "Installed Consul ${version}"
EOF
chmod +x /usr/local/bin/consul-update
msg_ok "Created Consul Updater"

msg_info "Creating Consul User"
if ! id consul >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /opt/consul --shell /usr/sbin/nologin consul
fi
mkdir -p /etc/consul.d /opt/consul/data
chown consul:consul /opt/consul
chown -R consul:consul /opt/consul/data
chmod 0750 /opt/consul /opt/consul/data
chown root:consul /etc/consul.d
chmod 0750 /etc/consul.d
msg_ok "Created Consul User"

msg_info "Installing Consul"
$STD /usr/local/bin/consul-update "${var_consul_version:-2.1.1}"
msg_ok "Installed Consul"

msg_info "Creating Server Config"
# Single-node server (never -dev): Raft state persists in
# /opt/consul/data across restarts. ACLs are enabled with a
# deny-by-default policy, so the anonymous token can do nothing until
# the operator bootstraps the first admin token (see the frontend
# notes). The gossip encryption key lives in its own mode-0600 file
# (encrypt.hcl) so it can be rotated without editing the server
# config; it is generated at install, never printed, and backed up
# with /etc/consul.d.
cat <<'EOF' >/etc/consul.d/server.hcl
# HashiCorp Consul — single-node server configuration (never run with -dev).

server = true
bootstrap_expect = 1

data_dir = "/opt/consul/data"

# {{ GetPrivateIP }} resolves to the container's primary private IPv4 at
# startup; the HTTP/DNS/gRPC listeners additionally bind 0.0.0.0 via
# client_addr so the UI (8500) is reachable on the LAN.
bind_addr = "{{ GetPrivateIP }}"
advertise_addr = "{{ GetPrivateIP }}"
client_addr = "0.0.0.0"

ui_config {
  enabled = true
}

acl {
  enabled = true
  default_policy = "deny"
  enable_token_persistence = true
}

# Consul ports (only override what differs from the defaults):
#   8300 server (Raft, TCP)      8301 serf LAN gossip (TCP+UDP)
#   8302 serf WAN gossip (TCP+UDP, unused single-node)
#   8500 HTTP API/UI (TCP)       8501 HTTPS API (disabled, see notes)
#   8502 gRPC (TCP)              8600 DNS (TCP/UDP)
ports {
  https = -1
}
EOF
chown root:consul /etc/consul.d/server.hcl
chmod 0640 /etc/consul.d/server.hcl
msg_ok "Created Server Config"

msg_info "Creating Gossip Encryption Key"
# Generated locally with 'consul keygen', stored only in a mode-0600
# file, and never printed to the install log or the host output.
# Rotate it with 'consul keyring' (add the new key, restart/reload
# every node, then remove the old key) — see the frontend notes.
if [[ ! -s /etc/consul.d/encrypt.hcl ]]; then
  gossip_key="$(/usr/local/bin/consul keygen)"
  [[ "${gossip_key}" =~ ^[A-Za-z0-9+/]{43}=$ ]] || {
    msg_error "Generated gossip key has an unexpected shape; refusing to write it."
    exit 1
  }
  printf 'encrypt = "%s"\n' "${gossip_key}" >/etc/consul.d/encrypt.hcl
  unset gossip_key
fi
chown root:consul /etc/consul.d/encrypt.hcl
chmod 0600 /etc/consul.d/encrypt.hcl
msg_ok "Created Gossip Encryption Key"

msg_info "Validating Configuration"
$STD /usr/local/bin/consul validate /etc/consul.d
msg_ok "Validated Configuration"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/consul.service
[Unit]
Description=HashiCorp Consul service discovery and configuration
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=consul
Group=consul
ExecStart=/usr/local/bin/consul agent -config-dir=/etc/consul.d
ExecReload=/usr/local/bin/consul reload
Restart=on-failure
RestartSec=5
ReadWritePaths=/opt/consul/data
CapabilityBoundingSet=
AmbientCapabilities=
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
$STD systemctl enable --now consul
msg_ok "Created Service"

msg_info "Waiting for Consul Leader"
# Single-node bootstrap takes a few seconds. Poll the unauthenticated
# leader endpoint (status/leader is readable without a token) until
# this node elects itself; fail loudly instead of claiming success
# for a service that never came up.
leader=""
for _ in $(seq 1 30); do
  leader="$(curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8500/v1/status/leader 2>/dev/null || true)"
  if [[ -n "${leader}" && "${leader}" != '""' ]]; then
    break
  fi
  sleep 2
done
if [[ -z "${leader}" || "${leader}" == '""' ]]; then
  msg_error "Consul did not elect a leader within 60s - check: journalctl -u consul -n 100"
  exit 1
fi
msg_ok "Consul Leader Elected"

motd_ssh
customize
cleanup_lxc

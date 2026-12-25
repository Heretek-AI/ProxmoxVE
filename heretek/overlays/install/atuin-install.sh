#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/atuinsh/atuin

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
# Unattended installs must never block on a prompt: debconf, needrestart
# and apt-listchanges stay non-interactive even if the caller did not
# export these (the factory harness runs with stdin=/dev/null).
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export APT_LISTCHANGES_FRONTEND=none
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq </dev/null
msg_ok "Installed Dependencies"

# Optional prompt. Installer scripts run via lxc-attach with stdin
# inherited from the caller; non-interactive runs (stdin is not a TTY,
# e.g. </dev/null in CI) must not read from stdin at all, so only prompt
# at a real terminal. An exported var_open_registration is always
# honoured; otherwise the secure default ("no") applies.
if [[ -z "${var_open_registration:-}" ]] && [ -t 0 ]; then
  read -r -t 60 -p "${TAB3}Open registration (allow anyone to create an account)? [y/N]: " var_open_registration || true
fi
var_open_registration="${var_open_registration:-no}"
case "${var_open_registration,,}" in
y | yes | true | 1) open_registration="true" ;;
*) open_registration="false" ;;
esac

msg_info "Creating Atuin Updater"
cat <<'EOF' >/usr/local/bin/atuin-update
#!/usr/bin/env bash
# Downloads the official Atuin server release, verifies its published
# SHA-256 checksum, and installs the binary to /opt/atuin/atuin-server.
# Usage: atuin-update [latest | vX.Y.Z]
set -euo pipefail

# Never consume stdin: this updater runs from install/update scripts
# whose stdin may be /dev/null or a pipe. Detach stdin so no download,
# checksum, extraction or service command can block on (or swallow)
# terminal input.
exec </dev/null

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/atuinsh/atuin/releases/latest | jq -r '.tag_name')"
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Atuin release tag: ${tag}" >&2
  exit 1
}

case "$(uname -m)" in
x86_64) target="x86_64-unknown-linux-gnu" ;;
aarch64 | arm64) target="aarch64-unknown-linux-gnu" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="atuin-server-${target}.tar.gz"
base_url="https://github.com/atuinsh/atuin/releases/download/${tag}"

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "${base_url}/${asset}.sha256" -o "${tmpdir}/${asset}.sha256"

(cd "${tmpdir}" && sha256sum -c --quiet "${asset}.sha256") || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

mkdir -p "${tmpdir}/extract" /opt/atuin
tar -xzf "${tmpdir}/${asset}" -C "${tmpdir}/extract"
binary="${tmpdir}/extract/atuin-server-${target}/atuin-server"
[[ -x "${binary}" ]] || {
  echo "ERROR: atuin-server binary missing from ${asset}" >&2
  exit 1
}

# Download and SHA-256 verification are complete and the running service
# is untouched until here. Stop it only for the binary swap, and restart
# it on any failure after the stop (EXIT trap) so a failed update leaves
# the previous binary serving instead of a stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start atuin 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

install -m 0755 "${binary}" "/opt/atuin/atuin-server.new"
was_active=0
if systemctl is-active --quiet atuin 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop atuin
fi
mv -f "/opt/atuin/atuin-server.new" "/opt/atuin/atuin-server"
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start atuin
  service_stopped=0
fi
echo "${tag#v}" >"${HOME:-/root}/.atuin"
echo "Installed Atuin server ${tag}"
EOF
chmod +x /usr/local/bin/atuin-update
msg_ok "Created Atuin Updater"

msg_info "Installing Atuin Server"
$STD /usr/local/bin/atuin-update "${var_atuin_version:-latest}" </dev/null
msg_ok "Installed Atuin Server"

msg_info "Creating Atuin User"
if ! id atuin >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/atuin --shell /usr/sbin/nologin atuin
fi
mkdir -p /etc/atuin /var/lib/atuin
chown atuin:atuin /var/lib/atuin
chmod 0750 /var/lib/atuin
msg_ok "Created Atuin User"

msg_info "Creating Server Config"
cat <<EOF >/etc/atuin/server.toml
host = "0.0.0.0"
port = 8888
open_registration = ${open_registration}
db_uri = "sqlite:///var/lib/atuin/atuin.db"
EOF
chmod 0644 /etc/atuin/server.toml
msg_ok "Created Server Config"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/atuin.service
[Unit]
Description=Atuin shell history sync server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=atuin
Group=atuin
Environment=ATUIN_CONFIG_DIR=/etc/atuin
ExecStart=/opt/atuin/atuin-server start
WorkingDirectory=/var/lib/atuin
Restart=on-failure
RestartSec=5
ReadWritePaths=/etc/atuin /var/lib/atuin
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
$STD systemctl daemon-reload </dev/null
$STD systemctl enable --now atuin </dev/null
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

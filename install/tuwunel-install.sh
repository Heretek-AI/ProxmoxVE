#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/matrix-construct/tuwunel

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
  zstd
msg_ok "Installed Dependencies"

# The public Matrix server_name is recorded in the database on first
# start and cannot be changed afterwards. Prefer an exported var
# (var_server_name) or answer the prompt; never guess one silently.
if [[ -z "${var_server_name:-}" ]]; then
  echo "${TAB3}Tuwunel needs a public server_name (example: matrix.example.com)."
  echo "${TAB3}It is recorded on first start and cannot be changed later."
  read -r -p "${TAB3}Server name: " var_server_name
fi
[[ -n "${var_server_name:-}" ]] || {
  msg_error "server_name is required; set var_server_name or answer the prompt"
  exit 1
}
# Refuse anything that cannot be a TOML string or a Matrix domain part.
if [[ ! "$var_server_name" =~ ^[A-Za-z0-9._-]+(:[0-9]+)?$ ]] || [[ "$var_server_name" == *..* ]]; then
  msg_error "Invalid server_name: ${var_server_name}"
  exit 1
fi

# Downloads a Tuwunel release asset for this CPU, verifies it against the
# release SHA256SUMS, and installs the binary to /opt/tuwunel/tuwunel.
# Args: <version-tag, e.g. v2.1.0>
tuwunel_install_release() {
  local tag="$1"
  local arch micro asset url sums_url tmpdir
  case "$(uname -m)" in
  x86_64 | amd64)
    arch="x86_64"
    # v1 is the portable baseline; use a higher microarchitecture level
    # only when the CPU advertises it.
    if grep -q -m1 -E '\bavx512f\b' /proc/cpuinfo 2>/dev/null; then
      micro="v3"
    elif grep -q -m1 -E '\bavx2\b' /proc/cpuinfo 2>/dev/null; then
      micro="v2"
    else
      micro="v1"
    fi
    ;;
  aarch64 | arm64)
    arch="aarch64"
    micro="v8"
    ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    return 1
    ;;
  esac

  asset="${tag}-release-default-${arch}-${micro}-linux-gnu-tuwunel.zst"
  url="https://github.com/matrix-construct/tuwunel/releases/download/${tag}/${asset}"
  sums_url="https://github.com/matrix-construct/tuwunel/releases/download/${tag}/SHA256SUMS"

  tmpdir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '${tmpdir}'" RETURN

  msg_info "Downloading ${asset}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    -o "${tmpdir}/${asset}" "$url" || return 1
  msg_ok "Downloaded ${asset}"

  msg_info "Verifying ${asset} against SHA256SUMS"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${tmpdir}/SHA256SUMS" "$sums_url" || return 1
  # Fail closed: no matching entry or a checksum mismatch refuses install.
  grep -F "  ${asset}" "${tmpdir}/SHA256SUMS" >"${tmpdir}/expected" || {
    msg_error "No SHA256SUMS entry for ${asset}"
    return 1
  }
  (cd "$tmpdir" && sha256sum -c --quiet expected) || {
    msg_error "SHA256 mismatch for ${asset} - refusing to install"
    return 1
  }
  msg_ok "Verified ${asset}"

  msg_info "Installing Tuwunel ${tag}"
  mkdir -p /opt/tuwunel
  # The .zst asset is a single raw ELF binary, not an archive.
  zstd -d -f "${tmpdir}/${asset}" -o /opt/tuwunel/tuwunel.new || return 1
  chmod +x /opt/tuwunel/tuwunel.new
  mv /opt/tuwunel/tuwunel.new /opt/tuwunel/tuwunel
  msg_ok "Installed Tuwunel ${tag}"
}

msg_info "Installing Tuwunel"
RELEASE=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 https://api.github.com/repos/matrix-construct/tuwunel/releases/latest | jq -r '.tag_name')
[[ -n "$RELEASE" && "$RELEASE" != "null" ]] || {
  msg_error "Could not read the latest Tuwunel release"
  exit 1
}
tuwunel_install_release "$RELEASE"
msg_ok "Installed Tuwunel ${RELEASE}"

# /usr/bin/update calls this: re-downloads the latest release, verifies
# it against SHA256SUMS, swaps the binary, and restarts the service.
# Config and data are left untouched.
{
  cat <<'HDR'
#!/usr/bin/env bash
set -euo pipefail
msg_info() { echo "==> $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
HDR
  declare -f tuwunel_install_release
  cat <<'MAIN'
LATEST=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 https://api.github.com/repos/matrix-construct/tuwunel/releases/latest | jq -r '.tag_name')
[[ -n "$LATEST" && "$LATEST" != "null" ]] || { msg_error "Could not read latest Tuwunel release"; exit 1; }
echo "Updating Tuwunel -> ${LATEST}"
systemctl stop tuwunel 2>/dev/null || true
tuwunel_install_release "$LATEST"
systemctl start tuwunel
echo "Tuwunel ${LATEST} installed"
MAIN
} >/usr/local/bin/tuwunel-update
chmod +x /usr/local/bin/tuwunel-update

msg_info "Creating Tuwunel user"
if ! id -u tuwunel >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/tuwunel --shell /usr/sbin/nologin tuwunel
fi
msg_ok "Created Tuwunel user"

msg_info "Configuring Tuwunel"
mkdir -p /etc/tuwunel /var/lib/tuwunel
# Upstream defaults: HTTP on port 8008 (no TLS). Remote homeservers
# dial port 8448 on server_name, so a reverse proxy (or /.well-known
# delegation) must answer there for federation. See the frontend notes.
cat >/etc/tuwunel/tuwunel.toml <<EOF
[global]
server_name = "${var_server_name}"
database_path = "/var/lib/tuwunel"

[global.http.listen]
address = ["0.0.0.0"]
port = 8008

[global.registration]
enable = true
token_file = "/etc/tuwunel/.registration_token"
EOF
# Static registration token (first account to register becomes admin).
# Edit or rotate it before handing out the token; empty = registration
# falls back to first-user-only. The file is mode 600, owner tuwunel.
openssl rand -hex 24 >/etc/tuwunel/.registration_token 2>/dev/null || true
chmod 600 /etc/tuwunel/.registration_token 2>/dev/null || true
chown tuwunel:tuwunel /etc/tuwunel/.registration_token 2>/dev/null || true
chmod 600 /etc/tuwunel/tuwunel.toml
chown -R tuwunel:tuwunel /var/lib/tuwunel /opt/tuwunel
chmod 755 /opt/tuwunel /opt/tuwunel/tuwunel
msg_ok "Configured Tuwunel"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/tuwunel.service
[Unit]
Description=Tuwunel Matrix homeserver
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=tuwunel
Group=tuwunel
WorkingDirectory=/var/lib/tuwunel
Environment=TUWUNEL_CONFIG=/etc/tuwunel/tuwunel.toml
ExecStart=/opt/tuwunel/tuwunel --config /etc/tuwunel/tuwunel.toml
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/tuwunel
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q tuwunel
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

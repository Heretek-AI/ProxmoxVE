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
# for this release, so the download is TLS-only from GitHub and the
# deployer below verifies the result is an ELF binary that does not
# report a different version before installing it. Re-verify before
# bumping: compare the download against the SHA-256 values documented
# on the PR for this pin.
SIMPLEX_VERSION="v7.2.0"
SIMPLEX_RELEASE="https://github.com/simplex-chat/simplexmq/releases/download/${SIMPLEX_VERSION}"
SIMPLEX_SCRIPTS="https://raw.githubusercontent.com/simplex-chat/simplexmq/${SIMPLEX_VERSION}/scripts/main"

# simplex-xftp-server-deploy downloads an xftp-server release binary,
# verifies it (ELF + reported version sanity check) and only then stops
# the service, swaps the binary atomically and starts the service again.
# On any failure after the swap point it restores the previous binary
# and restarts it, so a failed update never leaves the service down.
# Updates run it with the new release tag from check_for_gh_release.
cat <<'EOF' >/usr/local/bin/simplex-xftp-server-deploy
#!/usr/bin/env bash
set -euo pipefail

version="${1:?usage: simplex-xftp-server-deploy <version>}"
version="${version#v}"
version="v${version}"

case "$(uname -m)" in
  x86_64 | amd64) arch_suffix="x86-64" ;;
  aarch64 | arm64) arch_suffix="aarch64" ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

asset="xftp-server-ubuntu-24_04-${arch_suffix}"
url="https://github.com/simplex-chat/simplexmq/releases/download/${version}/${asset}"
dest="/opt/simplexmq/xftp-server"

tmp="$(mktemp -d)"
backup="${tmp}/xftp-server.backup"
swapped=0
installed=0

# Restore availability on any failure after the swap started: put the
# previous binary back (or remove the new one if none existed) and
# restart the service with it. Nothing before the swap touches the
# running installation.
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 && "${swapped}" -eq 1 ]]; then
    if [[ -f "${backup}" ]]; then
      install -m 0755 "${backup}" "${dest}"
    else
      rm -f "${dest}"
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ "${installed}" -eq 1 ]]; then
      systemctl start xftp-server 2>/dev/null || true
    fi
  fi
  rm -rf "${tmp}" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

echo "Downloading ${asset} (${version})"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  --remove-on-error -o "${tmp}/${asset}" "${url}"

file "${tmp}/${asset}" | grep -q "ELF" || {
  echo "Downloaded ${asset} is not an ELF binary; refusing to install" >&2
  exit 1
}
chmod +x "${tmp}/${asset}"

# Sanity check: the binary must not report a different version than the
# one requested. Upstream publishes no checksums, so this guards against
# a wrong/corrupt asset being swapped in.
reported="$("${tmp}/${asset}" --version 2>&1 | head -n 1 || true)"
if [[ -n "${reported}" && "${reported}" != *"${version#v}"* ]]; then
  echo "Downloaded binary reports '${reported}', expected ${version}; refusing to install" >&2
  exit 1
fi

mkdir -p "$(dirname "${dest}")"
if [[ -e "${dest}" ]]; then
  cp -a "${dest}" "${backup}"
fi

# Stop before the swap only when the service actually exists (it does on
# updates; on first install the units are created afterwards).
have_unit=0
if command -v systemctl >/dev/null 2>&1 && systemctl cat xftp-server >/dev/null 2>&1; then
  have_unit=1
  systemctl stop xftp-server || true
fi

swapped=1
install -m 0755 "${tmp}/${asset}" "${dest}.tmp.$$"
mv -f "${dest}.tmp.$$" "${dest}"
installed=1

if [[ "${have_unit}" -eq 1 ]]; then
  systemctl start xftp-server
fi

echo "${version}" >"${HOME:-/root}/.simplex-xftp-server"
EOF
chmod +x /usr/local/bin/simplex-xftp-server-deploy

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

# Dedicated system user (upstream creates a separate `xftp` system user).
msg_info "Creating XFTP User"
id -u xftp >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin xftp
msg_ok "Created XFTP User"

msg_info "Installing SimpleX XFTP Server ${SIMPLEX_VERSION}"
install -d -m 0755 /opt/simplexmq
$STD /usr/local/bin/simplex-xftp-server-deploy "${SIMPLEX_VERSION}"
msg_ok "Installed SimpleX XFTP Server ${SIMPLEX_VERSION}"

# Upstream helper script kept verbatim for the systemd ExecStopPost
# backup hook. Upstream's own updater hard-rejects non-Ubuntu releases,
# so the update path here is the pinned re-download deployer above.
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
ln -sf /opt/simplexmq/xftp-server /usr/local/bin/xftp-server
msg_ok "Installed SimpleX XFTP Server Helper"

msg_info "Creating Directories"
install -d -m 0755 /etc/opt/simplex-xftp /var/opt/simplex-xftp /srv/xftp
chown -R xftp:xftp /etc/opt/simplex-xftp /var/opt/simplex-xftp /srv/xftp
msg_ok "Created Directories"

# The server FQDN is baked into the self-signed TLS certificate CN at
# init and printed in the server address clients must use. Prompt for
# it (or take var_simplex_fqdn) and fall back to the container IP when
# unattended.
SIMPLEX_FQDN="${var_simplex_fqdn:-}"
if [[ -z "$SIMPLEX_FQDN" ]]; then
  read -rp "${TAB3}Enter the server FQDN or IP for the TLS certificate (e.g. xftp.example.com): " SIMPLEX_FQDN || SIMPLEX_FQDN=""
fi
if [[ -z "$SIMPLEX_FQDN" ]]; then
  SIMPLEX_FQDN="${IP:-127.0.0.1}"
  msg_warn "No FQDN given; using ${SIMPLEX_FQDN}. Re-init with a public FQDN before exposing the server."
fi
if [[ ! "$SIMPLEX_FQDN" =~ ^[A-Za-z0-9._-]+$ ]]; then
  msg_error "Invalid FQDN/IP: ${SIMPLEX_FQDN}"
  exit 1
fi

# XFTP storage quota for uploaded (encrypted) files. Default keeps a
# small slice of the 4 GB disk free; enlarge the disk or edit
# file-server.ini afterwards for public relays.
SIMPLEX_XFTP_QUOTA="${var_simplex_xftp_quota:-2gb}"
if [[ ! "$SIMPLEX_XFTP_QUOTA" =~ ^[0-9]+(gb|mb)$ ]]; then
  msg_warn "Invalid quota '${SIMPLEX_XFTP_QUOTA}', falling back to 2gb."
  SIMPLEX_XFTP_QUOTA="2gb"
fi

msg_info "Initializing SimpleX XFTP Server"
if [[ ! -f /etc/opt/simplex-xftp/file-server.ini ]]; then
  su -s /bin/sh xftp -c "/opt/simplexmq/xftp-server init -l --fqdn ${SIMPLEX_FQDN} -p /srv/xftp -q ${SIMPLEX_XFTP_QUOTA}"
fi
msg_ok "Initialized SimpleX XFTP Server"

msg_info "Creating Service"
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
systemctl enable -q --now xftp-server ||
  msg_warn "Service installed but failed to start; check journalctl -u xftp-server."
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

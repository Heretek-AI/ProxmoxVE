#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/r-smith/deceptifeed

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release (MIT). The SHA-256 values below are the digests
# GitHub publishes for the release assets; the download is verified against
# the matching one before anything is extracted or executed. Never pipe the
# tarball or an install script straight into a shell. Keep the version and
# hashes in sync with ct/deceptifeed.sh.
DF_VERSION="0.69.0"
DF_INSPATH="/opt/deceptifeed"

case "$(uname -m)" in
x86_64 | amd64)
  DF_ASSET="deceptifeed_${DF_VERSION}_linux_x64.tar.gz"
  DF_SHA256="0c0c4be9ca06a238601fad4b0efa77dc4a6c27f84a499fd23b6c6b637c3b3529"
  ;;
aarch64 | arm64)
  DF_ASSET="deceptifeed_${DF_VERSION}_linux_ARM64.tar.gz"
  DF_SHA256="f0e506469ace19af18c4c3506236c94672d3daef482d616b31b0b5ac2f7e9db3"
  ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac
DF_TARBALL_URL="https://github.com/r-smith/deceptifeed/releases/download/v${DF_VERSION}/${DF_ASSET}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  libcap2-bin
msg_ok "Installed Dependencies"

msg_info "Installing Deceptifeed v${DF_VERSION}"
DF_WORKDIR="$(mktemp -d)"
DF_TARBALL="${DF_WORKDIR}/${DF_ASSET}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  "${DF_TARBALL_URL}" -o "${DF_TARBALL}"
echo "${DF_SHA256}  ${DF_TARBALL}" | sha256sum -c --quiet - || {
  msg_error "The Deceptifeed tarball does not match its pinned SHA-256"
  rm -rf "${DF_WORKDIR}"
  exit 1
}
tar -xzf "${DF_TARBALL}" -C "${DF_WORKDIR}"
rm -f "${DF_TARBALL}"
# The official installer creates the low-privilege deceptifeed system user,
# installs the binary and default config under /opt/deceptifeed, applies
# cap_net_bind_service to the binary, and registers + starts the deceptifeed
# systemd unit (User=deceptifeed, ExecStart=/opt/deceptifeed/bin/deceptifeed
# -config /opt/deceptifeed/etc/config.xml). --yes auto-confirms the upgrade
# prompt when an existing installation is detected.
(cd "${DF_WORKDIR}/deceptifeed" && ./install.sh --yes)
rm -rf "${DF_WORKDIR}"
if [[ ! -x "${DF_INSPATH}/bin/deceptifeed" ]]; then
  msg_error "Deceptifeed is not installed at ${DF_INSPATH}"
  exit 1
fi
if ! id -u deceptifeed >/dev/null 2>&1; then
  msg_error "The deceptifeed service user was not created"
  exit 1
fi
msg_ok "Installed Deceptifeed v${DF_VERSION}"

msg_info "Waiting for Threat Feed"
feed_ready=0
for _ in $(seq 1 30); do
  if (exec 3<>/dev/tcp/127.0.0.1/9000) 2>/dev/null; then
    feed_ready=1
    break
  fi
  sleep 2
done
if [[ "${feed_ready}" != "1" ]]; then
  msg_error "Threat feed did not become ready on port 9000"
  exit 1
fi
msg_ok "Threat Feed Ready on Port 9000"

motd_ssh
customize
cleanup_lxc

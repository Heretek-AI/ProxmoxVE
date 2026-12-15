#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.packetfence.com/ | https://www.packetfence.org/doc/PacketFence_Installation_Guide.html

# The VM build runs this script under virt-customize, whose /dev has no stdin
# or fd links, and the core helpers source through them.
[[ -e /dev/fd ]] || ln -s /proc/self/fd /dev/fd
[[ -e /dev/stdin ]] || ln -s /proc/self/fd/0 /dev/stdin
[[ -e /dev/stdout ]] || ln -s /proc/self/fd/1 /dev/stdout
[[ -e /dev/stderr ]] || ln -s /proc/self/fd/2 /dev/stderr
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

export DEBIAN_FRONTEND=noninteractive

# PacketFence 15.2 publishes packages for RHEL 8 and Debian 12 (bookworm)
# only, on x86_64. Fail loudly on anything else instead of half-installing
# against the wrong distribution release.
. /etc/os-release
if [[ "${ID:-}" != "debian" || "${VERSION_ID:-}" != "12" ]]; then
  msg_error "PacketFence 15.2 requires Debian 12 (bookworm); found ${ID:-unknown} ${VERSION_ID:-unknown}"
  exit 1
fi
if [[ "$(dpkg --print-architecture)" != "amd64" ]]; then
  msg_error "PacketFence supports x86_64 (amd64) only"
  exit 1
fi

msg_info "Preparing System (upstream Debian 12 prerequisites)"
# Upstream: PacketFence "will not work properly if AppArmor is enabled".
# Disabling (not masking) follows the Installation Guide; in the VM build
# this takes effect at first boot because no service manager runs offline.
systemctl disable --now apparmor 2>/dev/null || true
# Upstream: replace a resolvconf-managed /etc/resolv.conf with a static file.
# A regular file (not a symlink) is left untouched.
if [[ -L /etc/resolv.conf ]]; then
  rm -f /etc/resolv.conf
  printf 'nameserver 8.8.8.8\n' >/etc/resolv.conf
fi
# Upstream: install headers for the running kernel. Under virt-customize
# `uname -r` is the appliance kernel, not the guest kernel, so take the
# newest module tree shipped in the guest rootfs (the guest kernel). On a
# normally booted system they are the same.
KERNEL_VERSION="$(ls /lib/modules 2>/dev/null | sort -V | tail -n 1)"
if [[ -z "$KERNEL_VERSION" ]]; then
  KERNEL_VERSION="$(uname -r)"
fi
$STD apt-get install -y "linux-headers-${KERNEL_VERSION}"
msg_ok "Prepared System"

msg_info "Installing PacketFence Repository"
$STD apt-get install -y gnupg sudo curl
install -d /etc/apt/keyrings
PF_GPG_KEY="$(mktemp)"
curl -fsSL https://inverse.ca/downloads/GPG_PUBLIC_KEY -o "$PF_GPG_KEY"
gpg --batch --yes --dearmor -o /etc/apt/keyrings/packetfence.gpg "$PF_GPG_KEY"
rm -f "$PF_GPG_KEY"
printf 'deb [signed-by=/etc/apt/keyrings/packetfence.gpg] https://inverse.ca/downloads/PacketFence/debian/15.2 bookworm bookworm\n' >/etc/apt/sources.list.d/packetfence.list
$STD apt-get update
msg_ok "Installed PacketFence Repository"

msg_info "Installing PacketFence"
$STD apt-get install -y packetfence
msg_ok "Installed PacketFence"

if [[ "${DEPLOY_TARGET:-}" == "vm" ]]; then
  msg_info "Installing QEMU Guest Agent"
  $STD apt-get install -y qemu-guest-agent
  systemctl enable qemu-guest-agent 2>/dev/null || true
  msg_ok "Installed QEMU Guest Agent"
fi

# The packetfence package enables its own units via systemd maintainer
# scripts. Reload defensively; under virt-customize there is no service
# manager yet, so the units simply come up on first boot.
systemctl daemon-reload 2>/dev/null || true

motd_ssh
customize
cleanup_lxc

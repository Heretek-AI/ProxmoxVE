#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://archiveteam.org/ | https://github.com/ArchiveTeam/warrior4-vm/releases

# ArchiveTeam Warrior is distributed as the complete Warrior 4 VM appliance
# (custom Alpine guest managing Docker containers that run the grab
# scripts), not as a package installable into a Debian/Ubuntu guest.
# vm/archiveteam-warrior.sh imports the official pinned qcow2 appliance
# (clean network required, x86_64 only); there is no LXC or cloud-image
# install path to run this script through.
#
# This file is kept as the in-guest reference/documentation for what the
# appliance already contains and how it is operated, following the
# FUNCTIONS_FILE_PATH contract exactly like the other Heretek install
# scripts. It deliberately does NOT download or execute anything: running
# it inside a Debian guest would not produce a Warrior system, and the
# grab scripts must stay isolated container-in-VM rather than run
# directly on a host. Operations that belong to the appliance (choosing
# the downloader name and project in the web UI, hourly self-updates and
# container supervision, graceful shutdown) are documented here and in
# the VM script next steps.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
[[ -e /dev/fd ]] || ln -s /proc/self/fd /dev/fd
[[ -e /dev/stdin ]] || ln -s /proc/self/fd/0 /dev/stdin
[[ -e /dev/stdout ]] || ln -s /proc/self/fd/1 /dev/stdout
[[ -e /dev/stderr ]] || ln -s /proc/self/fd/2 /dev/stderr
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check

msg_info "ArchiveTeam Warrior is a VM appliance, not a Debian package"
msg_ok "Import the official Warrior 4 qcow2 appliance instead: vm/archiveteam-warrior.sh (pinned image, clean network required)"
msg_info "Web UI: <VM-IP>:8001 (plain HTTP; set your downloader name and pick a project on first boot)"
msg_info "Network: no VPN/proxy/Tor or DNS interception on the VM's traffic; unimpeded Quad9 DNS (9.9.9.9)"
msg_info "Updates: the appliance updates itself hourly and supervises its containers; do not tamper with Watchtower"
motd_ssh
customize
cleanup_lxc

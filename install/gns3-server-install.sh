#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gns3.com/ | https://github.com/GNS3/gns3-gui/releases

# GNS3 Server is distributed as the complete GNS3 VM KVM appliance image
# (gns3server, ubridge with its capability granted inside the appliance,
# Dynamips, QEMU/libvirt, VPCS and the gns3 system service), not as a
# package installable into a Debian/Ubuntu guest. vm/gns3-server.sh
# imports the official pinned GNS3.VM.KVM archive (host nested
# virtualization checked first); there is no LXC or cloud-image install
# path to run this script through.
#
# This file is kept as the in-guest reference/documentation for what the
# appliance already contains and how it is operated, following the
# FUNCTIONS_FILE_PATH contract exactly like the other Heretek install
# scripts. It deliberately does NOT download or execute anything: running
# it inside a Debian guest would not produce a GNS3 system, and claiming
# otherwise would be dishonest. Operations that belong to the appliance
# (enabling auth in gns3_server.conf, uploading operator-supplied
# IOS/appliance images, appliance updates) are documented here and in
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

msg_info "GNS3 Server is a VM appliance, not a Debian package"
msg_ok "Import the official GNS3 VM KVM appliance instead: vm/gns3-server.sh (pinned archive, nested virt required)"
msg_info "API: http://<VM-IP>:3080 (enable auth = True in gns3_server.conf [Server] before LAN exposure)"
msg_info "Port ranges for the operator firewall: TCP 3080, TCP 5000-10000 consoles, UDP 20000-30000 links"
msg_info "Images: upload your own licensed IOS/appliance images inside the VM; none are bundled"
motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openccu.de/ | https://github.com/OpenCCU/OpenCCU

# RaspberryMatic (renamed OpenCCU in release 3.83.6.20251025) is distributed
# as complete firmware images (OVA / disk images / OCI archives), not as a
# package installable into a Debian/Ubuntu guest. vm/raspberrymatic-vm.sh
# imports the official x86_64 OVA with `qm importovf`; there is no LXC or
# cloud-image install path to run this script through.
#
# This file is kept as the in-guest reference/documentation for what the
# appliance already contains and how it is operated, following the
# FUNCTIONS_FILE_PATH contract exactly like the other Heretek install
# scripts. It deliberately does NOT download or execute anything: running
# it inside a Debian guest would not produce an OpenCCU system, and
# claiming otherwise would be dishonest. Operations that belong to the
# appliance (firmware updates via the WebUI `*-ova.zip`, backups, radio
# module binding) are documented here and in the VM script's next-steps.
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

msg_info "RaspberryMatic/OpenCCU is a firmware appliance, not a Debian package"
msg_ok "Import the official OVA instead: vm/raspberrymatic-vm.sh (qm importovf)"
msg_info "WebUI: http://<VM-IP>/ (set the admin password on first run)"
msg_info "Radio: bind a Homematic USB module to the VM, or use an HB-RF-ETH LAN gateway"
msg_info "Updates: WebUI firmware update with the *-ova.zip asset (Settings -> Control Panel -> Central maintenance)"
motd_ssh
customize
cleanup_lxc

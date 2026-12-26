#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://opsi.org

APP="OPSI"
var_tags="${var_tags:-deployment;depot;pxe;clients}"
# Honest sizing: OPSI is a multi-service appliance (opsiconfd,
# MariaDB, Redis with the time-series module, Grafana, Samba and the
# PXE/TFTP services), not a web leaf. Upstream's floor is 2 CPU /
# 2 GB RAM, and upstream recommends at least 60 GB in /var/lib/opsi
# for production depots because boot images, OS installation media
# and OPSI products live there. This script therefore defaults to
# 2 CPU / 4 GB RAM / 64 GB disk; shrink var_disk only for a quick
# evaluation that will never hold real products.
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-64}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_opsi_fqdn: the FQDN clients, depots and PXE bootloaders must
# reach this server at (the TLS certificate is issued for it during
# the package-triggered opsiconfd setup). Set it before creating the
# container, give the container a static IP on a bridged vmbr, and
# make the FQDN resolve to that IP in DNS. Empty keeps the
# container hostname as-is, which is only honest for a first look.
# var_opsi_version pins the opsi-server-full metapackage version
# from the official OBS stable channel (empty tracks the channel
# candidate offered by apt after the index refresh; set an exact
# version such as 4.3.5.3-1 to pin it). /usr/bin/update passes it
# through the same way (empty there means latest on the channel).
# OPSI_EMPTY hoists the empty string so this script carries a
# single empty-literal definition (SonarCloud shell cleanliness).
OPSI_EMPTY=""
export var_opsi_fqdn="${var_opsi_fqdn:-$OPSI_EMPTY}"
export var_opsi_version="${var_opsi_version:-$OPSI_EMPTY}"

header_info "$APP"
variables
# Guarantee the slug matches install/opsi-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="opsi"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! command -v opsiconfd >/dev/null 2>&1 || [[ ! -x /usr/local/bin/opsi-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # opsi-update refreshes the OBS apt indexes first (failure leaves
  # the running stack untouched), snapshots the OPSI database,
  # /etc/opsi and the installed package versions to
  # /var/backups/opsi/<timestamp>, upgrades opsi-server-full from
  # the pinned OBS stable channel (or the exact version given),
  # restarts opsiconfd and gates on the HTTPS 4447 probe. On probe
  # failure it attempts an apt rollback to the recorded previous
  # package versions and says so honestly: database migrations run
  # by the new packages may not be reversible by a downgrade, in
  # which case the snapshot in /var/backups/opsi is the restore
  # point.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/opsi-update "${var_opsi_version:-$OPSI_EMPTY}"; then
    msg_error "Updating ${APP} failed (see output above; snapshots are under /var/backups/opsi). Check: journalctl -u opsiconfd -n 50"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Config server and WebGUI (HTTPS; the certificate is issued for this server's FQDN):${CL}"
if [[ -n "${var_opsi_fqdn:-$OPSI_EMPTY}" ]]; then
  echo -e "${TAB}${GATEWAY}${BGN}https://${var_opsi_fqdn}:4447${CL}"
else
  echo -e "${TAB}${GATEWAY}${BGN}https://${IP}:4447${CL}"
fi
echo -e "${INFO}${YW} Admin and database passwords were generated at install time into /root/opsi.creds (mode 0600, never printed). Log in as adminuser, then change the password (passwd and smbpasswd) after first login.${CL}"
echo -e "${INFO}${YW} Next steps the installer deliberately does not automate: upload the free OPSI Basic license file in the WebGUI or the desktop admin client, install the standard products you need, and create your clients. Without a license file the server runs but licensed features stay locked.${CL}"
echo -e "${INFO}${YW} PXE boot needs a host step this script cannot do for you: keep this container on a bridged vmbr with a static IP, publish a DNS A record for its FQDN, and configure your (external) DHCP server with option 66 (this container's IP) and option 67 (opsi/loader/opsi-netboot.x64.efi for UEFI, opsi/loader/opsi-netboot.x86.bios for BIOS). Allow 4447/tcp, 4441/tcp, 445/tcp and 69/udp (plus the TFTP data/TID range) to this container in the Proxmox host firewall.${CL}"

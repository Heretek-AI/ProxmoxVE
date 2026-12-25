#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://fogproject.org

APP="FOG Project"
var_tags="${var_tags:-deployment;pxe;imaging}"
# Honest sizing: FOG is a full imaging appliance (Apache/PHP-FPM web
# tier, MariaDB, thirteen PHP worker services, DHCP/TFTP/FTP/NFS boot
# and image services), and captured images land in /images on the
# container disk. This script therefore defaults to 2 CPU / 4 GB RAM /
# 64 GB disk; a larger disk is the first thing to raise before this
# server captures production images.
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-64}"
# Upstream supported hosts per the tap assessment (homebrew-tap PR
# 192): Debian 12/13 or Ubuntu 22.04. This script provisions Debian 13.
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Privileged, deliberately: upstream installfog.sh must run as root,
# creates the fogproject system account, installs distro packages,
# writes system systemd units, runs a TFTP server as root, and sets
# up the NFS kernel server for image capture/deploy. An unprivileged
# LXC user namespace is very likely to refuse some part of that
# (kernel NFS in particular); this script does not claim otherwise.
# A privileged container is host-root-equivalent if its network
# service is compromised, so keep it on the client VLAN it serves.
var_unprivileged="${var_unprivileged:-0}"

# Only exported variables reach the install script through lxc-attach.
# var_fog_hostname: the name FOG issues its web certificate for and
# puts in its vhost (upstream --hostname). Set it before creating the
# container to a name that resolves to this container's static IP
# (DNS A record, or a hosts entry on management clients). Empty lets
# upstream use the container hostname, falling back to its own
# documented fogserver default when the container has no usable name.
export var_fog_hostname="${var_fog_hostname:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/fog-project-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="fog-project"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -s /opt/fog/.fogsettings ]] || [[ ! -x /usr/local/bin/fog-project-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # fog-project-update snapshots /opt/fog/.fogsettings, /etc/fog, the
  # web tier DB config copy and a MariaDB dump into
  # /var/backups/fog-project/<timestamp> (mode 0700; it contains the
  # generated database password), then re-runs upstream's pinned
  # installer in upgrade mode from a freshly downloaded,
  # SHA-256-verified tarball and gates on the web UI answering HTTP
  # 200 on port 80. It does not roll back automatically: a schema
  # migration may already have run, so the snapshot is the restore
  # point. To move to a different FOG release run the updater
  # directly with that version and its verified SHA-256:
  # fog-project-update <version> <sha256>. Image and snapin stores
  # are deliberately not in the snapshot; back the container (or
  # /images) up separately before major upgrades.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/fog-project-update; then
    msg_error "Updating ${APP} failed (see output above; snapshots are under /var/backups/fog-project). Check: journalctl -n 50 and the captured installer log named above."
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
echo -e "${INFO}${YW} Management portal (plain HTTP on port 80 - trusted client VLAN only, credentials cross this LAN in cleartext; see the catalog notes for switching the upstream installer to its HTTPS modes):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}/fog${CL}"
echo -e "${INFO}${YW} First login is upstream's published default account fog / password - change that password immediately after signing in. Generated database and service passwords were written by the upstream installer into /opt/fog/.fogsettings and copied to /root/fog-project.creds (mode 0600, never printed).${CL}"
echo -e "${INFO}${YW} DHCP is deliberately NOT run by this install (upstream unattended defaults): point your existing DHCP server at this host with option 66 (this container's IP) and option 67 (undionly.kkpxe for BIOS, secureboot/snponly-shimx64.efi for 64-bit UEFI; confirm the exact boot files under /tftpboot, the installer prints the rows it staged).${CL}"
echo -e "${INFO}${YW} Keep this container on a bridged vmbr on the client VLAN with a static IP and allow 80/tcp, 443/tcp, 69/udp, 21/tcp, 65000-65100/tcp, 2049/tcp, 111/tcp+udp, 20048/tcp+udp and 63100-63228/udp to it in the Proxmox host firewall. ${CL}"

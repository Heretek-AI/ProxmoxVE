#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/fusionpbx/fusionpbx

APP="FusionPBX"
var_tags="${var_tags:-telephone;pbx;voip}"
# Honest sizing: FusionPBX is a full telephony stack, not a web leaf.
# The installer compiles FreeSWITCH from source upstream style (the
# SignalWire token-free mode), which needs CPU time and several GB of
# build tree under /usr/src, then runs PostgreSQL 18, nginx + PHP 8.4
# FPM and FreeSWITCH itself. 2 CPU / 4 GB / 16 GB is the floor this
# script provisions so the source build does not OOM and the disk
# does not fill with the build tree plus PostgreSQL data.
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_fusionpbx_domain: public hostname or IP the web login is served
# under (upstream's domain_name; empty keeps upstream's ip_address
# default, i.e. the container IP). var_fusionpbx_version is only a
# hint for /usr/bin/update: empty means latest, which the guest
# updater resolves to the pinned release recorded at install time.
export var_fusionpbx_domain="${var_fusionpbx_domain:-}"
export var_fusionpbx_version="${var_fusionpbx_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/fusionpbx-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="fusionpbx"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /var/www/fusionpbx/core/upgrade/upgrade.php || ! -f /etc/fusionpbx/config.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/fusionpbx-update ]]; then
    msg_error "FusionPBX updater not found at /usr/local/bin/fusionpbx-update; reinstall ${APP}."
    exit 1
  fi

  # fusionpbx-update downloads the target release tarball and verifies
  # it (SHA-256 checked for the pinned release) before touching any
  # service, snapshots the database and config, swaps the web root,
  # runs upstream's upgrade.php sequence, restarts the stack and
  # gates on the login-page plus fs_cli status probes. On failure it
  # rolls the web root back and re-probes before reporting failure.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/fusionpbx-update "${var_fusionpbx_version:-latest}"; then
    msg_error "Updating ${APP} failed (see output above; the updater rolls the web root back on failure). Check: journalctl -u freeswitch -u nginx -n 50"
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
echo -e "${INFO}${YW} Web login (self-signed certificate until you install a real one):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}${CL}"
echo -e "${INFO}${YW} Admin and database passwords were generated at install time into /root/fusionpbx.creds (mode 0600, never printed). Copy them somewhere safe, then consider deleting the install log /root/fusionpbx-install.log (mode 0600): upstream's finish step echoes the admin password into it.${CL}"
echo -e "${INFO}${YW} Telephony ports live on this container's own address: SIP 5060-5091 tcp/udp and RTP 16384-32768/udp. Allow them in the Proxmox host firewall for this container, and handle any NAT/port-forwarding for phones outside your LAN on the host/router: this script cannot configure those for you.${CL}"

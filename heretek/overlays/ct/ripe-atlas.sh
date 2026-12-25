#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://atlas.ripe.net/docs/howtos/software-probes.html

APP="RIPE Atlas"
var_tags="${var_tags:-network;monitoring;measurement}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/ripe-atlas-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ripe-atlas"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/sbin/ripe-atlas ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # The probe is installed from RIPE NCC's signed apt repository, so an
  # update is an apt upgrade of the same packages plus a service restart.
  # /etc/ripe-atlas/probe_key{,.pub} is the probe identity registered with
  # RIPE Atlas and is never touched here; the probe_key.pub contents must
  # stay paired with the registration or the probe stops being accepted.
  $STD apt-get update
  $STD apt-get install -y ripe-atlas-probe
  $STD systemctl enable ripe-atlas
  systemctl restart ripe-atlas || {
    msg_error "Failed to restart ${APP} service; check: journalctl -u ripe-atlas"
    exit 1
  }
  if ! systemctl is-active --quiet ripe-atlas; then
    msg_error "${APP} service failed to start after update; check: journalctl -u ripe-atlas"
    exit 1
  fi
  msg_ok "Updated ${APP}"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} The probe has no web interface and opens no inbound port; it connects outbound to RIPE Atlas and runs measurements from there.${CL}"
echo -e "${INFO}${YW} One manual step remains before the probe counts measurements: register its public key at https://atlas.ripe.net/register/swprobe (the install also prints a ready-made registration link).${CL}"
echo -e "${INFO}${YW} Probe public key:${CL}"
echo -e "${TAB}${BGN}/etc/ripe-atlas/probe_key.pub${CL}"
echo -e "${INFO}${YW} Check the service:${CL}"
echo -e "${TAB}${BGN}systemctl status ripe-atlas && journalctl -u ripe-atlas -f${CL}"

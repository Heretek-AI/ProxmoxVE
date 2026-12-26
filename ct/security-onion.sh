#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Security-Onion-Solutions/securityonion

APP="Security Onion"
var_tags="${var_tags:-security;siem;soc;ids;monitoring}"
# Sized for the in-container security-onion service (a status/management
# entry point). The full Security Onion grid (Elasticsearch, Kibana,
# Logstash, Suricata, Zeek, SOC) is an appliance installed from the
# upstream ISO on a VM - see the frontend notes and
# https://docs.securityonion.net/en/2.4/proxmox.html - and needs far
# more CPU/RAM/disk than an LXC status container.
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Pin the slug to install/security-onion-install.sh; variables() derives
# NSAPP/var_install from APP.
NSAPP="security-onion"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/security-onion/security-onion ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # Upstream publishes Security Onion as an appliance ISO; the GitHub
  # release only carries metadata (release notes / checksums for the
  # ISO), no binary assets to swap into this container.
  # check_for_gh_release compares against /root/.security-onion
  # (written by the installer/deploy). When it reports a newer
  # release, security-onion-deploy records the new upstream release
  # metadata under /opt/security-onion. A failed deploy keeps the
  # existing installation and the running service untouched - it must
  # never leave the service stopped.
  if check_for_gh_release "security-onion" "Security-Onion-Solutions/securityonion"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if [[ ! -x /usr/local/bin/security-onion-deploy ]]; then
      msg_error "Security Onion updater not found at /usr/local/bin/security-onion-deploy; reinstall the container to restore it."
      exit 1
    fi
    if ! $STD /usr/local/bin/security-onion-deploy "${CHECK_UPDATE_RELEASE}"; then
      msg_warn "Security Onion ${CHECK_UPDATE_RELEASE} metadata deploy failed; keeping the existing installation and restarting the service."
    else
      msg_ok "Updated ${APP} upstream release info to ${CHECK_UPDATE_RELEASE}"
    fi
  fi
  msg_ok "Updated ${APP}"

  msg_info "Restarting Service"
  if ! systemctl restart security-onion; then
    msg_error "Failed to restart ${APP} after update; check: journalctl -xeu security-onion"
    exit 1
  fi
  msg_ok "Restarted Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
security_onion_url_host="${IP}"
if [[ "${security_onion_url_host}" == *:* && "${security_onion_url_host}" != \[*\] ]]; then
  security_onion_url_host="[${security_onion_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}https://${security_onion_url_host}${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/security-onion/security-onion.conf${CL}"
echo -e "${INFO}${YW} Upstream release info (inside the container): /opt/security-onion/upstream-release.json${CL}"
echo -e "${INFO}${YW} For a full Security Onion grid (SOC, Elasticsearch, Kibana, Suricata, Zeek), install the upstream ISO on a VM per the Proxmox docs - see the frontend notes.${CL}"

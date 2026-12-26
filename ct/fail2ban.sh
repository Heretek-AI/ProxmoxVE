#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/fail2ban/fail2ban

APP="Fail2Ban"
var_tags="${var_tags:-security;firewall;ssh}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/fail2ban-client ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # Fail2Ban is installed from the Debian archive (pinned by the distro:
  # 1.1.0-8 on Debian 13 at the time of writing), so an update is an apt
  # upgrade of the same packages plus a service restart. The seeded
  # /etc/fail2ban/jail.local is not shipped by the package and is never
  # rewritten here, so operator edits survive.
  $STD apt-get update
  $STD apt-get install -y fail2ban nftables openssh-server
  $STD systemctl enable fail2ban
  systemctl restart fail2ban || {
    msg_error "Failed to restart Fail2Ban; check: journalctl -u fail2ban"
    exit 1
  }
  # The restart completes as soon as the Type=simple starter forks;
  # the server then creates its control socket and starts the sshd
  # jail asynchronously, so a single immediate status check races
  # startup and can report a healthy jail as failed. Poll until the
  # jail answers or the deadline passes.
  local jail_ready
  local ready_deadline=$((SECONDS + 30))
  while ((SECONDS < ready_deadline)); do
    if fail2ban-client status sshd >/dev/null 2>&1; then
      jail_ready="yes"
      break
    fi
    sleep 1
  done
  if [[ -z "${jail_ready:-}" ]]; then
    msg_error "sshd jail failed to start after update; check: journalctl -u fail2ban"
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
echo -e "${INFO}${YW} Fail2Ban has no web interface; it is managed from inside the container with fail2ban-client. The seeded sshd jail watches the systemd journal for failed SSH logins and bans offenders with nftables inside this container only.${CL}"
echo -e "${INFO}${YW} Operator config:${CL}"
echo -e "${TAB}${BGN}/etc/fail2ban/jail.local${CL}"
echo -e "${INFO}${YW} Check the sshd jail:${CL}"
echo -e "${TAB}${BGN}fail2ban-client status sshd${CL}"

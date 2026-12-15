#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.iredmail.org

APP="iRedMail"
var_tags="${var_tags:-mail;postfix;dovecot;roundcube}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# iRedMail requires a fully qualified server hostname (mx.<domain>) that is
# different from the first mail domain, and a mail domain with at least one
# dot. Fail before building a container that can never install instead of
# surfacing the upstream "configure a FQDN in /etc/hosts" error mid-install.
IREDMAIL_DOMAIN="${IREDMAIL_DOMAIN:-example.com}"
IREDMAIL_HOSTNAME="${IREDMAIL_HOSTNAME:-mail.${IREDMAIL_DOMAIN}}"
iredmail_domain="$(printf '%s' "$IREDMAIL_DOMAIN" | tr '[:upper:]' '[:lower:]')"
iredmail_hostname="$(printf '%s' "$IREDMAIL_HOSTNAME" | tr '[:upper:]' '[:lower:]')"
if [[ ! "$iredmail_domain" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
  printf 'ERROR: invalid IREDMAIL_DOMAIN (%s); expected a lowercase domain with at least one dot, e.g. example.com\n' "$IREDMAIL_DOMAIN" >&2
  exit 1
fi
if [[ ! "$iredmail_hostname" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
  printf 'ERROR: invalid IREDMAIL_HOSTNAME (%s); expected a fully qualified hostname, e.g. mail.example.com\n' "$IREDMAIL_HOSTNAME" >&2
  exit 1
fi
if [[ "$iredmail_hostname" == "$iredmail_domain" ]]; then
  printf 'ERROR: IREDMAIL_HOSTNAME (%s) must differ from the mail domain (%s)\n' "$IREDMAIL_HOSTNAME" "$IREDMAIL_DOMAIN" >&2
  exit 1
fi
# Total-length guard: the per-label regexes above accept a 249-char domain
# whose default mail.<domain> hostname is 254 chars, over the 253 limit the
# installer enforces. Reject here so no container is created for a name the
# installer would refuse.
if [[ ${#iredmail_domain} -gt 253 ]]; then
  printf 'ERROR: invalid IREDMAIL_DOMAIN (%s); exceeds 253 characters\n' "$IREDMAIL_DOMAIN" >&2
  exit 1
fi
if [[ ${#iredmail_hostname} -gt 253 ]]; then
  printf 'ERROR: invalid IREDMAIL_HOSTNAME (%s); exceeds 253 characters\n' "$IREDMAIL_HOSTNAME" >&2
  exit 1
fi
export IREDMAIL_DOMAIN="$iredmail_domain"
export IREDMAIL_HOSTNAME="$iredmail_hostname"
# Persist the mail hostname as the Proxmox-configured container hostname
# (base_settings turns var_hostname into pct -hostname $HN). Setting only
# the runtime hostname inside the container would be lost on the first
# stop/start, when Proxmox re-applies the configured name.
var_hostname="$iredmail_hostname"
HN="$iredmail_hostname"
export var_hostname

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/iredmail-release ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # iRedMail upgrades are version-to-version and component-specific (see
  # the per-release tutorials at docs.iredmail.org); there is no safe
  # blind in-place upgrade, so update only refreshes OS packages and
  # reports the installed iRedMail version for the upgrade tutorial.
  msg_info "Updating ${APP} host packages"
  apt_update_safe
  $STD apt upgrade -y
  msg_ok "Updated ${APP} host packages"
  echo -e "${INFO}${YW} Installed version: $(cat /etc/iredmail-release)${CL}"
  echo -e "${INFO}${YW} For an iRedMail version upgrade, follow the official per-release upgrade tutorial at https://docs.iredmail.org/iredmail.releases.html${CL}"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}https://${IP}/mail/${CL}"
echo -e "${INFO}${YW} Admin panel (iRedAdmin): https://${IP}/iredadmin/${CL}"
echo -e "${INFO}${YW} Generated credentials: /root/iredmail-credentials.txt inside the container (mode 600). First domain: ${IREDMAIL_DOMAIN}; server hostname: ${IREDMAIL_HOSTNAME}.${CL}"
echo -e "${INFO}${YW} Open ports 25/587/993/443 on the host firewall and point MX/SPF/DKIM/DMARC DNS records at this container before sending or receiving mail.${CL}"

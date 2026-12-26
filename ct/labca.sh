#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hakwerk/labca

APP="LabCA"
var_tags="${var_tags:-security;pki;acme}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_labca_fqdn is the DNS name baked into the generated nginx and
# Boulder issuer config and persisted by upstream on first start, so
# it cannot be changed by editing .env alone afterwards. Set it before
# creating the container to the name that resolves to this container
# (for example ca.example.com). When it is unset or empty the
# placeholder ca.labca.local is exported instead, so unattended runs
# (stdin from /dev/null, no terminal to prompt on) still install;
# point that name at this container in local DNS or a hosts file, or
# replace it before first start via the recovery steps in the
# catalogue note. LABCA_EMPTY hoists the empty string so this script
# carries a single empty-literal definition.
LABCA_EMPTY=""
LABCA_FQDN_PLACEHOLDER="ca.labca.local"
export var_labca_fqdn="${var_labca_fqdn:-$LABCA_EMPTY}"
if [[ -z "${var_labca_fqdn}" ]]; then
  var_labca_fqdn="${LABCA_FQDN_PLACEHOLDER}"
  export var_labca_fqdn
fi

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/labca/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/labca/labca-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u labca."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Open ${APP} in your browser (complete the first-run setup wizard there):${CL}"
if [[ "${var_labca_fqdn}" != "${LABCA_FQDN_PLACEHOLDER}" ]]; then
  echo -e "${TAB}${GATEWAY}https://${var_labca_fqdn}${CL}"
else
  echo -e "${TAB}${GATEWAY}https://${LABCA_FQDN_PLACEHOLDER}${CL}"
  echo -e "${INFO}${YW} No var_labca_fqdn was preset, so the placeholder ${LABCA_FQDN_PLACEHOLDER} was seeded. Point that name at this container (local DNS or hosts file) to use it, or set LABCA_FQDN in /opt/labca/.env and the fqdn key in config.json at the root of the labca_ldata volume (/opt/labca/data/config.json in the control container) to a real DNS name, then restart (systemctl restart labca). Editing .env alone is not enough because upstream keeps the saved config.json value.${CL}"
fi
echo -e "${INFO}${YW} Back up the Root and Issuer certificates/keys from the Manage page and keep the backup offline.${CL}"

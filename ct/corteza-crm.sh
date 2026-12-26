#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/cortezaproject/corteza
# Corteza CRM: dedicated CRM-focused Corteza container (built-in CRM workspace for accounts/contacts/pipeline). Isolated from the generic Corteza app: /opt/corteza-crm, corteza-crm.service, port 9000.

APP="Corteza CRM"
var_tags="${var_tags:-crm;low-code;business}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_corteza_crm_version="${var_corteza_crm_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/corteza-crm-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="corteza-crm"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/corteza-crm/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_corteza_crm_version:-}" && "${var_corteza_crm_version}" != "latest" ]]; then
    pinned="${var_corteza_crm_version#v}"
  fi

  if check_for_gh_release "corteza-crm" "cortezaproject/corteza" "${pinned}"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    if ! $STD /usr/local/bin/corteza-crm-update "${CHECK_UPDATE_RELEASE}"; then
      msg_error "${APP} update failed; check: journalctl -u corteza-crm -n 50"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
printf -v _cs_link '%s%s%s%s:9000%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run: open the URL and complete the initial Corteza setup wizard, then create the first administrator account from the Admin app (no default credentials are created) and enable the built-in CRM workspace (accounts, contacts, pipeline) from the Corteza launcher/Admin.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/corteza-crm/.env%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_base '%s%s Set DOMAIN in /opt/corteza-crm/.env to the URL you use to reach Corteza, then restart: systemctl restart corteza-crm%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_base}"

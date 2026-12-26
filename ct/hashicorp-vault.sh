#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.vaultproject.io

APP="HashiCorp Vault"
var_tags="${var_tags:-vault;secrets;hashicorp}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_vault_version="${var_vault_version:-2.2.2}"

header_info "$APP"
variables
# Guarantee the slug matches install/vault-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="hashicorp-vault"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/vault ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # vault-update downloads and verifies the release against HashiCorp's
  # SHA256SUMS before stopping the service for the binary swap, restarts
  # it on failure, and exits as a no-op when the installed version is
  # already current. The service comes back sealed; an operator unseals.
  $STD /usr/local/bin/vault-update latest
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  systemctl start vault
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}https://${IP}:8200${CL}"
echo -e "${INFO}${YW} Vault starts sealed by default: initialize it once, then unseal after every restart (see the script notes).${CL}"
echo -e "${INFO}${YW} Config: /etc/vault.d/vault.hcl${CL}"

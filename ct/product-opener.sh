#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openfoodfacts/openfoodfacts-server

APP="Product Opener"
var_tags="${var_tags:-food;products;open-data}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/product-opener-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="product-opener"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/product-opener/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/product-opener/product-opener-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u product-opener."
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
echo -e "${INFO}${YW} Open ${APP} in your browser at http://world.<domain> (the DNS domain chosen during installation, e.g. http://world.openfoodfacts.localhost):${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}${CL}"
echo -e "${INFO}${YW} Point DNS for the chosen domain and its subdomains (world, auth, static, ...) at this container's IP, or add /etc/hosts entries on your client.${CL}"

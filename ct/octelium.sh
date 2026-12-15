#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/octelium/octelium | Docs: https://octelium.com/docs/octelium/latest/overview/intro

APP="Octelium"
var_tags="${var_tags:-security;vpn;proxy}"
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/octops ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "octelium" "octelium/octelium"; then
    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    fetch_and_deploy_gh_release "octelium" "octelium/octelium" "binary" "$CHECK_UPDATE_RELEASE" "" "octelium_*_$(arch_resolve).deb"
    fetch_and_deploy_gh_release "octeliumctl" "octelium/octelium" "binary" "$CHECK_UPDATE_RELEASE" "" "octeliumctl_*_$(arch_resolve).deb"
    fetch_and_deploy_gh_release "octops" "octelium/octelium" "binary" "$CHECK_UPDATE_RELEASE" "" "octops_*_$(arch_resolve).deb"
    msg_ok "Updated ${APP} to ${CHECK_UPDATE_RELEASE}"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Tooling installed (cluster managers run this inside the container):${CL}"
echo -e "${TAB}octops version && octelium version${CL}"
echo -e "${INFO}${YW} Package signing is not verified upstream; the binaries are HTTPS-only.${CL}"
echo -e "${INFO}${YW} Post-install (inside the container, needs your real domain):${CL}"
echo -e "${TAB}curl -fsSL --proto '=https' --proto-redir '=https' https://octelium.com/install-cluster.sh -o /root/install-cluster.sh${CL}"
echo -e "${TAB}chmod +x /root/install-cluster.sh && /root/install-cluster.sh --domain <your-domain>${CL}"
echo -e "${INFO}${YW} Or manage an existing remote Cluster: octeliumctl login --domain <cluster-domain>${CL}"

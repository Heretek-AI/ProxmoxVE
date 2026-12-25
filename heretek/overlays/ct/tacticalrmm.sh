#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/amidaware/tacticalrmm

APP="Tactical RMM"
var_tags="${var_tags:-monitoring;remote-management;meshcentral}"
# Upstream requires a fresh Debian 13 / Ubuntu 26.04 machine with at least
# 4 GB RAM (the installer refuses less) and builds Python 3.12 from source
# before installing PostgreSQL 18, Redis, NATS, MeshCentral and the Django
# backend under /rmm. 2 vCPU / 4 GB / 32 GB is the upstream floor with room
# for the build, the repositories it clones and a year of check history for
# a small fleet; raise disk for larger fleets (upstream suggests ~50 GB).
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Upstream's installer is interactive: it prompts for the api, frontend
# and MeshCentral subdomains, the root domain, the admin email and the
# first superuser. These defaults use upstream's documented --insecure
# naming freedom (.local names, self-signed cert); override all of them
# at create time for a real deployment, e.g.
#   var_tacticalrmm_frontend_domain=rmm.example.com \
#   var_tacticalrmm_api_domain=api.example.com \
#   var_tacticalrmm_mesh_domain=mesh.example.com \
#   var_tacticalrmm_root_domain=example.com \
#   var_tacticalrmm_email=admin@example.com
# The three subdomains must sit at the same level under the root domain.
export var_tacticalrmm_api_domain="${var_tacticalrmm_api_domain:-api.tactical.local}"
export var_tacticalrmm_frontend_domain="${var_tacticalrmm_frontend_domain:-rmm.tactical.local}"
export var_tacticalrmm_mesh_domain="${var_tacticalrmm_mesh_domain:-mesh.tactical.local}"
export var_tacticalrmm_root_domain="${var_tacticalrmm_root_domain:-tactical.local}"
export var_tacticalrmm_email="${var_tacticalrmm_email:-admin@tactical.local}"
export var_tacticalrmm_admin_username="${var_tacticalrmm_admin_username:-admin}"

header_info "$APP"
variables
# Pin the slug after variables(): variables() derives NSAPP/var_install
# from APP, and the explicit value guarantees var_install resolves to
# install/tacticalrmm-install.sh regardless of derivation details.
NSAPP="tacticalrmm"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /rmm/api/tacticalrmm ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Upstream's update.sh must run as the install user (tactical), never as
  # root, and upstream warns future versions may prompt interactively.
  # The helper staged by install/tacticalrmm-install.sh re-verifies the
  # pinned update script and runs it as tactical with inherited stdin,
  # so run /usr/bin/update from an interactive shell when possible.
  msg_info "Updating ${APP}"
  if [[ ! -x /usr/local/bin/tacticalrmm-update ]]; then
    msg_error "No ${APP} updater found! Reinstall the container, or run upstream's update manually as the tactical user; see the catalogue notes."
    exit 1
  fi
  if ! /usr/local/bin/tacticalrmm-update; then
    msg_error "Update failed for ${APP}; upstream's update.sh is the authority - rerun it manually as the tactical user if it prompts."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  msg_custom "⚠️" "${YW}" "Back up the Tactical RMM server (upstream backup script) before future updates; see the catalogue notes."
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Upstream refuses LXC and root installs (VM only, with a trusted certificate via interactive certbot); this script removes only that LXC guard from a checksum-verified pinned copy and installs with upstream's --insecure self-signed mode for unattended setup. Read the catalogue notes before exposing port 443, and consider a VM for production:${CL}"
echo -e "${TAB}${GATEWAY}https://${var_tacticalrmm_frontend_domain}${CL}"
echo -e "${INFO}${YW} Accept the browser certificate warning for the frontend, api and mesh hostnames BEFORE logging in, or the UI reports the backend offline. First-admin credentials are in /root/tacticalrmm.creds inside the container (mode 600); delete the file after storing them.${CL}"
echo -e "${INFO}${YW} Point local DNS or hosts entries for ${var_tacticalrmm_frontend_domain}, ${var_tacticalrmm_api_domain} and ${var_tacticalrmm_mesh_domain} at this container's IP (${IP}).${CL}"

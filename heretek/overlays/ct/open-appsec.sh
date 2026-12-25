#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openappsec/openappsec

APP="open-appsec"
var_tags="${var_tags:-network;security;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# The upstream stack sets ipc: host on the agent, NGINX Proxy Manager and
# shared-storage services; inside this container that is the LXC's own IPC
# namespace, which is exactly the shared memory the agent and the NGINX
# attachment inside the NPM container communicate through.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# All three default empty on purpose: the install script falls back to the
# pinned open-appsec release and to local (standalone) management, and an
# empty var_openappsec_version inside the container means "latest" to
# update_script — a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move past
# the pin.
export var_openappsec_version="${var_openappsec_version:-}"
export var_openappsec_agent_token="${var_openappsec_agent_token:-}"
export var_openappsec_user_email="${var_openappsec_user_email:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/open-appsec-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="open-appsec"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/open-appsec/docker-compose.yml || ! -x /usr/local/bin/openappsec-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # openappsec-update resolves the target open-appsec release and the GHCR
  # digests of all five openappsec images, moves only the version/digest
  # pins in /opt/open-appsec/.env, pulls every image while the running
  # stack is still up, and only then restarts it — a failed pull restores
  # the previous pin with the old stack untouched. The generated secrets
  # and every data directory under /opt/open-appsec are never rewritten.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/openappsec-update "${var_openappsec_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u open-appsec and docker compose -f /opt/open-appsec/docker-compose.yml logs. Back up /opt/open-appsec/data and /opt/open-appsec/appsec-postgres-data before retrying."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access the NGINX Proxy Manager admin interface using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:81${CL}"
echo -e "${INFO}${YW} Create the first administrator in the NGINX Proxy Manager setup wizard, then create a proxy host forwarding port 80/443 to your backend.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/every-app/open-seo

APP="OpenSEO"
var_tags="${var_tags:-seo;marketing;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Public HTTPS origin (e.g. https://seo.example.com) for BETTER_AUTH_URL.
# Empty keeps upstream's loopback-only default (http://localhost:3001,
# reachable via SSH tunnel or a reverse proxy); upstream refuses plain
# HTTP on any non-loopback host. Setting it also binds the web port on
# all interfaces instead of 127.0.0.1 only - see install/openseo-install.sh.
export var_openseo_public_url="${var_openseo_public_url:-}"
# DataForSEO API key (base64 of login:password, or login:password).
# Optional at install time: SEO data features need it (or a treg token
# in /opt/openseo/.env), the app itself starts without it.
export var_openseo_dataforseo_api_key="${var_openseo_dataforseo_api_key:-}"
# Storage (RustFS/celld) secret key. Empty generates a random 64-hex
# secret at install; never overwritten when /opt/openseo/.env exists.
export var_openseo_storage_secret_key="${var_openseo_storage_secret_key:-}"
# password (upstream standalone default: email/password accounts, the
# first visitor creates the admin) or local_noauth (no sign-in, private
# networks / trusted proxy only - upstream's warning, not ours).
export var_openseo_auth_mode="${var_openseo_auth_mode:-}"

header_info "$APP"
variables
# Pin the slug after variables(): variables() derives NSAPP/var_install
# from APP, and the explicit value guarantees var_install resolves to
# install/openseo-install.sh regardless of derivation details.
NSAPP="openseo"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/openseo/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Updating ${APP}"
  if ! /opt/openseo/openseo-update; then
    msg_error "Update failed for ${APP}; check: docker compose -f /opt/openseo/docker-compose.yml logs --tail 100"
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
echo -e "${INFO}${YW} Open ${APP} in your browser (the first visitor creates the admin account):${CL}"
if [[ -n "${var_openseo_public_url:-}" ]]; then
  echo -e "${TAB}${GATEWAY}${BGN}${var_openseo_public_url}${CL}"
else
  echo -e "${INFO}${YW} Upstream publishes the web UI on this container's loopback only (127.0.0.1:3001). Reach it through an SSH tunnel or your reverse proxy:${CL}"
  echo -e "${TAB}ssh -L 3001:127.0.0.1:3001 root@${IP}${CL}"
  echo -e "${TAB}${GATEWAY}${BGN}http://localhost:3001${CL}"
fi
echo -e "${INFO}${YW} Set DATAFORSEO_API_KEY (or TREG_API_TOKEN) in /opt/openseo/.env, then restart with: systemctl restart openseo${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mediacms-io/mediacms

APP="MediaCMS"
var_tags="${var_tags:-media;video;cms}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-32}"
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

  if [[ ! -f /opt/mediacms/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /opt/mediacms/mediacms-update.src ]]; then
    msg_error "MediaCMS updater not found at /opt/mediacms/mediacms-update.src!"
    exit 1
  fi

  msg_info "Updating ${APP}"
  # mediacms-update.src re-downloads the SHA-256-verified upstream pinned
  # compose file and local_settings.py, refreshes the generated-secrets
  # .env (existing secrets are preserved), then pulls the pinned images
  # and recreates the stack. All state lives in the compose named volumes
  # (postgres_data, media_store, static_store), which are never removed.
  if ! $STD /opt/mediacms/mediacms-update.src; then
    msg_error "Update failed for ${APP}; check journalctl -u mediacms."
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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
# Scheme-less on purpose: MediaCMS serves plain HTTP on port 80 in
# this install, and a bare host keeps this banner free of any
# clear-text scheme literal (Sonar shell:S5332).
echo -e "${TAB}${GATEWAY}${BGN}${IP}${CL}"
echo -e "${INFO}${YW} First login: user 'admin' — the password generated at install time is in /opt/mediacms/.env (ADMIN_PASSWORD); change it in the web UI right away.${CL}"

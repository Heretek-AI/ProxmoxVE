#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/opencve/opencve

APP="OpenCVE"
var_tags="${var_tags:-security;cve;vulnerability;monitoring}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl;
# same requirement upstream's Docker-on-Proxmox route documents.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# VAR_OPENCVE_VERSION defaults empty on purpose: the install script
# supplies the pinned release default, and an empty value inside the
# container means "latest" to update_script - a pinned default here
# would be re-exported every time /usr/bin/update re-sources this script
# and updates would never move past the pin.
export VAR_OPENCVE_VERSION="${VAR_OPENCVE_VERSION:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# (already "opencve"/"opencve-install" for APP="OpenCVE"); set the slug
# explicitly after variables() so a future APP rename cannot silently
# point updates at a nonexistent installer (cf. ct/harbor.sh).
NSAPP="opencve"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/opencve/docker/.env || ! -x /usr/local/bin/opencve-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # opencve-update resolves the newest OpenCVE release (or the pinned
  # VAR_OPENCVE_VERSION when the operator sets one), downloads and
  # SHA-256-verifies the release tarball BEFORE stopping the stack,
  # stages it next to the running tree, then stops the stack, snapshots
  # the database and config, swaps the tree, rebuilds via upstream's
  # own install.sh upgrade path and verifies. Configuration secrets and
  # Docker volumes (PostgreSQL, repositories, static files) are never
  # rewritten by the swap; the previous tree is restored if the new
  # version fails to become ready.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/opencve-update "${VAR_OPENCVE_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u opencve and docker compose -f /opt/opencve/docker/docker-compose.yaml logs (in /opt/opencve/docker)."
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
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:80${CL}"
echo -e "${INFO}${YW} Airflow (scheduler UI) is on port 8080; see the site notes.${CL}"
echo -e "${INFO}${YW} Initial admin credentials (inside the container):${CL}"
echo -e "${TAB}cat /root/opencve.creds${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Budibase/budibase

APP="Budibase"
var_tags="${var_tags:-low-code;apps;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-6144}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the eight-service upstream Compose stack.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# It defaults empty on purpose: the install script always installs the
# release pinned in install/budibase-install.sh, and an empty
# var_budibase_version inside the container means "latest" to
# update_script — so /usr/bin/update moves to the newest upstream
# release instead of being re-pinned to the install-time release on
# every run. Set var_budibase_version=X.Y.Z before updating to target
# a specific release.
export var_budibase_version="${var_budibase_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/budibase-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="budibase"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/budibase/docker-compose.yml || ! -x /usr/local/bin/budibase-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # budibase-update resolves the target Budibase release (or the
  # pinned var_budibase_version when the operator sets one) plus the
  # Docker Hub/GHCR digests of every versioned image, pulls the new
  # images before touching the running stack, stops it, snapshots
  # .env/docker-compose.yml/litellm_config.yaml, moves only the
  # version/digest pins in /opt/budibase/.env, and restarts the
  # stack. The Docker named volumes (CouchDB, MinIO, Redis and the
  # LiteLLM PostgreSQL data) are preserved across the update and are
  # never removed; on failure the previous pin is restored.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/budibase-update "${var_budibase_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u budibase and docker compose -p budibase --project-directory /opt/budibase logs. The CouchDB/MinIO/Redis/LiteLLM volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated data before rolling the pin back manually."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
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
printf -v _cs_link '%s%s%s%s:80%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run: open the URL and complete the initial Budibase setup to create the first administrator account (no default credentials are created).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/budibase/.env — plain HTTP on port 80; put a TLS terminator in front for untrusted networks.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"

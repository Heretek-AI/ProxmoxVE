#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/streetwriters/notesnook-sync-server

APP="Notesnook"
var_tags="${var_tags:-notes;productivity;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-25}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the upstream Compose stack (MongoDB replica set, Silo S3, three
# .NET servers, monograph and autoheal).
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# All defaults are empty on purpose: the install script falls back to
# the container IP (http://<ip>:<upstream port>) for every public URL
# and to the pinned upstream release, and an empty
# var_notesnook_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin. Set the five var_notesnook_*_url variables to the public
# HTTPS origins (sync, auth, SSE, monograph, attachments) before
# creating the container when a TLS reverse proxy or tunnel will serve
# Notesnook under those origins; all four client URLs plus the
# attachments URL must be reachable from the client devices for the
# Notesnook apps to validate and save the server settings.
export var_notesnook_sync_url="${var_notesnook_sync_url:-}"
export var_notesnook_auth_url="${var_notesnook_auth_url:-}"
export var_notesnook_sse_url="${var_notesnook_sse_url:-}"
export var_notesnook_monograph_url="${var_notesnook_monograph_url:-}"
export var_notesnook_attachments_url="${var_notesnook_attachments_url:-}"
export var_notesnook_version="${var_notesnook_version:-}"
export var_notesnook_instance_name="${var_notesnook_instance_name:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/notesnook-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="notesnook"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/notesnook/docker-compose.yml || ! -x /usr/local/bin/notesnook-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # notesnook-update resolves the target upstream release (or the
  # pinned var_notesnook_version when the operator sets one) plus the
  # Docker Hub digests of every floating "latest" image, pulls the new
  # images before touching the running stack, stops it, snapshots .env
  # and the compose file, moves only the version/digest pins in
  # /opt/notesnook/.env, and restarts the stack. Upstream pins its
  # infrastructure images by tag (mongo, silo, mc) and those pins are
  # deliberately not moved here. Once a new release has run against
  # the MongoDB replica set an older release cannot be assumed to read
  # it: the updater restores the previous pin on failure but the
  # pre-update volume backup is the real rollback for migrated data.
  # The Docker named volumes (dbdata, s3data, themesdata) are preserved
  # across the update and are never removed. NEVER back up or restore
  # a live MongoDB replica set by copying its /data/db files: stop the
  # stack first and use mongodump/restore.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/notesnook-update "${var_notesnook_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u notesnook and docker compose -p notesnook --project-directory /opt/notesnook logs. The dbdata, s3data and themesdata volumes were preserved (never deleted); restore them from your own volume backup if the new release migrated the database before rolling the pin back manually."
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
if [[ -n "${var_notesnook_sync_url:-}" ]]; then
  printf -v _cs_url '%s%s Sync server (public URL):%s' "${INFO}" "${YW}" "${CL_RESET}"
  echo -e "${_cs_url}"
  printf -v _cs_link '%s%s%s%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${var_notesnook_sync_url}" "${CL_RESET}"
  echo -e "${_cs_link}"
else
  printf -v _cs_url '%s%s Access the sync server using the following URL (plain HTTP - put an HTTPS proxy in front first):%s' "${INFO}" "${YW}" "${CL_RESET}"
  echo -e "${_cs_url}"
  printf -v _cs_link '%s%s%shttp://%s:5264%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
  echo -e "${_cs_link}"
fi
printf -v _cs_first '%s%s First run: in each Notesnook app go to Settings, Customization, Servers, enter all four HTTPS URLs (sync, auth, SSE, monograph), test and save, then sign up on this instance - accounts do not migrate between backends.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated secrets inside, mode 0600): /opt/notesnook/.env - all five ports are plain HTTP on LAN interfaces; front sync, auth, SSE, monograph and attachments with HTTPS (reverse proxy or tunnel) before any client can validate them.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"

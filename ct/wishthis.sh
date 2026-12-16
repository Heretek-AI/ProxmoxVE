#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wishthis/wishthis

APP="Wishthis"
var_tags="${var_tags:-wishlist;php;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the two-service upstream Compose stack (Wishthis app + MariaDB).
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_wishthis_version defaults empty on purpose: the install script
# always deploys the pinned release recorded there (v1.2.3 at the time
# of writing), and an empty value inside the container means "latest"
# to update_script - a pinned default here would be re-exported every
# time /usr/bin/update re-sources this script and updates would never
# move past the pin. Set var_wishthis_version=<X.Y.Z> before creating
# the container only to stamp the version /usr/bin/update should move
# to after install; the initial install still deploys the pin.
export var_wishthis_version="${var_wishthis_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/wishthis-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="wishthis"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/wishthis/docker-compose.yml || ! -x /usr/local/bin/wishthis-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # wishthis-update resolves the target Wishthis release plus the GHCR
  # digest of the app image, pulls the new image before touching the
  # running stack, stops it, snapshots .env and the compose file,
  # moves only the version/digest pins in /opt/wishthis/.env, and
  # restarts the stack. The wishthis_config volume (the config.php
  # the browser installer wrote on first run) and the mariadb_data
  # volume are preserved across the update and are never removed.
  # The updater never drives the browser installer: if a future
  # upstream release needs a schema change, follow upstream's own
  # upgrade path in the web UI - see the notes in the frontend JSON.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/wishthis-update "${var_wishthis_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u wishthis and docker compose -p wishthis --project-directory /opt/wishthis logs. The wishthis_config and mariadb_data volumes were preserved (never deleted); restore them from your own volume backup if the new release changed the database before relying on the restored pin."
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
printf -v _cs_link '%s%s%shttp://%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First run is NOT finished: open the URL and complete the upstream browser installer wizard (Host: mariadb, Database: wishthis, User: wishthis, Password: the MARIADB_PASSWORD value inside /opt/wishthis/.env, mode 0600). Upstream has no env-based or headless install, so the wizard creates config.php and the database schema - until its final step runs, every page redirects back to the installer.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config (generated database secrets inside, mode 0600): /opt/wishthis/.env - plain HTTP on port 80 (the only published port; MariaDB publishes none); put a TLS terminator in front for untrusted networks and serve Wishthis from a domain root, not a sub-folder.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"

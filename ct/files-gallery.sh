#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mjau-mjau/files.photo.gallery

APP="Files Gallery"
var_tags="${var_tags:-files;gallery;photos}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_files_gallery_version="${var_files_gallery_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/files-gallery-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Files Gallery" would
# not survive as a slug on its own).
NSAPP="files-gallery"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/files-gallery/index.php ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x /usr/local/bin/files-gallery-update ]]; then
    msg_error "Files Gallery updater not found at /usr/local/bin/files-gallery-update; reinstall the container to restore it."
    exit 1
  fi

  # Upstream publishes no GitHub releases, so check_for_gh_release cannot be
  # used here. files-gallery-update resolves the newest version itself
  # (jsDelivr/npm, the same source upstream's own update check uses),
  # verifies the tarball against the npm registry integrity, refuses
  # downgrades, snapshots the live install, and rolls back on failure.
  msg_info "Updating ${APP}"
  if ! /usr/local/bin/files-gallery-update "${var_files_gallery_version:-latest}"; then
    msg_error "${APP} update failed; check: journalctl -u nginx -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit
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
printf -v _cs_link '%s%s%s%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "http://${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_conf '%s%s Browsed files live in /opt/files-gallery/files; app settings and users are in /opt/files-gallery/_files/config/config.php.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_login '%s%s No login is configured by default (upstream default). Set username/password in _files/config/config.php to require login before exposing this beyond a trusted LAN.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_login}"

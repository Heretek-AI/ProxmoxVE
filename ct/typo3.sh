#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/typo3/typo3

APP="TYPO3"
var_tags="${var_tags:-cms;php}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_typo3_version defaults empty on purpose: the install script falls
# back to the pinned TYPO3 release, and an empty var_typo3_version
# inside the container means "latest" to update_script — a pinned
# default here would be re-exported every time /usr/bin/update
# re-sources this script and updates would never move past the pin.
export var_typo3_version="${var_typo3_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/typo3-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="typo3"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /var/www/html || ! -f /var/www/html/index.php || ! -x /usr/local/bin/typo3-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # typo3-update resolves the newest TYPO3 release (or the pinned
  # var_typo3_version when the operator sets one), downloads the
  # official tarball from get.typo3.org, verifies its SHA-256 against
  # the GitHub release asset digest, snapshots the web root and the
  # database, swaps the web root and restarts the stack — the
  # sequence upstream's "upgrade" guidance performs. The generated
  # configuration and the database data are never rewritten by the
  # updater except through the snapshot/DB dump it keeps.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/typo3-update "${var_typo3_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u typo3-php-fpm -u nginx -n 50 and the retained snapshot in /var/backups/typo3/. Back up /var/www/html and the typo3 database before retrying an upgrade that reached the database step."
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
printf -v _cs_install '%s%s First-run: open the URL, complete the TYPO3 Install Tool setup (environment check, then database credentials) under the generated admin account. No default credential is created for you; the admin password is generated per install (mode 0600 in /root/typo3-credentials.txt).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_install}"
printf -v _cs_tool '%s%s The Install Tool password file lives at /var/www/html/typo3conf/ENABLE_INSTALL_TOOL (mode 0600, owned by www-data); remove it when setup is done.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_tool}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/senaite/senaite.docker

APP="Senaite LIMS"
var_tags="${var_tags:-lims;zeo;plone;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-15}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# pinned Senaite release, and an empty var_senaite_version inside the
# container means "latest docker tag" to update_script — a pinned
# default here would be re-exported every time /usr/bin/update
# re-sources this script and updates would never move past the pin.
export var_senaite_version="${var_senaite_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/senaite-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="senaite"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/senaite/docker-compose.yml || ! -x /usr/local/bin/senaite-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # senaite-update resolves the target Senaite docker tag (or the
  # pinned var_senaite_version when the operator sets one), pulls the
  # new image BEFORE stopping anything, moves only the version/digest
  # pin in /opt/senaite/.env, recreates the stack and verifies the web
  # instance answers. A failed pull leaves the running stack untouched;
  # a failed start/readiness restores the previous pin and recreates
  # the previous deployment. The data directory /opt/senaite/data
  # (ZEO filestorage/blobstorage) is never touched by the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/senaite-update "${var_senaite_version:-latest}"; then
    msg_error "Updating ${APP} failed (see output above). The previous pin is restored when the failure is recoverable; back up /opt/senaite/data before retrying an upgrade, because a database migration by the new version cannot be assumed readable by the older release."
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Second ZEO instance: http://${IP}:8081 (same Senaite site, shared ZEO storage)${CL}"
echo -e "${INFO}${YW} WARNING: this image is an EOL Python 2.7 / Plone 5.2 stack (Debian buster) - upstream has no Python 3 release of it. Keep this container on a trusted network behind a TLS reverse proxy.${CL}"
echo -e "${INFO}${YW} First login: user admin, password admin (upstream default - change it immediately). Then create the Senaite site in the browser (path identifier: senaite). This installer seeds no site and no changed password.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/instructure/canvas-lms

APP="Canvas LMS"
var_tags="${var_tags:-lms;education;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# Canvas is a multi-service stack (web + delayed_job workers + PostgreSQL
# + Redis) built from the pinned upstream source tarball at install time;
# see install/canvas-lms-install.sh for the documented adaptations.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# container IP and the pinned Canvas release, and an empty
# var_canvas_version inside the container means "the pinned release" to
# update_script — a concrete pin here would be re-exported every time
# /usr/bin/update re-sources this script.
export var_canvas_domain="${var_canvas_domain:-}"
export var_canvas_version="${var_canvas_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/canvas-lms-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="canvas-lms"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/canvas-lms/docker-compose.yml || ! -x /usr/local/bin/canvas-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # canvas-update re-downloads the SHA-256-verified pinned upstream
  # source tarball, builds the new web/postgres images before stopping
  # anything, takes a pg_dump backup, reinstalls gems/assets, runs
  # Canvas migrations and restarts the stack. Upstream publishes no
  # newer v* tag than the pin and no release digests to resolve a
  # "latest" tarball from, so the updater refuses any other tag: bump
  # the recorded pins in both scripts after verifying a newer upstream
  # snapshot (see install/canvas-lms-install.sh). An empty
  # var_canvas_version therefore means the pinned release, and an
  # already-current install is verified ready instead of rebuilt.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/canvas-update "${var_canvas_version:-}"; then
    msg_error "Updating ${APP} failed; check journalctl -u canvas-lms and docker compose -f /opt/canvas-lms/docker-compose.yml logs. Pre-update database dumps are kept in /opt/canvas-lms/backups."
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
canvas_url_host="${var_canvas_domain:-${IP}}"
if [[ "${canvas_url_host}" == *:* && "${canvas_url_host}" != \[*\] ]]; then
  canvas_url_host="[${canvas_url_host}]"
fi
# Scheme-less on purpose: Canvas serves plain HTTP on port 80 in this
# install. Terminate TLS in front (and set ssl: true in
# /opt/canvas-lms/source/config/domain.yml) before exposing it.
echo -e "${INFO}${YW} Access Canvas LMS using the following host (port 80, plain HTTP):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${canvas_url_host}${CL}"
echo -e "${INFO}${YW} First administrator: the email and generated password are in /opt/canvas-lms/.env (CANVAS_LMS_ADMIN_EMAIL / CANVAS_LMS_ADMIN_PASSWORD, mode 0600). Sign in and change the password right away.${CL}"

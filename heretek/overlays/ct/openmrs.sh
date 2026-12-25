#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/openmrs/openmrs-distro-referenceapplication

APP="OpenMRS"
var_tags="${var_tags:-healthcare;emr;medical}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

# Only exported variables reach the install script through lxc-attach.
export var_openmrs_version="${var_openmrs_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/openmrs-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="openmrs"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/openmrs/docker-compose.yml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local pinned=""
  if [[ -n "${var_openmrs_version:-}" && "${var_openmrs_version}" != "latest" ]]; then
    pinned="${var_openmrs_version#v}"
  fi

  # The Docker Hub tag stream is the release stream for the reference
  # application images (this distribution repo publishes no GitHub
  # releases); openmrs-update resolves the newest stable X.Y.Z tag and
  # its three image digests, refuses downgrades, snapshots .env, pulls
  # before touching the running stack and rolls the pin back if the
  # new release never becomes healthy.
  local latest_tag=""
  if [[ -n "$pinned" ]]; then
    latest_tag="$pinned"
  else
    latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      'https://hub.docker.com/v2/repositories/openmrs/openmrs-reference-application-3-backend/tags?page_size=100' |
      jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | .name' |
      sort -V | tail -n 1)"
  fi
  [[ "${latest_tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Could not resolve the latest ${APP} release tag from Docker Hub; leaving the installed version unchanged."
    exit 1
  }

  msg_info "Updating ${APP} to ${latest_tag}"
  if ! $STD /usr/local/bin/openmrs-update "${latest_tag}"; then
    msg_error "${APP} update failed; check: journalctl -u openmrs -n 50 (a pre-update .env snapshot is kept under /opt/openmrs/backups for manual recovery)."
    exit 1
  fi
  msg_ok "Updated ${APP} to ${latest_tag}"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080/openmrs/spa${CL}"
echo -e "${INFO}${YW} First login user is admin; read the generated initial password from /opt/openmrs/.env (OMRS_ADMIN_USER_PASSWORD, mode 0600) and sign in, then change it immediately.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openreplay.com

APP="OpenReplay"
var_tags="${var_tags:-analytics;session-replay;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-50}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl;
# the stack itself is upstream's documented Docker Compose deployment.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"
# No var_arm64: upstream documents x86 only (the backend services do not
# start below the documented minimums on other architectures).

# Only exported variables reach the install script through lxc-attach.
# All default empty on purpose: the install script supplies the pinned
# release default, and an empty var_openreplay_version inside the
# container means "latest" to update_script — a pinned default here would
# be re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin.
export var_openreplay_domain="${var_openreplay_domain:-}"
export var_openreplay_public_dns="${var_openreplay_public_dns:-}"
export var_openreplay_version="${var_openreplay_version:-}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/openreplay-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # openreplay-update delegates to upstream's own docker-upgrade.sh at the
  # target release tag: it backs up common.env (secrets, passwords,
  # domain), merges it into the new template, runs the database
  # migrations and recreates the stack. Nothing here reinvents that.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/openreplay-update "${var_openreplay_version:-latest}"; then
    msg_error "Updating ${APP} failed; check docker compose -f /opt/openreplay/scripts/docker-compose/docker-compose.yaml logs."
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
openreplay_url_host="${var_openreplay_domain:-openreplay.${IP}.nip.io}"
echo -e "${TAB}${GATEWAY}${BGN}https://${openreplay_url_host}${CL}"
echo -e "${INFO}${YW} Create your account at https://${openreplay_url_host}/signup${CL}"
echo -e "${INFO}${YW} With a private-DNS domain the certificate comes from OpenReplay's own Caddy authority, so browsers warn until each device trusts it.${CL}"

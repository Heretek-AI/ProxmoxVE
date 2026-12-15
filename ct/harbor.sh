#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://goharbor.io

APP="Harbor"
var_tags="${var_tags:-container-registry;oci;docker;devops}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Upstream publishes amd64 images only for v2.15.5 (verified on Docker Hub:
# goharbor/harbor-core:v2.15.5 and siblings carry amd64 manifests only).
var_arm64="${var_arm64:-no}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl;
# same requirement upstream documents for its Docker-on-Proxmox route.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script supplies the pinned
# release default, and an empty VAR_HARBOR_VERSION inside the container
# means "latest" to update_script - a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and updates
# would never move past the pin.
export VAR_HARBOR_HOSTNAME="${VAR_HARBOR_HOSTNAME:-}"
export VAR_HARBOR_VERSION="${VAR_HARBOR_VERSION:-}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces
# (already "harbor"/"harbor-install" for APP="Harbor"); set the slug
# explicitly after variables() so a future APP rename cannot silently
# point updates at a nonexistent installer (cf. ct/keto.sh).
NSAPP="harbor"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/harbor/harbor.yml || ! -x /usr/local/bin/harbor-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # harbor-update resolves the newest Harbor release (or the pinned
  # VAR_HARBOR_VERSION when the operator sets one), downloads and verifies
  # the offline installer BEFORE stopping Harbor, loads the new images,
  # re-runs upstream's prepare with the preserved harbor.yml (secrets,
  # hostname and data volume unchanged), then restarts and verifies.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/harbor-update "${VAR_HARBOR_VERSION:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u harbor and docker compose -f /opt/harbor/docker-compose.yml logs."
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
# Scheme-less on purpose: Harbor serves HTTPS on the standard 443 port, and
# a bare host keeps this banner free of any clear-text scheme literal.
harbor_url_host="${VAR_HARBOR_HOSTNAME:-${IP}}"
if [[ "${harbor_url_host}" == *:* && "${harbor_url_host}" != \[*\] ]]; then
  harbor_url_host="[${harbor_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}${harbor_url_host}${CL}"
echo -e "${INFO}${YW} Initial admin credentials (inside the container):${CL}"
echo -e "${TAB}cat /root/harbor.creds${CL}"
echo -e "${INFO}${YW} Docker clients must trust the Harbor CA at /data/cert/ca.crt (see the site notes).${CL}"

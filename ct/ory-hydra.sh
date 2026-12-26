#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/hydra | Docs: https://www.ory.sh/hydra/docs/

APP="Ory Hydra"
var_tags="${var_tags:-oauth2;oidc;authentication;security}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces and
# lowercasing ("oryhydra-install"); set the slug explicitly AFTER
# variables() so core always resolves install/ory-hydra-install.sh.
NSAPP="ory-hydra"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/ory-hydra/hydra ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "ory-hydra" "ory/hydra"; then
    # check_for_gh_release returns the RAW upstream tag (e.g. v26.2.0).
    # Normalize once and use the normalized value for the pin check and
    # for ory-hydra-deploy (whose URL/asset add the v/format).
    local RELEASE_VERSION="${CHECK_UPDATE_RELEASE#v}"

    # The pinned checksum only matches the release the installer shipped
    # with; a newer release must be pinned in both scripts before updating.
    # Check BEFORE downloading or touching the service.
    if [[ "$RELEASE_VERSION" != "26.2.0" ]]; then
      msg_error "Ory Hydra ${RELEASE_VERSION} is not pinned in ct/ory-hydra.sh and install/ory-hydra-install.sh yet; refusing to install an unverified build."
      exit 1
    fi

    msg_info "Updating ${APP} to ${RELEASE_VERSION}"
    # ory-hydra-deploy downloads and verifies the release before stopping
    # the service for the binary swap, and restarts it on failure.
    $STD /usr/local/bin/ory-hydra-deploy "$CHECK_UPDATE_RELEASE"
    msg_ok "Updated ${APP} to ${RELEASE_VERSION}"

    msg_info "Starting Service"
    systemctl start ory-hydra || exit 1
    if ! systemctl is-active --quiet ory-hydra; then
      msg_error "Ory Hydra failed to start after update; check: journalctl -u ory-hydra"
      exit 1
    fi
    msg_ok "Started Service"

    # Record the installed version for check_for_gh_release, which reads
    # $HOME/.ory-hydra; without this stamp every update re-downloads.
    printf '%s\n' "$RELEASE_VERSION" >"${HOME}/.ory-hydra"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Public API (OAuth2/OIDC discovery):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4444/.well-known/openid-configuration${CL}"
echo -e "${INFO}${YW} Admin API (keep internal; do not expose publicly):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4445${CL}"
echo -e "${INFO}${YW} Config (contains the system secret): /opt/ory-hydra/hydra.yaml${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ory/hydra | Docs: https://www.ory.sh/hydra/docs/

# APP doubles as the install-script slug: core builds
# install/<lowercased APP with spaces removed>-install.sh, so APP="Ory Hydra"
# would look for install/oryhydra-install.sh. Keep it "Hydra" (= hydra slug).
APP="Hydra"
var_tags="${var_tags:-oauth2;oidc;authentication;security}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function hydra_install_release() {
  local version="$1"
  local arch asset sha256 tarball
  arch="$(dpkg --print-architecture)"
  case "$arch" in
  amd64)
    asset="hydra_${version}-linux_sqlite_64bit.tar.gz"
    sha256="28baf98c6d5da617c905d5ca77826fe863db9f9edab8f72664c69a56bde56b5a"
    ;;
  arm64)
    asset="hydra_${version}-linux_sqlite_arm64.tar.gz"
    sha256="18e73ac632d2081b76fbceb03130803a63bdb9b8e2ecc3f06f4a6e6820cabe26"
    ;;
  *)
    msg_error "Unsupported architecture: ${arch} (only amd64 and arm64 have checksums pinned here)"
    return 1
    ;;
  esac
  tarball="$(mktemp)"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "https://github.com/ory/hydra/releases/download/v${version}/${asset}" -o "$tarball"
  echo "${sha256}  ${tarball}" | sha256sum -c --quiet - || {
    msg_error "The Hydra tarball does not match its SHA-256"
    return 1
  }
  tar -xzf "$tarball" -C /opt/hydra
  rm -f "$tarball"
  chmod +x /opt/hydra/hydra
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/hydra/hydra ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "hydra" "ory/hydra"; then
    msg_info "Stopping Service"
    systemctl stop hydra
    msg_ok "Stopped Service"

    msg_info "Updating ${APP} to ${CHECK_UPDATE_RELEASE}"
    # The pinned checksum only matches the release the installer shipped
    # with; a newer release must be pinned in both scripts before updating.
    if [[ "$CHECK_UPDATE_RELEASE" != "26.2.0" ]]; then
      msg_error "Hydra ${CHECK_UPDATE_RELEASE} is not pinned in ct/hydra.sh and install/hydra-install.sh yet; refusing to install an unverified build."
      systemctl start hydra
      exit 1
    fi
    hydra_install_release "$CHECK_UPDATE_RELEASE"
    msg_ok "Updated ${APP}"

    msg_info "Starting Service"
    systemctl start hydra
    msg_ok "Started Service"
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
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4444/.well-known/openid-configuration${CL}"
echo -e "${INFO}${YW} Admin API (keep internal; do not expose publicly):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4445${CL}"
echo -e "${INFO}${YW} Config (contains the system secret): /opt/hydra/hydra.yaml${CL}"

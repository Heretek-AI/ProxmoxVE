#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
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
  # Stage + verify BEFORE touching the live binary: extract to a temp
  # dir, smoke-test the staged binary, then atomically swap it in
  # (.new + mv). The running process keeps the old inode, and a failed
  # download/verify leaves the service running on the previous version.
  local staged
  staged="$(mktemp -d)"
  if ! tar -xzf "$tarball" -C "$staged"; then
    msg_error "Failed to extract the Hydra tarball"
    rm -rf "$staged" "$tarball"
    return 1
  fi
  rm -f "$tarball"
  if [[ ! -x "${staged}/hydra" ]] || ! "${staged}/hydra" --help >/dev/null 2>&1; then
    msg_error "Staged Hydra binary does not run; refusing to deploy"
    rm -rf "$staged"
    return 1
  fi
  install -m 0755 "${staged}/hydra" /opt/hydra/hydra.new || {
    msg_error "Failed to stage the Hydra binary"
    rm -rf "$staged"
    return 1
  }
  rm -rf "$staged"
  mv -f /opt/hydra/hydra.new /opt/hydra/hydra || {
    msg_error "Failed to install the Hydra binary"
    return 1
  }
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
    # check_for_gh_release returns the RAW upstream tag (e.g. v26.2.0).
    # Normalize once and use the normalized value for the pin check and
    # for hydra_install_release (whose URL/asset add the v/format).
    local RELEASE_VERSION="${CHECK_UPDATE_RELEASE#v}"

    # The pinned checksum only matches the release the installer shipped
    # with; a newer release must be pinned in both scripts before updating.
    # Check BEFORE downloading or touching the service.
    if [[ "$RELEASE_VERSION" != "26.2.0" ]]; then
      msg_error "Hydra ${RELEASE_VERSION} is not pinned in ct/hydra.sh and install/hydra-install.sh yet; refusing to install an unverified build."
      exit 1
    fi

    msg_info "Updating ${APP} to ${RELEASE_VERSION}"
    if ! hydra_install_release "$RELEASE_VERSION"; then
      msg_error "Failed to download/verify Hydra ${RELEASE_VERSION}; service left running on previous version"
      exit 1
    fi
    msg_ok "Updated ${APP} to ${RELEASE_VERSION}"

    msg_info "Restarting Service"
    if ! systemctl restart hydra; then
      msg_error "Failed to restart Hydra after update; attempting to start it again"
      systemctl start hydra || true
      if ! systemctl is-active --quiet hydra; then
        msg_error "Hydra failed to start after update; check: journalctl -u hydra"
        exit 1
      fi
    fi
    msg_ok "Started Service"

    # Record the installed version for check_for_gh_release, which reads
    # $HOME/.hydra; without this stamp every update re-downloads.
    printf '%s\n' "$RELEASE_VERSION" >"${HOME}/.hydra"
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

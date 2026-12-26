#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://unpoller.com

APP="Unpoller"
var_tags="${var_tags:-network;monitoring;prometheus;unifi}"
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/unpoller/up.conf ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "unpoller" "unpoller/unpoller"; then
    msg_info "Updating Unpoller"
    # check_for_gh_release already resolved the latest tag into
    # CHECK_UPDATE_RELEASE; reuse it instead of re-querying the API
    # with a curl | grep -m1 pipeline (grep exits early and curl
    # then fails with exit 23 under pipefail). UNPOLLER_VERSION is
    # an operator pin: when set it must match the resolved release.
    UNPOLLER_EMPTY=""
    UNPOLLER_RELEASE="${CHECK_UPDATE_RELEASE:-$UNPOLLER_EMPTY}"
    UNPOLLER_PINNED="${UNPOLLER_VERSION:-$UNPOLLER_EMPTY}"
    UNPOLLER_RESOLVED="${UNPOLLER_RELEASE#v}"
    if [[ -n "$UNPOLLER_PINNED" && "$UNPOLLER_PINNED" != "latest" ]]; then
      UNPOLLER_RESOLVED="${UNPOLLER_PINNED#v}"
    fi
    UNPOLLER_VERSION="$UNPOLLER_RESOLVED"
    [[ "$UNPOLLER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      msg_error "Could not resolve a valid Unpoller version (got: '${UNPOLLER_VERSION}')"
      exit 1
    }
    UNPOLLER_REPO="https://github.com/unpoller/unpoller/releases/download/v${UNPOLLER_VERSION}"

    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) UNPOLLER_DEB="unpoller_Tux_64-bit.deb" ;;
    arm64 | aarch64) UNPOLLER_DEB="unpoller_Tux_arm64.deb" ;;
    armhf | armv7l) UNPOLLER_DEB="unpoller_Tux_armv7.deb" ;;
    *)
      msg_error "Unsupported architecture for Unpoller: $(uname -m)"
      exit 1
      ;;
    esac

    UNPOLLER_TMP="$(mktemp -d)"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${UNPOLLER_REPO}/${UNPOLLER_DEB}" -o "${UNPOLLER_TMP}/${UNPOLLER_DEB}"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${UNPOLLER_REPO}/unpoller_${UNPOLLER_VERSION}_checksums.txt" \
      -o "${UNPOLLER_TMP}/unpoller_${UNPOLLER_VERSION}_checksums.txt"
    grep " ${UNPOLLER_DEB}\$" "${UNPOLLER_TMP}/unpoller_${UNPOLLER_VERSION}_checksums.txt" \
      >"${UNPOLLER_TMP}/expected.sha256"
    (cd "${UNPOLLER_TMP}" && sha256sum -c "expected.sha256" >/dev/null) || {
      msg_error "SHA256 verification failed for ${UNPOLLER_DEB}; refusing to update"
      rm -rf "${UNPOLLER_TMP}"
      exit 1
    }

    msg_info "Stopping Service"
    systemctl stop unpoller
    msg_ok "Stopped Service"

    # --force-confold keeps the operator-edited /etc/unpoller/up.conf (0600).
    dpkg -i --force-confold "${UNPOLLER_TMP}/${UNPOLLER_DEB}"
    $STD apt-get install -f -y
    printf '%s\n' "${UNPOLLER_VERSION}" >"$HOME/.unpoller"
    rm -rf "${UNPOLLER_TMP}"
    chmod 600 /etc/unpoller/up.conf
    msg_ok "Updated Unpoller"

    msg_info "Starting Service"
    systemctl start unpoller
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
echo -e "${INFO}${YW} Prometheus metrics endpoint:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9130/metrics${CL}"
echo -e "${INFO}${YW} Edit /etc/unpoller/up.conf (UniFi controller URL/user/password), then restart:${CL}"
echo -e "${TAB}${BGN}systemctl restart unpoller${CL}"

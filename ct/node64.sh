#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ipv64net/node64

APP="Node64"
var_tags="${var_tags:-monitoring;network;dns;healthchecks}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-2}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# Shared by install and update: the Debian package keeps /etc/default/node64
# (its conffile) across upgrades, so force-confold keeps local settings and
# never blocks on a prompt in an unattended container.
function node64_install_deb() {
  local deb_file="$1"
  $STD env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    -o Dpkg::Options::="--force-confold" "$deb_file"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/bin/node64 ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Test-only override: NODE64_SRC_DIR points at a directory holding a
  # locally built node64_<arch>.deb plus node64-deb.sha256 (same layout as
  # the upstream release). Unset in normal use, where the newest upstream
  # release is fetched from GitHub.
  DEB_TMP=$(mktemp -d)
  if [[ -n "${NODE64_SRC_DIR:-}" ]]; then
    [[ -d "$NODE64_SRC_DIR" ]] || {
      msg_error "NODE64_SRC_DIR is not a directory!"
      exit 1
    }
    LOCAL_DEB=$(find "$NODE64_SRC_DIR" -maxdepth 1 \( -name 'node64_*_amd64.deb' -o -name 'node64_amd64.deb' \) | head -n 1)
    [[ -n "$LOCAL_DEB" ]] || {
      msg_error "No amd64 .deb found in NODE64_SRC_DIR!"
      exit 1
    }
    SUMS_FILE="$NODE64_SRC_DIR/node64-deb.sha256"
    NEW_VERSION=$(dpkg-deb -f "$LOCAL_DEB" Version)
    msg_info "Updating ${APP} (${NEW_VERSION})"
  else
    msg_info "Checking for updates"
    LATEST_TAG=$(curl -fsSL --proto '=https' --tlsv1.2 https://api.github.com/repos/ipv64net/node64/releases/latest |
      grep -o '"tag_name": *"v[^"]*"' | head -n 1 | sed 's/.*"v\([^"]*\)"/\1/')
    [[ -n "$LATEST_TAG" ]] || {
      msg_error "Could not determine the latest ${APP} release!"
      rm -rf "$DEB_TMP"
      exit 1
    }
    NEW_VERSION="$LATEST_TAG"
    CURRENT_VERSION=$(dpkg-query -W -f '${Version}' node64 2>/dev/null || echo "")
    if [[ "$CURRENT_VERSION" == "$NEW_VERSION" ]]; then
      msg_ok "No update required; already at ${NEW_VERSION}."
      rm -rf "$DEB_TMP"
      exit
    fi
    msg_info "Downloading ${APP} ${NEW_VERSION}"
    LOCAL_DEB="$DEB_TMP/node64_${NEW_VERSION}_amd64.deb"
    SUMS_FILE="$DEB_TMP/node64-deb.sha256"
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$LOCAL_DEB" \
      "https://github.com/ipv64net/node64/releases/download/v${NEW_VERSION}/node64_${NEW_VERSION}_amd64.deb" || {
        msg_error "Download of ${APP} ${NEW_VERSION} failed!"
        rm -rf "$DEB_TMP"
        exit 1
      }
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$SUMS_FILE" \
      "https://github.com/ipv64net/node64/releases/download/v${NEW_VERSION}/node64-deb.sha256" || {
        msg_error "Download of the checksum file failed!"
        rm -rf "$DEB_TMP"
        exit 1
      }
  fi

  msg_info "Verifying Checksum"
  [[ -f "$SUMS_FILE" ]] || {
    msg_error "Checksum file missing!"
    rm -rf "$DEB_TMP"
    exit 1
  }
  EXPECTED=$(awk -v f="$(basename "$LOCAL_DEB")" '$2 == f || $2 == "*" f { print $1; exit }' "$SUMS_FILE")
  [[ "$EXPECTED" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "No checksum for $(basename "$LOCAL_DEB") in the checksum file!"
    rm -rf "$DEB_TMP"
    exit 1
  }
  ACTUAL=$(sha256sum "$LOCAL_DEB" | awk '{ print $1 }')
  [[ "$ACTUAL" == "$EXPECTED" ]] || {
    msg_error "Checksum mismatch!"
    rm -rf "$DEB_TMP"
    exit 1
  }
  msg_ok "Checksum Verified"

  msg_info "Updating ${APP} (${NEW_VERSION})"
  node64_install_deb "$LOCAL_DEB"
  rm -rf "$DEB_TMP"
  msg_ok "Updated ${APP} (${NEW_VERSION})"

  msg_info "Starting Service"
  systemctl start node64
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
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
printf -v _cs_link '%s%s%shttps://%s:8080%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}"
echo -e "${_cs_link}"
printf -v _cs_first '%s%s First start asks for language and an admin account (no default password). Confirm the self-signed certificate.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Settings: /etc/default/node64 — then: systemctl restart node64%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"

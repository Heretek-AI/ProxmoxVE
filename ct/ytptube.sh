#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/arabcoders/ytptube

APP="YTPTube"
var_tags="${var_tags:-media;downloads;youtube}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/ytptube/app/YTPTube ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  case "$(uname -m)" in
  x86_64) YTPTUBE_ARCH="amd64" ;;
  aarch64) YTPTUBE_ARCH="arm64" ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    exit 1
    ;;
  esac

  msg_info "Checking for a new ${APP} release"
  RELEASE_JSON="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/arabcoders/ytptube/releases/latest)" || {
      msg_error "Could not read the latest YTPTube release"
      exit 1
    }
  RELEASE="$(printf '%s' "$RELEASE_JSON" | jq -r '.tag_name')"
  YTPTUBE_ASSET="ytptube-Linux-${YTPTUBE_ARCH}-${RELEASE}.zip"
  EXPECTED_SHA256="$(printf '%s' "$RELEASE_JSON" |
    jq -r --arg asset "$YTPTUBE_ASSET" \
      '.assets[] | select(.name == $asset) | .digest' |
    sed 's/^sha256://')"
  [[ "$RELEASE" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Unexpected YTPTube release tag: ${RELEASE}"
    exit 1
  }
  [[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "No usable SHA256 digest for ${YTPTUBE_ASSET} in the release metadata"
    exit 1
  }
  CURRENT_RELEASE="$(cat /opt/ytptube/.installed-version 2>/dev/null || true)"
  if [[ "$CURRENT_RELEASE" == "$RELEASE" ]]; then
    msg_ok "YTPTube ${RELEASE} is already installed"
    exit 0
  fi
  msg_ok "YTPTube ${RELEASE} is available (installed: ${CURRENT_RELEASE:-unknown})"

  msg_info "Stopping Service"
  systemctl stop ytptube
  msg_ok "Stopped Service"

  YTPTUBE_TMP="$(mktemp -d)"
  fail_update() {
    msg_error "YTPTube update failed; restarting the previous version"
    rm -rf "$YTPTUBE_TMP"
    systemctl start ytptube 2>/dev/null || true
    exit 1
  }

  msg_info "Downloading YTPTube ${RELEASE}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 \
    "https://github.com/arabcoders/ytptube/releases/download/${RELEASE}/${YTPTUBE_ASSET}" \
    -o "$YTPTUBE_TMP/${YTPTUBE_ASSET}" || fail_update
  printf '%s  %s\n' "$EXPECTED_SHA256" "$YTPTUBE_TMP/${YTPTUBE_ASSET}" |
    sha256sum -c --quiet - || fail_update
  msg_ok "Downloaded YTPTube ${RELEASE}"

  msg_info "Updating YTPTube"
  unzip -q -o "$YTPTUBE_TMP/${YTPTUBE_ASSET}" -d "$YTPTUBE_TMP/extract" || fail_update
  YTPTUBE_STAGED="$YTPTUBE_TMP/extract/dist/YTPTube-${RELEASE}"
  [[ -x "$YTPTUBE_STAGED/YTPTube" ]] || fail_update
  mkdir -p "$YTPTUBE_TMP/app"
  cp -a "$YTPTUBE_STAGED/." "$YTPTUBE_TMP/app/" || fail_update
  rm -rf /opt/ytptube/app.previous
  mv /opt/ytptube/app /opt/ytptube/app.previous || fail_update
  mv "$YTPTUBE_TMP/app" /opt/ytptube/app || {
    rm -rf /opt/ytptube/app
    mv /opt/ytptube/app.previous /opt/ytptube/app
    fail_update
  }
  rm -rf "$YTPTUBE_TMP" /opt/ytptube/app.previous
  chown -R root:root /opt/ytptube/app
  chmod 0755 /opt/ytptube/app/YTPTube
  mkdir -p /opt/ytptube/config /opt/ytptube/downloads/files /opt/ytptube/downloads/tmp
  chown -R ytptube:ytptube /opt/ytptube/config /opt/ytptube/downloads
  chown ytptube:ytptube /opt/ytptube
  printf '%s\n' "$RELEASE" >/opt/ytptube/.installed-version
  msg_ok "Updated YTPTube"

  msg_info "Starting Service"
  systemctl daemon-reload
  systemctl start ytptube
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8081${CL}"
echo -e "${INFO}${YW} Create the first local account in the web interface.${CL}"

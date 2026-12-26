#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/aldostools/webMAN-MOD
# Upstream: https://github.com/aldostools/ps3netsrv (the standalone ps3netsrv
# project whose Linux builds are also shipped with webMAN-MOD; issue #306
# requested this app under the slug ps3-net-server in place of the older
# ps3netsrv slug, and both names serve the same server on TCP 38008).

APP="PS3 NET Server"
var_tags="${var_tags:-gaming;media;ps3}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
export var_ps3netsrv_content_dir="${var_ps3netsrv_content_dir:-/srv/ps3netsrv}"
export var_ps3netsrv_port="${var_ps3netsrv_port:-38008}"
export var_ps3netsrv_whitelist="${var_ps3netsrv_whitelist:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ps3-net-server-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="ps3-net-server"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/ps3netsrv ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if ! command -v jq >/dev/null 2>&1; then
    msg_error "jq is required to update ${APP}. Reinstall to install dependencies."
    exit
  fi

  msg_info "Checking for Updates"
  # ps3netsrv has no --help flag: with no arguments it prints usage (including
  # its build number) and exits non-zero. </dev/null ends its "Press ENTER"
  # prompt immediately; timeout guards against a hang.
  CURRENT_BUILD=$(timeout 5 /usr/local/bin/ps3netsrv </dev/null 2>&1 | grep -oE 'build [0-9]+[a-z]?' | awk '{print $2}' || true)
  RELEASE_JSON=$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/aldostools/ps3netsrv/releases/latest)
  LATEST_TAG=$(printf '%s' "$RELEASE_JSON" | jq -r '.tag_name // empty')
  if [[ -z "$LATEST_TAG" ]]; then
    msg_error "Could not determine the latest ${APP} release."
    exit 1
  fi
  if [[ "$CURRENT_BUILD" == "$LATEST_TAG" ]]; then
    msg_ok "${APP} is already at the latest version (${LATEST_TAG})."
    exit
  fi

  ASSET_NAME="ps3netsrv_${LATEST_TAG}_linux.zip"
  ASSET_URL=$(printf '%s' "$RELEASE_JSON" | jq -r --arg n "$ASSET_NAME" '.assets[] | select(.name == $n) | .browser_download_url // empty')
  ASSET_DIGEST=$(printf '%s' "$RELEASE_JSON" | jq -r --arg n "$ASSET_NAME" '.assets[] | select(.name == $n) | .digest // empty' | sed 's/^sha256://')
  if [[ -z "$ASSET_URL" || -z "$ASSET_DIGEST" ]]; then
    msg_error "Release asset ${ASSET_NAME} not found."
    exit 1
  fi

  WORK_DIR=$(mktemp -d)
  # mktemp honors TMPDIR, which may be relative: canonicalize before any
  # cd so "$WORK_DIR/..." paths (staged binary, validate log) keep
  # resolving to the work directory after the probe's cd.
  WORK_DIR="$(realpath "$WORK_DIR")"

  # Prepare (download, verify, extract, verify the staged binary runs)
  # BEFORE stopping the service: the framework error handler exits on
  # failure without restarting it, so any failure here must leave the
  # working service untouched.
  msg_info "Downloading ${APP} ${LATEST_TAG} (service keeps running)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 -o "$WORK_DIR/$ASSET_NAME" "$ASSET_URL"; then
    rm -rf "$WORK_DIR"
    msg_error "Failed to download ${APP} ${LATEST_TAG}; service left running"
    exit 1
  fi
  if ! printf '%s  %s\n' "$ASSET_DIGEST" "$WORK_DIR/$ASSET_NAME" | sha256sum -c --quiet -; then
    rm -rf "$WORK_DIR"
    msg_error "Downloaded ${APP} ${LATEST_TAG} archive failed SHA-256 verification; service left running"
    exit 1
  fi
  if ! $STD unzip -q -o "$WORK_DIR/$ASSET_NAME" -d "$WORK_DIR/extracted"; then
    rm -rf "$WORK_DIR"
    msg_error "Failed to extract downloaded ${APP} archive; service left running"
    exit 1
  fi
  if ! mkdir -p "$WORK_DIR/deb" ||
    ! dpkg-deb -x "$WORK_DIR/extracted/ps3netsrv_${LATEST_TAG}/ps3netsrv_debian-latest_amd64.deb" "$WORK_DIR/deb"; then
    rm -rf "$WORK_DIR"
    msg_error "Failed to unpack downloaded ${APP} package; service left running"
    exit 1
  fi
  STAGED_BINARY="$WORK_DIR/deb/usr/local/bin/ps3netsrv"
  if [[ ! -x "$STAGED_BINARY" ]]; then
    rm -rf "$WORK_DIR"
    msg_error "No ps3netsrv binary found in the downloaded archive; service left running"
    exit 1
  fi
  # ps3netsrv has no --help flag: with no arguments it prints usage
  # (including its build number) and exits non-zero. </dev/null ends its
  # "Press ENTER" prompt immediately; timeout guards against a hang.
  # Run from WORK_DIR, not the operator's cwd: upstream takes the server
  # path instead of printing usage when the cwd holds a content folder
  # such as GAMES or PS3ISO.
  (cd "$WORK_DIR" && timeout 5 "$STAGED_BINARY" </dev/null >"$WORK_DIR/validate.log" 2>&1) || true
  if ! grep -q "Usage:" "$WORK_DIR/validate.log" || ! grep -q "build ${LATEST_TAG}" "$WORK_DIR/validate.log"; then
    rm -rf "$WORK_DIR"
    msg_error "Downloaded ${APP} binary did not run as expected; service left running"
    exit 1
  fi

  msg_info "Stopping Service"
  if ! systemctl stop ps3netsrv; then
    rm -rf "$WORK_DIR"
    msg_error "Failed to stop ${APP} service; aborting update"
    exit 1
  fi
  msg_ok "Stopped Service"

  msg_info "Updating ${APP} to ${LATEST_TAG}"
  if ! install -m 0755 "$STAGED_BINARY" /usr/local/bin/ps3netsrv.new ||
    ! mv -f /usr/local/bin/ps3netsrv.new /usr/local/bin/ps3netsrv; then
    rm -f /usr/local/bin/ps3netsrv.new
    rm -rf "$WORK_DIR"
    msg_error "Failed to install staged ${APP} binary; restarting existing service"
    systemctl start ps3netsrv || true
    exit 1
  fi
  rm -rf "$WORK_DIR"
  msg_ok "Updated ${APP}"

  msg_info "Starting Service"
  systemctl start ps3netsrv
  msg_ok "Started Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Point your PS3 (webMAN/netiso) at this server:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:${var_ps3netsrv_port}${CL}"
echo -e "${INFO}${YW} Content directory: ${var_ps3netsrv_content_dir} (bind-mount your game library there)${CL}"

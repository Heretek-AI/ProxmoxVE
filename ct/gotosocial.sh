#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://codeberg.org/superseriousbusiness/gotosocial

APP="GoToSocial"
var_tags="${var_tags:-social;activitypub;fediverse}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_gotosocial_host to your public domain before creating the
# container to seed host/protocol for real federation use; empty
# seeds the container LAN address over http for local testing.
export var_gotosocial_host="${var_gotosocial_host:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/gotosocial-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("gotosocial" would
# survive lowercasing, but pin it explicitly like ct/bewcloud.sh does).
NSAPP="gotosocial"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/gotosocial/gotosocial ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Download, checksum-verify and stage the pinned upstream release
  # tarball BEFORE touching the running service, so a failed transfer
  # or verification leaves the running GoToSocial untouched. Only the
  # binary and the web/ asset tree are replaced (from the staged
  # tarball); config.yaml, storage/ and sqlite.db are never touched,
  # so operator edits and instance data survive the update. The
  # server applies database migrations itself on startup.
  local GOTOSOCIAL_VERSION="0.22.6"
  local GOTOSOCIAL_SHA256_AMD64="a5a587fe04a6b24fa41409c5630a8580103a2b01f4056167fa6465a8f329c88b"
  local GOTOSOCIAL_SHA256_ARM64="949e6b4fca26530308774c3cf27f359ef6a0c7889d340886e702cb5fb36534ca"
  local GOTOSOCIAL_ARCH GOTOSOCIAL_SHA256 GOTOSOCIAL_TARBALL GOTOSOCIAL_URL GOTOSOCIAL_TMP
  case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
  amd64 | x86_64)
    GOTOSOCIAL_ARCH="linux_amd64"
    GOTOSOCIAL_SHA256="$GOTOSOCIAL_SHA256_AMD64"
    ;;
  arm64 | aarch64)
    GOTOSOCIAL_ARCH="linux_arm64"
    GOTOSOCIAL_SHA256="$GOTOSOCIAL_SHA256_ARM64"
    ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"
    exit 1
    ;;
  esac

  GOTOSOCIAL_TARBALL="gotosocial_${GOTOSOCIAL_VERSION}_${GOTOSOCIAL_ARCH}.tar.gz"
  GOTOSOCIAL_URL="https://codeberg.org/superseriousbusiness/gotosocial/releases/download/v${GOTOSOCIAL_VERSION}/${GOTOSOCIAL_TARBALL}"
  GOTOSOCIAL_TMP="$(mktemp -d)"
  msg_info "Downloading GoToSocial ${GOTOSOCIAL_VERSION} (${GOTOSOCIAL_ARCH})"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${GOTOSOCIAL_TMP}/${GOTOSOCIAL_TARBALL}" "$GOTOSOCIAL_URL"; then
    msg_error "Download of ${GOTOSOCIAL_TARBALL} failed; refusing to update."
    rm -rf "$GOTOSOCIAL_TMP"
    exit 1
  fi
  if ! echo "${GOTOSOCIAL_SHA256}  ${GOTOSOCIAL_TMP}/${GOTOSOCIAL_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${GOTOSOCIAL_TARBALL}; refusing to update."
    rm -rf "$GOTOSOCIAL_TMP"
    exit 1
  fi
  msg_ok "Verified GoToSocial package checksum"

  mkdir -p "${GOTOSOCIAL_TMP}/stage"
  if ! tar -xzf "${GOTOSOCIAL_TMP}/${GOTOSOCIAL_TARBALL}" -C "${GOTOSOCIAL_TMP}/stage"; then
    msg_error "Failed to extract ${GOTOSOCIAL_TARBALL}; refusing to update."
    rm -rf "$GOTOSOCIAL_TMP"
    exit 1
  fi
  if [[ ! -x "${GOTOSOCIAL_TMP}/stage/gotosocial" || ! -d "${GOTOSOCIAL_TMP}/stage/web" ]]; then
    msg_error "Staged GoToSocial release is incomplete (missing binary or web assets); refusing to update."
    rm -rf "$GOTOSOCIAL_TMP"
    exit 1
  fi

  msg_info "Stopping GoToSocial Service"
  systemctl stop gotosocial
  msg_ok "Stopped GoToSocial Service"

  msg_info "Updating GoToSocial ${GOTOSOCIAL_VERSION}"
  install -m 0755 "${GOTOSOCIAL_TMP}/stage/gotosocial" /opt/gotosocial/gotosocial
  rm -rf /opt/gotosocial/web
  cp -r "${GOTOSOCIAL_TMP}/stage/web" /opt/gotosocial/web
  chown gotosocial:gotosocial /opt/gotosocial/gotosocial
  chown -R gotosocial:gotosocial /opt/gotosocial/web
  rm -rf "$GOTOSOCIAL_TMP"
  msg_ok "Updated GoToSocial ${GOTOSOCIAL_VERSION}"

  msg_info "Starting GoToSocial Service"
  if ! systemctl start gotosocial; then
    msg_error "Failed to start GoToSocial. Check: journalctl -u gotosocial"
    exit 1
  fi

  # systemctl start can succeed before GoToSocial opens its listener
  # (first start compiles Wazero artifacts), so repeat the installer's
  # readiness check before reporting success: service active AND the
  # configured port accepting TCP connections. The port is parsed from
  # the operator config (default 8080 otherwise).
  local GOTOSOCIAL_PORT_FILE="/opt/gotosocial/config.yaml"
  local GOTOSOCIAL_PORT="8080"
  local parsed_port=""
  if [[ -f "$GOTOSOCIAL_PORT_FILE" ]]; then
    parsed_port="$(sed -n 's/^port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$GOTOSOCIAL_PORT_FILE" | head -n 1)"
    if [[ "$parsed_port" =~ ^[0-9]+$ ]] && ((10#${parsed_port} >= 1 && 10#${parsed_port} <= 65535)); then
      GOTOSOCIAL_PORT="$parsed_port"
    fi
  fi
  local GOTOSOCIAL_HEALTHY=""
  local GOTOSOCIAL_HEALTH_DEADLINE=$((SECONDS + 60))
  while ((SECONDS < GOTOSOCIAL_HEALTH_DEADLINE)); do
    if systemctl is-active --quiet gotosocial &&
      timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${GOTOSOCIAL_PORT}" 2>/dev/null; then
      GOTOSOCIAL_HEALTHY="yes"
      break
    fi
    sleep 1
  done
  if [[ -z "$GOTOSOCIAL_HEALTHY" ]]; then
    msg_error "GoToSocial did not become healthy within 60 seconds after restart (port: ${GOTOSOCIAL_PORT}). Check: journalctl -u gotosocial"
    exit 1
  fi
  msg_ok "Started GoToSocial Service"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Config: /opt/gotosocial/config.yaml (host/protocol are seeded for LAN use; set your public domain + https there before federating for real).${CL}"
echo -e "${INFO}${YW} Create the first admin with: runuser -u gotosocial -- /opt/gotosocial/gotosocial --config-path /opt/gotosocial/config.yaml admin account create --username admin --email admin@example.org --password '<choose-one>', then promote it.${CL}"

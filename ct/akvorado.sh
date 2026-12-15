#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/akvorado/akvorado

APP="Akvorado"
var_tags="${var_tags:-network;netflow;monitoring}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-50}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /etc/akvorado/akvorado.yaml ]]; then
    msg_error "[Akvorado] No Installation Found!"
    exit
  fi

  # Pinned upstream release, identical to install/akvorado-install.sh. The
  # binary is downloaded and checksum-verified BEFORE anything running is
  # touched, and the preserved operator config is validated with the new
  # binary before the swap, so a failed transfer, verification or config
  # check leaves the running stack untouched. Only the Akvorado binary is
  # replaced here; Kafka and ClickHouse are managed separately (apt/tarball)
  # and their data/config are never touched by this update.
  local AKVORADO_VERSION="2026.12.0"
  local AKVORADO_SHA256_AMD64="125188d64c4753b76ff890bbe25a78b257ecae74f6d359b26467381d30e87959"
  local AKVORADO_SHA256_ARM64="ea7824d6526ffec37c30a00f7cd12bf4c68a9bb170ce6595ccedd478d63df365"
  local AKVORADO_ARCH AKVORADO_SHA256
  case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
  amd64)
    AKVORADO_ARCH="amd64"
    AKVORADO_SHA256="$AKVORADO_SHA256_AMD64"
    ;;
  arm64)
    AKVORADO_ARCH="arm64"
    AKVORADO_SHA256="$AKVORADO_SHA256_ARM64"
    ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"; exit 1
    ;;
  esac

  local AKVORADO_BIN="akvorado-${AKVORADO_ARCH}"
  local AKVORADO_URL="https://github.com/akvorado/akvorado/releases/download/v${AKVORADO_VERSION}/${AKVORADO_BIN}"
  local AKVORADO_TMP
  AKVORADO_TMP="$(mktemp -d)"
  msg_info "Downloading Akvorado ${AKVORADO_VERSION} (${AKVORADO_ARCH})"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${AKVORADO_TMP}/akvorado" "$AKVORADO_URL"; then
    msg_error "Download of ${AKVORADO_BIN} failed; running Akvorado left untouched."
    rm -rf "$AKVORADO_TMP"
    exit 1
  fi
  if ! echo "${AKVORADO_SHA256}  ${AKVORADO_TMP}/akvorado" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${AKVORADO_BIN}; refusing to update."
    rm -rf "$AKVORADO_TMP"
    exit 1
  fi
  msg_ok "Verified Akvorado binary checksum"
  chmod 755 "${AKVORADO_TMP}/akvorado"

  # Validate the preserved operator config with the NEW binary before the
  # swap, so an invalid edit (or a binary/config mismatch) cannot stop the
  # running stack.
  if ! "${AKVORADO_TMP}/akvorado" orchestrator /etc/akvorado/akvorado.yaml --check >/dev/null 2>&1; then
    msg_error "Akvorado configuration is invalid for ${AKVORADO_VERSION}; refusing to update. Dump details with: akvorado orchestrator /etc/akvorado/akvorado.yaml --dump --check"
    rm -rf "$AKVORADO_TMP"
    exit 1
  fi
  msg_ok "Validated Akvorado configuration"

  msg_info "Installing Akvorado ${AKVORADO_VERSION}"
  # Rename-over swap (never truncate a running executable in place); the
  # running processes keep the old inode until the restarts below.
  if ! install -m 0755 "${AKVORADO_TMP}/akvorado" "/usr/local/bin/.akvorado.new.$$" ||
    ! mv -f "/usr/local/bin/.akvorado.new.$$" /usr/local/bin/akvorado; then
    msg_error "Failed to install ${AKVORADO_BIN}; the running service was not restarted."
    rm -rf "$AKVORADO_TMP" "/usr/local/bin/.akvorado.new.$$"
    exit 1
  fi
  rm -rf "$AKVORADO_TMP"
  msg_ok "Installed Akvorado ${AKVORADO_VERSION}"

  # Bounded readiness helpers (subshell probe closes the test connection).
  wait_for_tcp_port() {
    local port="$1"
    local deadline=$((SECONDS + 60))
    while ((SECONDS < deadline)); do
      if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
        return 0
      fi
      sleep 2
    done
    return 1
  }

  wait_for_http_port() {
    local port="$1"
    local deadline=$((SECONDS + 60))
    local code=""
    while ((SECONDS < deadline)); do
      code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
      if [[ -n "$code" && "$code" != "000" ]]; then
        return 0
      fi
      sleep 2
    done
    return 1
  }

  # Restart order matters: the orchestrator first (it applies ClickHouse
  # migrations and serves configuration), then the services that fetch
  # their configuration from it.
  msg_info "Restarting Akvorado Orchestrator"
  if ! systemctl restart akvorado-orchestrator; then
    msg_error "Failed to restart akvorado-orchestrator ${AKVORADO_VERSION}. Check: journalctl -u akvorado-orchestrator"
    exit 1
  fi
  msg_ok "Restarted Akvorado Orchestrator"

  msg_info "Waiting for Akvorado Orchestrator"
  if ! wait_for_tcp_port 18080; then
    msg_error "Akvorado orchestrator did not become healthy within 60 seconds after restart. Check: journalctl -u akvorado-orchestrator"
    exit 1
  fi
  msg_ok "Akvorado orchestrator is healthy"

  msg_info "Restarting Akvorado Inlet, Outlet and Console"
  if ! systemctl restart akvorado-inlet akvorado-outlet akvorado-console; then
    msg_error "Failed to restart Akvorado services ${AKVORADO_VERSION}. Check: journalctl -u akvorado-inlet -u akvorado-outlet -u akvorado-console"
    exit 1
  fi
  msg_ok "Restarted Akvorado Services"

  msg_info "Waiting for Akvorado Console"
  if ! wait_for_http_port 8080; then
    msg_error "Akvorado console did not become healthy within 60 seconds after restart. Check: journalctl -u akvorado-console"
    exit 1
  fi
  msg_ok "Akvorado console is healthy"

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
echo -e "${INFO}${YW}Point your exporters at this container: NetFlow UDP 2055, IPFIX UDP 4739, sFlow UDP 6343.${CL}"
echo -e "${INFO}${YW}Optional BMP route feed: TCP 10179. Edit /etc/akvorado/akvorado.yaml, then restart akvorado-orchestrator.${CL}"

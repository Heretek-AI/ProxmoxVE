#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://nats.io/

APP="NATS"
var_tags="${var_tags:-messaging;nats;jetstream}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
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

  if [[ ! -f /etc/nats/nats.conf ]]; then
    msg_error "[NATS] No Installation Found!"
    exit
  fi

  # Download and checksum-verify the pinned .deb BEFORE touching the
  # running service, so a failed transfer or verification leaves the
  # running nats-server untouched. dpkg installs the new binary while
  # the old process keeps running; only the restart below switches to
  # it. The config file and the JetStream data directory are never
  # touched by the update (the .deb ships no config files).
  local NATS_VERSION="2.15.3"
  local NATS_SHA256_AMD64="c22081911d759d886655491c30a9ce676813dd3f4c4e9d64c7ed91239069d9fe"
  local NATS_SHA256_ARM64="603e102b4d06b7ca1cf82316c66646510578f413f215c18fc0ea5fd3ba0e4758"
  local NATS_ARCH NATS_SHA256
  case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
  amd64)
    NATS_ARCH="amd64"
    NATS_SHA256="$NATS_SHA256_AMD64"
    ;;
  arm64)
    NATS_ARCH="arm64"
    NATS_SHA256="$NATS_SHA256_ARM64"
    ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"; exit 1
    ;;
  esac

  local NATS_DEB="nats-server-v${NATS_VERSION}-${NATS_ARCH}.deb"
  local NATS_URL="https://github.com/nats-io/nats-server/releases/download/v${NATS_VERSION}/${NATS_DEB}"
  local NATS_TMP
  NATS_TMP="$(mktemp -d)"
  msg_info "Downloading NATS server ${NATS_VERSION} (${NATS_ARCH})"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${NATS_TMP}/${NATS_DEB}" "$NATS_URL"
  if ! echo "${NATS_SHA256}  ${NATS_TMP}/${NATS_DEB}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${NATS_DEB}; refusing to update."
    rm -rf "$NATS_TMP"
    exit 1
  fi
  msg_ok "Verified NATS server package checksum"

  msg_info "Installing NATS server ${NATS_VERSION}"
  if ! dpkg -i "${NATS_TMP}/${NATS_DEB}"; then
    msg_error "dpkg failed to install ${NATS_DEB}; the running service was not restarted."
    rm -rf "$NATS_TMP"
    exit 1
  fi
  $STD apt-get install -f -y
  rm -rf "$NATS_TMP"
  msg_ok "Installed NATS server ${NATS_VERSION}"

  # Validate the operator config with the newly installed binary BEFORE
  # restarting, so an invalid edit cannot stop the running daemon and
  # leave the container with no NATS at all (Type=simple would otherwise
  # report success before the new process reads its config and exits).
  if [[ -f /etc/nats/nats.conf ]]; then
    if ! /usr/bin/nats-server -t -c /etc/nats/nats.conf >/dev/null 2>&1; then
      msg_error "NATS configuration is invalid; refusing to restart. Check: nats-server -t -c /etc/nats/nats.conf"
      exit 1
    fi
    msg_ok "Validated NATS configuration"
  fi

  # Readiness must target the operator's monitoring endpoint, not a
  # hardcoded port: an operator may have changed monitor_port in the
  # preserved config (default 8222). Parse the effective value (last
  # uncommented monitor_port wins in NATS config semantics for a scalar;
  # fall back to 8222 when absent or not a plain port number).
  local NATS_MONITOR_PORT="8222"
  if [[ -f /etc/nats/nats.conf ]]; then
    local _parsed_port
    _parsed_port="$(sed -n 's/^[[:space:]]*monitor_port[[:space:]]*:[[:space:]]*["'"'"']\?\([0-9][0-9]*\)["'"'"']\?[[:space:]]*\(#.*\)\?$/\1/p' /etc/nats/nats.conf | tail -n 1)"
    if [[ "$_parsed_port" =~ ^[0-9]+$ ]] && ((10#${_parsed_port} >= 1 && 10#${_parsed_port} <= 65535)); then
      NATS_MONITOR_PORT="$_parsed_port"
    fi
  fi

  msg_info "Restarting NATS Service"
  if ! systemctl restart nats-server; then
    msg_error "Failed to restart nats-server ${NATS_VERSION}. Check: journalctl -u nats-server"
    exit 1
  fi
  msg_ok "Restarted NATS Service"

  msg_info "Waiting for NATS server to become healthy"
  local NATS_HEALTHY=""
  local NATS_HEALTH_DEADLINE=$((SECONDS + 30))
  local NATS_TIME_LEFT NATS_CURL_MAX_TIME
  while ((SECONDS < NATS_HEALTH_DEADLINE)); do
    NATS_TIME_LEFT=$((NATS_HEALTH_DEADLINE - SECONDS))
    if ((NATS_TIME_LEFT <= 0)); then
      break
    fi
    NATS_CURL_MAX_TIME="${NATS_TIME_LEFT}"
    if ((NATS_CURL_MAX_TIME > 5)); then
      NATS_CURL_MAX_TIME=5
    fi
    if curl -fsS --connect-timeout 2 --max-time "${NATS_CURL_MAX_TIME}" "http://127.0.0.1:${NATS_MONITOR_PORT}/healthz" >/dev/null 2>&1; then
      NATS_HEALTHY="yes"
      break
    fi
    NATS_TIME_LEFT=$((NATS_HEALTH_DEADLINE - SECONDS))
    if ((NATS_TIME_LEFT > 1)); then
      NATS_TIME_LEFT=1
    fi
    if ((NATS_TIME_LEFT > 0)); then
      sleep "${NATS_TIME_LEFT}"
    fi
  done
  if [[ -z "$NATS_HEALTHY" ]]; then
    msg_error "NATS server did not become healthy within 30 seconds after restart. Check: journalctl -u nats-server"
    exit 1
  fi
  msg_ok "NATS server is healthy"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}NATS client endpoint (no authentication or TLS by default):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:4222${CL}"
echo -e "${INFO}${YW}Monitoring endpoint: http://${IP}:8222/healthz${CL}"
echo -e "${INFO}${YW}Keep ports 4222/8222 on a trusted network only. Enable auth and TLS before exposing NATS beyond your LAN.${CL}"

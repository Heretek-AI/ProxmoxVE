#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://opensearch.org/

APP="OpenSearch"
var_tags="${var_tags:-search;opensearch;analytics}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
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

  if [[ ! -f /etc/opensearch/opensearch.yml ]]; then
    msg_error "[OpenSearch] No Installation Found!"
    exit
  fi

  # Download and checksum-verify the pinned .deb BEFORE touching the
  # running service, so a failed transfer or verification leaves the
  # running opensearch untouched. The .deb preinst stops the service
  # during the upgrade and its postinst starts it again when enabled;
  # the explicit restart and health probe below then prove the new
  # binary is the one answering. --force-confold preserves the
  # operator config (opensearch.yml and jvm.options are .deb
  # conffiles), so single-node lines and heap settings survive.
  local OPENSEARCH_VERSION="3.10.1"
  local OPENSEARCH_SHA512_AMD64="42fe014d5a19ca46220ebffaed3f477d92c5a55b7970cf4a17be95a32127b97b041336d886d84582890b5880550ddf9761453cc7fed208e67ed8354e87e0e636"
  local OPENSEARCH_SHA512_ARM64="fa9601f3257cd8dcc097ce42c3b1eaf8b45d47911ba25d27feb5fb7011c0ff63ba7a442b8b57b01fe9bbede83d05be9fd9a1e75ba5804d84863776280a9d733d"
  local OPENSEARCH_ARCH OPENSEARCH_SHA512
  case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
  amd64)
    OPENSEARCH_ARCH="x64"
    OPENSEARCH_SHA512="$OPENSEARCH_SHA512_AMD64"
    ;;
  arm64)
    OPENSEARCH_ARCH="arm64"
    OPENSEARCH_SHA512="$OPENSEARCH_SHA512_ARM64"
    ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"; exit 1
    ;;
  esac

  local OPENSEARCH_DEB="opensearch-${OPENSEARCH_VERSION}-linux-${OPENSEARCH_ARCH}.deb"
  local OPENSEARCH_URL="https://artifacts.opensearch.org/releases/bundle/opensearch/${OPENSEARCH_VERSION}/${OPENSEARCH_DEB}"
  local OPENSEARCH_TMP
  OPENSEARCH_TMP="$(mktemp -d)"
  msg_info "Downloading OpenSearch ${OPENSEARCH_VERSION} (${OPENSEARCH_ARCH})"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OPENSEARCH_TMP}/${OPENSEARCH_DEB}" "$OPENSEARCH_URL"
  if ! echo "${OPENSEARCH_SHA512}  ${OPENSEARCH_TMP}/${OPENSEARCH_DEB}" | sha512sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${OPENSEARCH_DEB}; refusing to update."
    rm -rf "$OPENSEARCH_TMP"
    exit 1
  fi
  msg_ok "Verified OpenSearch package checksum"

  msg_info "Installing OpenSearch ${OPENSEARCH_VERSION}"
  # The .deb postinst runs the security demo-configuration script on
  # every configure unless DISABLE_INSTALL_DEMO_CONFIG=true; that
  # script fails dpkg without OPENSEARCH_INITIAL_ADMIN_PASSWORD while
  # the shipped admin password is still the default. Always skip the
  # demo configuration here, and re-apply DISABLE_SECURITY_PLUGIN=true
  # only when the current config still carries the installer's
  # disabled line, so an operator who later enabled the security
  # plugin keeps it enabled across updates.
  local -a OPENSEARCH_DPKG_ENV=("DISABLE_INSTALL_DEMO_CONFIG=true")
  if grep -qE '^[[:space:]]*plugins\.security\.disabled[[:space:]]*:[[:space:]]*true' /etc/opensearch/opensearch.yml; then
    OPENSEARCH_DPKG_ENV+=("DISABLE_SECURITY_PLUGIN=true")
  fi
  if ! env "${OPENSEARCH_DPKG_ENV[@]}" dpkg -i --force-confold "${OPENSEARCH_TMP}/${OPENSEARCH_DEB}"; then
    msg_error "dpkg failed to install ${OPENSEARCH_DEB}; check: journalctl -u opensearch"
    rm -rf "$OPENSEARCH_TMP"
    exit 1
  fi
  $STD apt-get install -f -y
  rm -rf "$OPENSEARCH_TMP"
  msg_ok "Installed OpenSearch ${OPENSEARCH_VERSION}"

  # The .deb ships the bundled JDK and points OPENSEARCH_JAVA_HOME at it
  # in /etc/default/opensearch; confirm the env file still exports it
  # before restarting, so an operator edit cannot leave the daemon
  # without a Java home. Bundled JRE only exists since the packaged
  # install; a tarball-style layout under /opt/opensearch is not used here.
  if [[ ! -f /etc/default/opensearch ]] || ! grep -qE '^[[:space:]]*OPENSEARCH_JAVA_HOME=' /etc/default/opensearch; then
    msg_error "OPENSEARCH_JAVA_HOME is not set in /etc/default/opensearch; refusing to restart. Check the packaged JDK path."
    exit 1
  fi
  msg_ok "Confirmed OPENSEARCH_JAVA_HOME in /etc/default/opensearch"

  # Readiness must target the operator's configured REST port, not a
  # hardcoded one: an operator may have changed http.port in the
  # preserved config (default 9200). Parse the effective value (last
  # uncommented http.port wins); fall back to 9200 when absent.
  local OPENSEARCH_PORT="9200"
  if [[ -f /etc/opensearch/opensearch.yml ]]; then
    local _parsed_port
    _parsed_port="$(sed -n 's/^[[:space:]]*http\.port[[:space:]]*:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*\(#.*\)\?$/\1/p' /etc/opensearch/opensearch.yml | tail -n 1)"
    if [[ "$_parsed_port" =~ ^[0-9]+$ ]] && ((10#${_parsed_port} >= 1 && 10#${_parsed_port} <= 65535)); then
      OPENSEARCH_PORT="$_parsed_port"
    fi
  fi

  msg_info "Restarting OpenSearch Service"
  if ! systemctl restart opensearch; then
    msg_error "Failed to restart opensearch ${OPENSEARCH_VERSION}. Check: journalctl -u opensearch"
    exit 1
  fi
  msg_ok "Restarted OpenSearch Service"

  msg_info "Waiting for OpenSearch to become healthy"
  local OPENSEARCH_HEALTHY=""
  local OPENSEARCH_HEALTH_DEADLINE=$((SECONDS + 180))
  local OPENSEARCH_TIME_LEFT OPENSEARCH_CURL_MAX_TIME
  while ((SECONDS < OPENSEARCH_HEALTH_DEADLINE)); do
    OPENSEARCH_TIME_LEFT=$((OPENSEARCH_HEALTH_DEADLINE - SECONDS))
    if ((OPENSEARCH_TIME_LEFT <= 0)); then
      break
    fi
    OPENSEARCH_CURL_MAX_TIME="${OPENSEARCH_TIME_LEFT}"
    if ((OPENSEARCH_CURL_MAX_TIME > 5)); then
      OPENSEARCH_CURL_MAX_TIME=5
    fi
    # Installer posture is plain HTTP with the security plugin
    # disabled; if an operator enabled the plugin (HTTPS + auth), the
    # plain-HTTP probe fails fast and the HTTPS probe without -f
    # accepts the completed 401 response as proof the node is up.
    if curl -fsS --connect-timeout 2 --max-time "${OPENSEARCH_CURL_MAX_TIME}" "http://127.0.0.1:${OPENSEARCH_PORT}/" >/dev/null 2>&1 ||
      curl -ksS --connect-timeout 2 --max-time "${OPENSEARCH_CURL_MAX_TIME}" "https://127.0.0.1:${OPENSEARCH_PORT}/" >/dev/null 2>&1; then
      OPENSEARCH_HEALTHY="yes"
      break
    fi
    OPENSEARCH_TIME_LEFT=$((OPENSEARCH_HEALTH_DEADLINE - SECONDS))
    if ((OPENSEARCH_TIME_LEFT > 1)); then
      OPENSEARCH_TIME_LEFT=1
    fi
    if ((OPENSEARCH_TIME_LEFT > 0)); then
      sleep "${OPENSEARCH_TIME_LEFT}"
    fi
  done
  if [[ -z "$OPENSEARCH_HEALTHY" ]]; then
    msg_error "OpenSearch did not become healthy within 180 seconds after restart. Check: journalctl -u opensearch"
    exit 1
  fi
  msg_ok "OpenSearch is healthy"

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}REST API (loopback bind, security plugin disabled, no authentication):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9200${CL}"
echo -e "${INFO}${YW}Before exposing the API beyond loopback, enable the security plugin (see the OpenSearch JSON notes) and only then set network.host to the container IP in /etc/opensearch/opensearch.yml, followed by: systemctl restart opensearch${CL}"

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

  # The verified .deb ships a bundled JDK and leaves OPENSEARCH_JAVA_HOME
  # commented out in /etc/default/opensearch; the launcher falls back to
  # that bundled JDK when the variable is absent or empty (and to
  # JAVA_HOME before that), so an unset/commented/empty value is the
  # packaged default and must NOT fail the update. Only a non-empty
  # explicit value is validated: it must be an existing directory, so
  # a broken operator override is caught before the restart instead
  # of leaving the daemon without Java. The value is parsed per
  # systemd EnvironmentFile rules without evaluating the file as
  # shell code. systemd has no inline comments in this context:
  # an unquoted '#' (interior or after whitespace) is literal, so
  # `/opt/java # jdk` reaches the service unchanged. A quoted
  # value keeps its interior verbatim, and any text after the
  # closing quote is CONCATENATED (separator whitespace dropped):
  # `"/opt/jdk" # note` yields `/opt/jdk# note`, not `/opt/jdk`.
  if [[ -f /etc/default/opensearch ]] && grep -qE '^[[:space:]]*OPENSEARCH_JAVA_HOME[[:space:]]*=' /etc/default/opensearch; then
    local _os_java_home
    _os_java_home="$(sed -n 's/^[[:space:]]*OPENSEARCH_JAVA_HOME[[:space:]]*=[[:space:]]*//p' /etc/default/opensearch | tail -n 1)"
    _os_java_home="$(printf '%s' "$_os_java_home" | sed -e 's/[[:space:]]*$//')"
    case "$_os_java_home" in
    \"*\"* | \'*\'*)
      # Quoted-start value: consume segment by segment. A quoted
      # segment contributes its interior; whitespace between
      # segments is dropped; an unquoted segment (including any
      # '#') is appended literally to the end of the value.
      local _os_quote="${_os_java_home:0:1}"
      local _os_rest="$_os_java_home"
      local _os_parsed=""
      while [[ -n "$_os_rest" ]]; do
        if [[ "$_os_rest" =~ ^[[:space:]]*(.*)$ ]]; then
          _os_rest="${BASH_REMATCH[1]}"
        fi
        [[ -n "$_os_rest" ]] || break
        if [[ "${_os_rest:0:1}" == "$_os_quote" ]]; then
          _os_rest="${_os_rest:1}"
          if [[ "$_os_rest" == *"$_os_quote"* ]]; then
            _os_parsed+="${_os_rest%%"$_os_quote"*}"
            _os_rest="${_os_rest#*"$_os_quote"}"
          else
            _os_parsed+="$_os_rest"
            _os_rest=""
          fi
        else
          _os_parsed+="$_os_rest"
          _os_rest=""
        fi
      done
      _os_java_home="$_os_parsed"
      ;;
    *)
      # Unquoted: everything is literal (no inline comments in
      # systemd EnvironmentFile); only trailing whitespace,
      # already trimmed above, is dropped.
      _os_java_home="$(printf '%s' "$_os_java_home" | sed -e 's/[[:space:]]*$//')"
      ;;
    esac
    if [[ -z "$_os_java_home" ]]; then
      msg_ok "OPENSEARCH_JAVA_HOME is empty; launcher will fall back to JAVA_HOME or the bundled JDK"
    elif [[ ! -d "$_os_java_home" ]]; then
      msg_error "OPENSEARCH_JAVA_HOME is explicitly set to '${_os_java_home}' in /etc/default/opensearch, which is not an existing directory; refusing to restart. Fix the value or comment it out to use the bundled JDK."
      exit 1
    else
      msg_ok "Confirmed explicit OPENSEARCH_JAVA_HOME in /etc/default/opensearch"
    fi
  else
    msg_ok "OPENSEARCH_JAVA_HOME not explicitly set; launcher will use the bundled JDK"
  fi

  # Readiness must target the operator's configured REST endpoint, not
  # hardcoded loopback:9200. Parse the effective http.port (last
  # uncommented value wins; YAML accepts it bare or quoted, e.g.
  # http.port: "19200") and the effective bind host (http.host when set,
  # otherwise network.host), falling back to loopback/9200 defaults
  # when neither is configured. Wildcard/special binds (0.0.0.0, ::,
  # _local_, *) are probed via loopback, which the node listens on
  # for a wildcard bind; _site_ and _global_ are NOT loopback binds
  # (_global_ explicitly excludes loopback) and are probed via the
  # first local address (hostname -I) with a loopback fallback. A
  # bracketed or bare IPv6 bind is probed with URL brackets below.
  local OPENSEARCH_PORT="9200"
  local OPENSEARCH_HOST="127.0.0.1"
  if [[ -f /etc/opensearch/opensearch.yml ]]; then
    local _parsed_port
    _parsed_port="$(sed -n 's/^[[:space:]]*http\.port[[:space:]]*:[[:space:]]*["\x27]\?\([0-9][0-9]*\)["\x27]\?[[:space:]]*\(#.*\)\?$/\1/p' /etc/opensearch/opensearch.yml | tail -n 1)"
    if [[ "$_parsed_port" =~ ^[0-9]+$ ]] && ((10#${_parsed_port} >= 1 && 10#${_parsed_port} <= 65535)); then
      OPENSEARCH_PORT="$_parsed_port"
    fi
    local _os_host_key _parsed_host
    for _os_host_key in http.host network.host; do
      _parsed_host="$(sed -n "s/^[[:space:]]*${_os_host_key}[[:space:]]*:[[:space:]]*//p" /etc/opensearch/opensearch.yml | tail -n 1)"
      _parsed_host="${_parsed_host%%#*}"
      _parsed_host="${_parsed_host//[[:space:]]/}"
      _parsed_host="${_parsed_host#[}"
      _parsed_host="${_parsed_host%]}"
      _parsed_host="${_parsed_host%%,*}"
      _parsed_host="${_parsed_host//\"/}"
      _parsed_host="${_parsed_host//\'/}"
      _parsed_host="${_parsed_host#[}"
      _parsed_host="${_parsed_host%]}"
      if [[ -n "$_parsed_host" ]]; then
        break
      fi
    done
    case "$_parsed_host" in
    "" | 0.0.0.0 | :: | _local_ | "*" | localhost)
      OPENSEARCH_HOST="127.0.0.1"
      ;;
    _site_ | _global_)
      OPENSEARCH_HOST="$(hostname -I 2>/dev/null | awk '{print $1}')"
      if [[ -z "$OPENSEARCH_HOST" ]]; then
        OPENSEARCH_HOST="127.0.0.1"
      fi
      ;;
    _*)
      OPENSEARCH_HOST="127.0.0.1"
      ;;
    *)
      OPENSEARCH_HOST="$_parsed_host"
      ;;
    esac
  fi
  local OPENSEARCH_PROBE_HOST="$OPENSEARCH_HOST"
  if [[ "$OPENSEARCH_PROBE_HOST" == *:* ]]; then
    OPENSEARCH_PROBE_HOST="[$OPENSEARCH_PROBE_HOST]"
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
    if curl -fsS --connect-timeout 2 --max-time "${OPENSEARCH_CURL_MAX_TIME}" "http://${OPENSEARCH_PROBE_HOST}:${OPENSEARCH_PORT}/" >/dev/null 2>&1 ||
      curl -ksS --connect-timeout 2 --max-time "${OPENSEARCH_CURL_MAX_TIME}" "https://${OPENSEARCH_PROBE_HOST}:${OPENSEARCH_PORT}/" >/dev/null 2>&1; then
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

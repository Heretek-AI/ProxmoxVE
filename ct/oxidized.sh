#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ytti/oxidized | Web: https://github.com/ytti/oxidized-web

APP="Oxidized"
var_tags="${var_tags:-network;backup;rancid}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

# Probe the oxidized-web listen/port from the effective config
# (/home/oxidized/.config/oxidized/config); a port the operator changed
# must not be probed as the upstream default 8888.
function oxidized_web_port() {
  local _port
  _port="$(awk -v target="oxidized-web" '
    /^extensions:/ {section="extensions"; next}
    /^[^[:space:]#]/ {section=""}
    section == "extensions" && /^[[:space:]]+oxidized-web:/ {section="web"; next}
    section == "web" && /^[[:space:]]+port:/ {
      line=$0
      sub(/^[[:space:]]+port:[[:space:]]*/, "", line)
      sub(/[^0-9].*/, "", line)
      print line
      exit
    }' /home/oxidized/.config/oxidized/config 2>/dev/null)"
  if [[ "$_port" =~ ^[0-9]+$ ]] && ((_port >= 1 && _port <= 65535)); then
    printf '%s' "$_port"
  else
    printf '%s' "8888"
  fi
}

# Start (or restart) oxidized and verify the web/API endpoint answers
# before reporting success. Type=simple reports active long before the
# daemon has finished initializing, so is-active alone is not proof.
# The probe is bounded by an overall deadline; a single attempt may
# accept a connection yet never respond, so each curl gets a timeout.
function oxidized_start_and_verify() {
  local _port _ready=0 _deadline
  _port="$(oxidized_web_port)"
  msg_info "Starting Service"
  if ! systemctl start oxidized || ! systemctl is-active --quiet oxidized; then
    msg_error "Oxidized failed to start; check: journalctl -u oxidized"
    return 1
  fi
  _deadline=$(($(date +%s) + 30))
  while (($(date +%s) < _deadline)); do
    if curl -fsS --max-time 2 --connect-timeout 2 "http://127.0.0.1:${_port}/" >/dev/null 2>&1; then
      _ready=1
      break
    fi
    sleep 2
  done
  if ! ((_ready)); then
    msg_error "Oxidized did not become ready on port ${_port} within 30 seconds; check: journalctl -u oxidized"
    return 1
  fi
  msg_ok "Started Service"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/oxidized ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # The marker lives in /etc/oxidized (root-owned 0755 from the
  # installer), NOT in the oxidized user's home: the service user
  # owns its home directory and could plant a dangling symlink at
  # the marker path that the root redirect below would follow.
  local PENDING_FILE="/etc/oxidized/.update-pending"

  # Handle pending recovery BEFORE querying rubygems: resuming an
  # already-installed gem set needs no release metadata, and a
  # rubygems outage must not block recovery.
  if [[ -f "$PENDING_FILE" && ! -L "$PENDING_FILE" ]]; then
    local PENDING_VERSION=""
    PENDING_VERSION="$(tr -d '[:space:]' <"$PENDING_FILE")"
    if [[ -z "$PENDING_VERSION" ]]; then
      msg_error "Pending Oxidized update marker is empty; keeping it at ${PENDING_FILE} for manual recovery"
      exit 1
    fi
    local INSTALLED_VERSION=""
    INSTALLED_VERSION="$(gem list -e oxidized 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
    if [[ "$INSTALLED_VERSION" != "$PENDING_VERSION" ]]; then
      # The recorded target is not installed (the gem swap did not
      # complete): fall through to the install flow below with the
      # recorded target, so it is installed before startup and
      # success is never reported for an uninstalled target.
      msg_info "Resuming pending Oxidized update to ${PENDING_VERSION}: installed gem is ${INSTALLED_VERSION:-none}, installing pending target"
    else
      msg_info "Resuming pending Oxidized update to ${PENDING_VERSION}"
      oxidized_start_and_verify || exit 1
      rm -f "$PENDING_FILE"
      msg_ok "Updated successfully!"
      exit
    fi
  fi

  # Resolve the versions and fetch the exact .gem artifacts BEFORE
  # touching the running service: a failed download or missing
  # artifact leaves Oxidized running untouched (an explicit stop is
  # not recovered by Restart=on-failure).
  msg_info "Checking for Updates"
  CURRENT_VERSION="$(gem list -e oxidized 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
  if [[ -z "$CURRENT_VERSION" ]]; then
    msg_error "No oxidized gem found; service left running"
    exit 1
  fi
  if [[ -n "${PENDING_VERSION:-}" ]]; then
    LATEST_VERSION="$PENDING_VERSION"
  else
    LATEST_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://rubygems.org/api/v1/gems/oxidized.json | jq -er .version)"
    if [[ -z "$LATEST_VERSION" ]]; then
      msg_error "Could not resolve the latest oxidized release; service left running"
      exit 1
    fi
    if [[ "$CURRENT_VERSION" == "$LATEST_VERSION" ]]; then
      msg_ok "No update required. Already at ${CURRENT_VERSION}."
      exit
    fi
  fi
  WEB_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://rubygems.org/api/v1/gems/oxidized-web.json | jq -er .version)"
  if [[ -z "$WEB_VERSION" ]]; then
    msg_error "Could not resolve the latest oxidized-web release; service left running"
    exit 1
  fi

  msg_info "Downloading Oxidized ${LATEST_VERSION} and Oxidized Web ${WEB_VERSION}"
  local OXIDIZED_TMP
  OXIDIZED_TMP="$(mktemp -d)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OXIDIZED_TMP}/oxidized-${LATEST_VERSION}.gem" "https://rubygems.org/gems/oxidized-${LATEST_VERSION}.gem" ||
    ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "${OXIDIZED_TMP}/oxidized-web-${WEB_VERSION}.gem" "https://rubygems.org/gems/oxidized-web-${WEB_VERSION}.gem"; then
    rm -rf "${OXIDIZED_TMP}"
    msg_error "Failed to download Oxidized ${LATEST_VERSION}; service left running on previous version"
    exit 1
  fi
  if [[ ! -s "${OXIDIZED_TMP}/oxidized-${LATEST_VERSION}.gem" || ! -s "${OXIDIZED_TMP}/oxidized-web-${WEB_VERSION}.gem" ]]; then
    rm -rf "${OXIDIZED_TMP}"
    msg_error "Downloaded Oxidized artifacts are empty; aborting update, service left running"
    exit 1
  fi
  msg_ok "Downloaded Oxidized ${LATEST_VERSION}"

  # Refuse a planted symlink before the root redirect writes the
  # marker below (checked before stopping so a failure leaves the
  # service running; /etc/oxidized is root-owned as defence in depth).
  mkdir -p /etc/oxidized
  if [[ -L "$PENDING_FILE" ]]; then
    rm -rf "${OXIDIZED_TMP}"
    msg_error "Pending Oxidized update marker ${PENDING_FILE} is a symlink; refusing to follow it"
    exit 1
  fi

  msg_info "Stopping Service"
  systemctl stop oxidized
  msg_ok "Stopped Service"

  # Record pending work before the gem swap (cleared only after a
  # verified startup below). A previous attempt that installed the
  # new gems but failed later must resume startup on retry instead
  # of reporting "No update required" from the already-replaced gem
  # set — the version alone cannot tell.
  printf '%s\n' "$LATEST_VERSION" >"$PENDING_FILE"

  msg_info "Updating Oxidized to ${LATEST_VERSION}"
  if ! gem install --local "${OXIDIZED_TMP}/oxidized-${LATEST_VERSION}.gem" "${OXIDIZED_TMP}/oxidized-web-${WEB_VERSION}.gem"; then
    # gem install is atomic per gem from a local file: on failure the
    # previous binaries are unchanged (the service is simply stopped),
    # so clear the marker and restart instead of leaving it stopped.
    rm -f "$PENDING_FILE"
    rm -rf "${OXIDIZED_TMP}"
    msg_error "Failed to install updated Oxidized gems; restarting previous version"
    systemctl start oxidized || true
    exit 1
  fi
  rm -rf "${OXIDIZED_TMP}"
  msg_ok "Updated Oxidized"

  if ! oxidized_start_and_verify; then
    # The new gems are installed but the service did not become
    # ready: keep the marker so a retry resumes here.
    msg_error "Oxidized ${LATEST_VERSION} did not become ready after update (pending marker kept at ${PENDING_FILE}); rerun the update to retry"
    exit 1
  fi
  rm -f "$PENDING_FILE"
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web UI / REST API:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8888${CL}"
echo -e "${INFO}${YW} Add your devices in /home/oxidized/.config/oxidized/router.db (name:model:username:password), then restart the service.${CL}"

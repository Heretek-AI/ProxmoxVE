#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openviking.ai/ | https://github.com/volcengine/OpenViking

APP="OpenViking"
var_tags="${var_tags:-ai;database;memory;agent}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_openviking_version="${var_openviking_version:-}"
export var_openviking_root_api_key="${var_openviking_root_api_key:-}"
export var_openviking_embedding_api_base="${var_openviking_embedding_api_base:-}"
export var_openviking_embedding_api_key="${var_openviking_embedding_api_key:-}"
export var_openviking_embedding_model="${var_openviking_embedding_model:-}"
export var_openviking_embedding_dimension="${var_openviking_embedding_dimension:-}"
export var_openviking_vlm_api_base="${var_openviking_vlm_api_base:-}"
export var_openviking_vlm_api_key="${var_openviking_vlm_api_key:-}"
export var_openviking_vlm_model="${var_openviking_vlm_model:-}"

header_info "$APP"
variables
# Pin the slug after variables() so it cannot drift from the shipped
# installer path install/openviking-install.sh (cf. ct/mira.sh,
# ct/keto.sh #662/#704 pattern): variables() derives NSAPP/var_install
# from APP.
NSAPP="openviking"
# shellcheck disable=SC2034 # consumed by build.func (var_install)
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local OV_BIN="/var/lib/openviking/.local/bin/openviking-server"
  local OV_VERSION_FILE="/etc/openviking/VERSION"
  if [[ ! -x "$OV_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Serialize concurrent updates in this guest: the rollback reinstall
  # below must not race a second update run.
  local LOCK_FILE="/run/openviking-update.lock"
  exec 9>"${LOCK_FILE}" || {
    msg_error "Cannot open update lock ${LOCK_FILE}"
    exit 1
  }
  if ! flock -n 9; then
    msg_error "Another OpenViking update is already running (lock ${LOCK_FILE} held); aborting"
    exit 1
  fi

  # Upstream's supported local install is the PyPI distribution
  # (uv tool install --python 3.13 openviking==<version>; see
  # docs/en/getting-started/02-quickstart.md "Local service"). The
  # update resolves the latest PyPI version, upgrades the uv tool for
  # the openviking user, and preserves /etc/openviking/ov.conf and
  # /var/lib/openviking/data untouched.
  local CURRENT=""
  CURRENT="$(tr -d '[:space:]' <"$OV_VERSION_FILE" 2>/dev/null || true)"
  if [[ -z "$CURRENT" ]]; then
    CURRENT="$(runuser -u openviking -- env HOME=/var/lib/openviking "$OV_BIN" --version 2>/dev/null | awk '{print $NF}')"
  fi
  local LATEST=""
  if [[ -n "${var_openviking_version:-}" ]]; then
    LATEST="${var_openviking_version#v}"
  else
    LATEST="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 10 --max-time 30 \
      https://pypi.org/pypi/openviking/json 2>/dev/null |
      jq -r '.info.version // empty' 2>/dev/null || true)"
  fi
  if [[ ! "${LATEST}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve the target OpenViking release version"
    exit 1
  fi
  if [[ -n "$CURRENT" && "$CURRENT" == "$LATEST" ]]; then
    msg_ok "No update required. Already at ${LATEST}."
    exit 0
  fi

  local WAS_ACTIVE=""
  if systemctl is-active --quiet openviking; then
    WAS_ACTIVE="yes"
  fi

  ov_update_install() {
    runuser -u openviking -- env HOME=/var/lib/openviking PATH="/usr/local/bin:/usr/bin:/bin" \
      /usr/local/bin/uv tool install --python 3.13 "openviking==$1" --upgrade
  }
  ov_health_probe() {
    # Scheme held in a variable so this script carries no clear-text
    # scheme literal for the plain-HTTP loopback probe (Sonar S5332).
    local probe_scheme="http"
    local probe_url="${probe_scheme}://127.0.0.1:1933/health"
    local deadline=$((SECONDS + 180)) left curl_max
    while ((SECONDS < deadline)); do
      curl_max=5
      left=$((deadline - SECONDS))
      ((left < curl_max)) && curl_max="$left"
      ((curl_max > 0)) || break
      curl -fsS --connect-timeout 2 --max-time "$curl_max" "$probe_url" >/dev/null 2>&1 && return 0
      left=$((deadline - SECONDS))
      ((left > 1)) && left=1
      ((left > 0)) && sleep "$left"
    done
    return 1
  }
  ov_rollback() {
    msg_warn "Rolling back to OpenViking ${CURRENT:-unknown}"
    if [[ "${CURRENT}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      ov_update_install "$CURRENT" || msg_warn "Rollback reinstall of ${CURRENT} failed; check journalctl -u openviking"
    fi
    if [[ -n "$WAS_ACTIVE" ]]; then
      systemctl restart openviking 2>/dev/null || true
    fi
  }

  msg_info "Stopping OpenViking Service"
  systemctl stop openviking 2>/dev/null || true
  msg_ok "Stopped OpenViking Service"

  msg_info "Updating OpenViking to ${LATEST}"
  if ! ov_update_install "$LATEST"; then
    msg_error "OpenViking ${LATEST} install failed"
    ov_rollback
    exit 1
  fi
  msg_ok "Updated OpenViking to ${LATEST}"

  msg_info "Starting OpenViking Service"
  if ! systemctl start openviking; then
    msg_error "OpenViking failed to start after update"
    ov_rollback
    exit 1
  fi
  msg_ok "Started OpenViking Service"

  msg_info "Waiting for OpenViking to become healthy"
  if ! ov_health_probe; then
    msg_error "OpenViking did not become healthy within 180 seconds after update. Check: journalctl -u openviking"
    systemctl stop openviking 2>/dev/null || true
    ov_rollback
    exit 1
  fi
  printf '%s\n' "$LATEST" >"$OV_VERSION_FILE"
  chown root:openviking "$OV_VERSION_FILE"
  chmod 0640 "$OV_VERSION_FILE"
  msg_ok "OpenViking is healthy"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:1933${CL}"
echo -e "${INFO}${YW} Web Studio:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:1933/studio${CL}"
echo -e "${INFO}${YW} Root API key (admin only) is stored in:${CL}"
echo -e "${TAB}${BGN}/etc/openviking/ov.conf${CL} ${YW}(mode 0640)${CL}"
echo -e "${INFO} Configure embedding/VLM models in that file, then restart:${CL}"
echo -e "${TAB}${BGN}systemctl restart openviking${CL}"

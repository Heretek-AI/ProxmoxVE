#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Nerivec/zigbee2mqtt-windfront

APP="Windfront"
var_tags="${var_tags:-zigbee2mqtt;zigbee;frontend}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Pin the slug after variables(): variables() derives NSAPP/var_install
# from APP, and the explicit value guarantees var_install resolves to
# install/windfront-install.sh regardless of derivation details.
NSAPP="windfront"
var_install="${NSAPP}-install"
color
catch_errors

# Substitute the /etc/windfront/windfront.env values into the served
# envs asset (the upstream Docker entrypoint's job). With refresh=1 the
# just-deployed asset becomes the new pristine envs.js.template kept
# outside the web root; otherwise the stored template is restored first
# so config-only changes re-apply without a re-download. Only non-empty
# values are substituted: an empty Z2M_API_URLS keeps the upstream
# placeholder, which makes the frontend fall back to its same-host /api
# default.
apply_windfront_env() {
  local target_dir="$1"
  local refresh_template="${2:-0}"
  local envs_asset=""
  envs_asset=$(ls -t "${target_dir}"/assets/envs*.js 2>/dev/null | head -n1)
  [[ -n "$envs_asset" && -f "$envs_asset" ]] || return 1
  if [[ "$refresh_template" == "1" || ! -f /etc/windfront/envs.js.template ]]; then
    cp "$envs_asset" /etc/windfront/envs.js.template || return 1
  else
    cp /etc/windfront/envs.js.template "$envs_asset" || return 1
  fi
  local vars=''
  [[ -n "${Z2M_API_URLS:-}" ]] && vars+='${Z2M_API_URLS}'
  [[ -n "${Z2M_API_NAMES:-}" ]] && vars+='${Z2M_API_NAMES}'
  [[ -n "${USE_PROXY:-}" ]] && vars+='${USE_PROXY}'
  if [[ -n "$vars" ]]; then
    envsubst "$vars" <"$envs_asset" >"${envs_asset}.tmp" || return 1
    mv "${envs_asset}.tmp" "$envs_asset"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/windfront/index.html ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  msg_info "Checking for Updates"
  CACHED_VERSION=$(cat /etc/windfront/version 2>/dev/null || echo "")
  RELEASE_JSON=$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    "https://api.github.com/repos/Nerivec/zigbee2mqtt-windfront/releases/latest") || {
      msg_error "Failed to query GitHub for the latest Windfront release"
      exit 1
    }
  LATEST_TAG=$(echo "$RELEASE_JSON" | jq -r '.tag_name')
  LATEST="${LATEST_TAG#v}"
  WINDFRONT_ASSET=$(echo "$RELEASE_JSON" | jq -r \
    '.assets[] | select(.name | test("^zigbee2mqtt-windfront-v[0-9.]+\\.tar\\.gz$")) | .name' | head -n1)
  EXPECTED_SHA256=$(echo "$RELEASE_JSON" | jq -r --arg name "$WINDFRONT_ASSET" \
    '.assets[] | select(.name == $name) | .digest // empty' | sed 's/^sha256://')
  WINDFRONT_URL=$(echo "$RELEASE_JSON" | jq -r --arg name "$WINDFRONT_ASSET" \
    '.assets[] | select(.name == $name) | .browser_download_url')
  if [[ -z "$LATEST" || "$LATEST" == "null" || -z "$WINDFRONT_ASSET" || "$WINDFRONT_ASSET" == "null" ||
    -z "$EXPECTED_SHA256" || -z "$WINDFRONT_URL" || "$WINDFRONT_URL" == "null" ]]; then
    msg_error "Could not resolve the latest Windfront release asset and digest"
    exit 1
  fi
  msg_ok "Checked for updates"

  # Fetch and verify BEFORE stopping anything: a failed download,
  # checksum, or layout check leaves the running frontend untouched.
  STAGE_DIR=$(mktemp -d)
  cleanup_stage() { rm -rf "$STAGE_DIR"; }
  trap cleanup_stage EXIT
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "$WINDFRONT_URL" -o "${STAGE_DIR}/${WINDFRONT_ASSET}" || {
      msg_error "Failed to download Windfront ${LATEST}"
      exit 1
    }
  echo "${EXPECTED_SHA256}  ${STAGE_DIR}/${WINDFRONT_ASSET}" | sha256sum -c --quiet - || {
    msg_error "The Windfront tarball does not match its SHA-256"
    exit 1
  }
  mkdir -p "${STAGE_DIR}/extracted"
  tar -xzf "${STAGE_DIR}/${WINDFRONT_ASSET}" -C "${STAGE_DIR}/extracted" || {
    msg_error "Failed to extract the Windfront tarball"
    exit 1
  }
  INNER_DIR=$(find "${STAGE_DIR}/extracted" -mindepth 1 -maxdepth 1 -type d | head -n1)
  [[ -n "$INNER_DIR" && -f "${INNER_DIR}/index.html" ]] || {
    msg_error "Unexpected Windfront tarball layout"
    exit 1
  }

  # Backup, swap in the staged release, and roll back on failure. The
  # old web root stays intact until the new one is fully in place; nginx
  # is only restarted once the new root is deployed, and a failed restart
  # restores the previous root and retries the start so the frontend is
  # never left down by a failed update.
  DEPLOYED_NEW=0
  if [[ "$CACHED_VERSION" != "$LATEST" ]]; then
    msg_info "Updating Windfront ${CACHED_VERSION:-unknown} -> ${LATEST}"
    rm -rf /opt/windfront.new && mkdir -p /opt/windfront.new
    cp -r "${INNER_DIR}/." /opt/windfront.new/
    rm -rf /opt/windfront.old
    mv /opt/windfront /opt/windfront.old
    mv /opt/windfront.new /opt/windfront || {
      mv /opt/windfront.old /opt/windfront
      msg_error "Failed to deploy Windfront ${LATEST} - previous version restored"
      exit 1
    }
    DEPLOYED_NEW=1
    msg_ok "Updated Windfront"
  else
    msg_ok "Windfront ${LATEST} already installed - re-applying runtime configuration"
  fi

  # Re-apply the environment config (also covers config-only edits made
  # since the last install/update). On a fresh deploy the new asset is
  # also stored as the pristine template (refresh=1).
  msg_info "Applying Windfront Runtime Configuration"
  if [[ -f /etc/windfront/windfront.env ]]; then
    set -a
    # shellcheck disable=SC1090
    . /etc/windfront/windfront.env
    set +a
  fi
  apply_windfront_env /opt/windfront "$DEPLOYED_NEW" || {
    if [[ "$DEPLOYED_NEW" == "1" ]]; then
      rm -rf /opt/windfront && mv /opt/windfront.old /opt/windfront
      msg_error "Failed to apply Windfront runtime configuration - previous version restored"
    else
      msg_error "Failed to apply Windfront runtime configuration"
    fi
    exit 1
  }
  msg_ok "Applied Windfront Runtime Configuration"

  cleanup_stage
  trap - EXIT

  msg_info "Restarting Service"
  if ! systemctl restart nginx; then
    if [[ "$DEPLOYED_NEW" == "1" && -d /opt/windfront.old ]]; then
      rm -rf /opt/windfront && mv /opt/windfront.old /opt/windfront
      systemctl restart nginx || true
      msg_error "Restart failed - previous Windfront version restored"
    else
      msg_error "Failed to restart nginx - check: systemctl status nginx"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # Only now that the new frontend is serving: record the version and
  # drop the rollback copy.
  if [[ "$DEPLOYED_NEW" == "1" ]]; then
    mkdir -p /etc/windfront
    echo "$LATEST" >/etc/windfront/version
    rm -rf /opt/windfront.old
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080${CL}"
echo -e "${INFO}${YW} This container serves only the Windfront web UI. Point it at your Zigbee2MQTT instance in /etc/windfront/windfront.env (Z2M_API_URLS, scheme-less host:port/api), then re-run update to apply:${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://developers.cloudflare.com/mesh/

APP="Cloudflare Mesh"
var_tags="${var_tags:-network;vpn;cloudflare;mesh}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_tun="${var_tun:-yes}"

# Only exported variables reach the install script through lxc-attach.
# Optionally preset the Cloudflare Mesh node token (starts with eyJhIjoi)
# from the dashboard Networking > Mesh > Add participant > Add node flow.
# Empty seeds a placeholder env file and leaves the service enabled but
# stopped until you set MESH_NODE_TOKEN and start it.
export var_cloudflare_mesh_token="${var_cloudflare_mesh_token:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/cloudflare-mesh-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Cloudflare Mesh"
# would strip the space to cloudflaremesh and miss the hyphenated slug).
NSAPP="cloudflare-mesh"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file. It holds the operator Cloudflare Mesh node
# token, so it is mode 0600 and never printed.
CLOUDFLARE_MESH_ENV_FILE="/opt/cloudflare-mesh/cloudflare-mesh.env"

cloudflare_mesh_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CLOUDFLARE_MESH_ENV_FILE" 2>/dev/null | tail -n 1
}

cloudflare_mesh_token_is_placeholder() {
  local token=""
  if [[ -s "$CLOUDFLARE_MESH_ENV_FILE" ]]; then
    token="$(cloudflare_mesh_env_value MESH_NODE_TOKEN)"
  fi
  case "$token" in
  '' | REPLACE_WITH_CLOUDFLARE_MESH_NODE_TOKEN | replace-with-*)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

cloudflare_mesh_health_once() {
  local out=""
  out="$(timeout 10 warp-cli --accept-tos status 2>/dev/null || true)"
  [[ "$out" == *"Status update: Connected"* ]]
}

cloudflare_mesh_wait_for_health() {
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if cloudflare_mesh_health_once; then
      return 0
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if ! command -v warp-cli >/dev/null 2>&1 || [[ ! -x /usr/local/bin/cloudflare-mesh ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$CLOUDFLARE_MESH_ENV_FILE" ]]; then
    msg_error "Cloudflare Mesh env file ${CLOUDFLARE_MESH_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local before_ver after_ver
  before_ver="$(dpkg-query -W -f='${Version}' cloudflare-mesh 2>/dev/null || true)"

  msg_info "Updating ${APP} via APT"
  if ! apt_update_safe || ! $STD apt-get install -y --only-upgrade cloudflare-mesh; then
    msg_error "APT upgrade failed for cloudflare-mesh; running installation untouched"
    exit 1
  fi
  after_ver="$(dpkg-query -W -f='${Version}' cloudflare-mesh 2>/dev/null || true)"
  if [[ -n "$before_ver" && "$before_ver" == "$after_ver" ]]; then
    msg_ok "${APP} is already up-to-date (${after_ver})"
  else
    msg_ok "Updated ${APP} package (${before_ver:-unknown} -> ${after_ver:-unknown})"
  fi

  if cloudflare_mesh_token_is_placeholder; then
    msg_info "MESH_NODE_TOKEN is still the placeholder in ${CLOUDFLARE_MESH_ENV_FILE}; package updated, service left stopped until a real token is set"
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_info "Restarting Service"
  if ! systemctl restart warp-svc cloudflare-mesh; then
    msg_error "Failed to restart ${APP} after APT upgrade; check journalctl -u warp-svc -u cloudflare-mesh"
    exit 1
  fi
  msg_ok "Restarted Service"

  msg_info "Waiting for Cloudflare Mesh Connected probe"
  if cloudflare_mesh_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not report Connected after the update; check journalctl -u warp-svc -u cloudflare-mesh"
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Cloudflare Mesh is a headless private-network connector (no local web UI or listening port).${CL}"
echo -e "${INFO}${YW} Configure the node token in /opt/cloudflare-mesh/cloudflare-mesh.env (mode 0600): set MESH_NODE_TOKEN to the token from Cloudflare dashboard Networking > Mesh > Add participant > Add node, then run: systemctl restart warp-svc cloudflare-mesh${CL}"
echo -e "${INFO}${YW} The installer seeds a placeholder token when var_cloudflare_mesh_token (or CLOUDFLARE_MESH_TOKEN) is not preset; the service is enabled but not started until a real token is present. The upstream proprietary cloudflare-mesh client package and warp-svc daemon were installed from pkg.cloudflareclient.com.${CL}"
echo -e "${INFO}${YW} Requirements: a Zero Trust organization with a MASQUE Mesh-node device profile routing 100.96.0.0/12, TUN passthrough (/dev/net/tun, var_tun=yes), and firewall egress to Cloudflare WARP ports. Do not run this node in the same container as cloudflared. Check status with: cloudflare-mesh status (expect Status update: Connected); logs: journalctl -u warp-svc -u cloudflare-mesh${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update upgrade the cloudflare-mesh APT package natively, restart warp-svc and cloudflare-mesh, and gate on the bounded warp-cli status Connected probe.${CL}"
echo -e "${INFO}${YW} Licence: the upstream Cloudflare One Client is proprietary/closed-source (Debian License: unknown, Cloudflare terms); only the wrapper scripts are MIT-licensed.${CL}"

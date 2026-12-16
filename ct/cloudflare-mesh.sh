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
export var_cloudflare_mesh_version="${var_cloudflare_mesh_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/cloudflare-mesh-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Cloudflare Mesh"
# would strip the space to cloudflaremesh and miss the hyphenated slug).
NSAPP="cloudflare-mesh"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg. It holds the
# operator Cloudflare Mesh node token, so it is mode 0600 and never printed.
CLOUDFLARE_MESH_ENV_FILE="/opt/cloudflare-mesh/cloudflare-mesh.env"

# Read one KEY from the per-service env file without printing secrets.
# Callers pass only the fixed key names below.
cloudflare_mesh_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CLOUDFLARE_MESH_ENV_FILE" 2>/dev/null | tail -n 1
}

# True when the env file is missing, empty, or still carries the seeded
# placeholder. Used to skip the Connected probe until the operator supplies
# a real node token.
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

# Bounded local daemon probe: warp-cli talks to the local warp-svc daemon
# and reports Status update: Connected once the node is online. There is no
# listening port to probe (tap port 18106 is reserved-only).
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

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap
# (relink, restart, or probe failure).
cloudflare_mesh_rollback_and_probe() {
  if tap_pkg_rollback cloudflare-mesh; then
    ln -sf /opt/cloudflare-mesh/current/bin/cloudflare-mesh /usr/local/bin/cloudflare-mesh
    systemctl restart cloudflare-mesh || true
    if cloudflare_mesh_token_is_placeholder; then
      msg_error "Rolled back to the previous ${APP} version; service is waiting for a real MESH_NODE_TOKEN"
    elif cloudflare_mesh_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (Connected again); the update itself failed"
    else
      msg_error "Rollback version also failed the Connected probe; check journalctl -u warp-svc -u cloudflare-mesh"
    fi
  else
    msg_error "Rollback failed; check journalctl -u cloudflare-mesh"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/cloudflare-mesh/current && ! -x /opt/cloudflare-mesh/current/bin/cloudflare-mesh ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$CLOUDFLARE_MESH_ENV_FILE" ]]; then
    msg_error "Cloudflare Mesh env file ${CLOUDFLARE_MESH_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (cloudflare-mesh-latest / cloudflare-mesh-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless the
  # operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/cloudflare-mesh-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's latest resolution
  # reads a manifest with a top-level packages/artifacts array, but the
  # per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"2026.9.3927.0":{"linux-x86_64":{...}}}}), so resolving
  # latest finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when this
  # script's pin is bumped.
  local version="2026.9.3927.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink /opt/cloudflare-mesh/current 2>/dev/null || true)
  if ! tap_pkg_update cloudflare-mesh "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/cloudflare-mesh/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      cloudflare_mesh_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/cloudflare-mesh/current/bin/cloudflare-mesh /usr/local/bin/cloudflare-mesh
  msg_ok "Updated ${APP} package"

  if cloudflare_mesh_token_is_placeholder; then
    msg_info "MESH_NODE_TOKEN is still the placeholder in ${CLOUDFLARE_MESH_ENV_FILE}; package updated, service left stopped until a real token is set"
    msg_ok "Updated successfully!"
    exit 0
  fi

  msg_info "Restarting Service"
  if ! systemctl restart warp-svc cloudflare-mesh; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    cloudflare_mesh_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  msg_info "Waiting for Cloudflare Mesh Connected probe"
  if cloudflare_mesh_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not report Connected after the update; rolling back"
  cloudflare_mesh_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Cloudflare Mesh is a headless private-network connector (no local web UI or listening port). The tap port 18106 is reserved only in the homebrew-tap registry (configurable: false); nothing listens on it.${CL}"
echo -e "${INFO}${YW} Configure the node token in /opt/cloudflare-mesh/cloudflare-mesh.env (mode 0600): set MESH_NODE_TOKEN to the token from Cloudflare dashboard Networking > Mesh > Add participant > Add node, then run: systemctl restart cloudflare-mesh${CL}"
echo -e "${INFO}${YW} The installer seeds a placeholder token when var_cloudflare_mesh_token (or CLOUDFLARE_MESH_TOKEN) is not preset; the service is enabled but not started until a real token is present. The upstream proprietary cloudflare-mesh client package and warp-svc daemon were installed from pkg.cloudflareclient.com.${CL}"
echo -e "${INFO}${YW} Requirements: a Zero Trust organization with a MASQUE Mesh-node device profile routing 100.96.0.0/12, TUN passthrough (/dev/net/tun, var_tun=yes), and firewall egress to Cloudflare WARP ports. Do not run this node in the same container as cloudflared. Check status with: cloudflare-mesh status (expect Status update: Connected); logs: journalctl -u warp-svc -u cloudflare-mesh${CL}"
echo -e "${INFO}${YW} Upstream client updates use apt (cloudflare-mesh package); updates via ProxmoxVE /usr/bin/update pull the pinned cloudflare-mesh standalone wrapper 2026.9.3927.0 from the Heretek tap, restart both units, and roll back if the Connected probe fails.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback cloudflare-mesh && systemctl restart warp-svc cloudflare-mesh${CL}"
echo -e "${INFO}${YW} Licence: the upstream Cloudflare One Client is proprietary/closed-source (Debian License: unknown, Cloudflare terms); only the tap wrapper scripts are MIT-licensed.${CL}"

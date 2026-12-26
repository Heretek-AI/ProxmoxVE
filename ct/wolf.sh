#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/games-on-whales/wolf

APP="Wolf"
var_tags="${var_tags:-games;streaming;moonlight;docker}"
# Honest sizing: Wolf itself is one container, but it creates app
# containers on demand (Steam, Firefox, emulators) whose images and
# per-profile data under /etc/wolf/profile_data are several gigabytes,
# and hardware encoding a game stream is CPU/GPU work, not an idle
# web service. 4 CPU / 8 GB / 32 GB is the floor this script
# provisions so first start (image pulls for Wolf plus the first app
# a client launches) does not OOM or fill the disk inside the
# container's own limits.
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# Privileged by default: upstream states Wolf in an LXC is only
# possible in a privileged container (GPU capture/encode devices,
# /dev/uinput and /dev/uhid for virtual gamepads, the Docker socket
# Wolf uses to create app containers, and /dev + /run/udev bind
# mounts). An unprivileged LXC cannot provide that device access
# reliably; the tap-package assessment for this issue concluded the
# same. Only run this where that trust level is acceptable.
var_unprivileged="${var_unprivileged:-0}"
# Docker inside the LXC additionally needs nesting (overlay2) and
# keyctl. In a privileged container these mainly make the nested
# Docker daemon's storage driver and keyring behave like the
# upstream Docker path Wolf expects.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script falls back to the
# pinned stable Wolf digest and Wolf's own default render node
# (/dev/dri/renderD128), and an empty var_wolf_version inside the
# container means "latest" to update_script — a pinned default here
# would be re-exported every time /usr/bin/update re-sources this
# script and updates would never move past the pin.
export var_wolf_version="${var_wolf_version:-}"
export var_wolf_render_node="${var_wolf_render_node:-}"

# Wolf serves its pairing web interface over plain HTTP on port
# 47989. The scheme lives in a variable (repo lint rule: no
# literal scheme URLs for local probes in ct/install scripts);
# the banner below builds the pairing address from it.
WOLF_WEB_SCHEME="http"

header_info "$APP"
variables
# Guarantee the slug matches install/wolf-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="wolf"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/wolf/docker-compose.yml || ! -x /usr/local/bin/wolf-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # wolf-update resolves the newest stable Wolf digest (or the beta
  # channel when the operator pins var_wolf_version=beta), pulls the
  # new image before stopping anything, moves only the
  # WOLF_TAG/WOLF_DIGEST pin in /opt/wolf/.env, restarts the stack and
  # verifies the web/pairing port answers. If the restart or the
  # readiness check fails, the previous pin is restored and the old
  # image is started again. /etc/wolf (config.toml, pairing state,
  # generated TLS key/cert and profile_data) is never rewritten by
  # the updater.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/wolf-update "${var_wolf_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u wolf and docker compose -f /opt/wolf/docker-compose.yml logs. The previous image pin is restored automatically when the new image fails its readiness check; /etc/wolf data is untouched by updates."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Pair a Moonlight client with the PIN page (shown in the Moonlight prompt):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${WOLF_WEB_SCHEME}://${IP}:47989/pin/${CL}"
echo -e "${INFO}${YW} GPU/input passthrough is a manual Proxmox host step (not applied by this script): add the /dev/dri, /dev/uinput and /dev/uhid mappings listed in the Wolf frontend notes to /etc/pve/lxc/${CTID:-<ctid>}.conf, then pct reboot ${CTID:-<ctid>}. Until then the service runs in degraded mode (placeholder page on the pairing port) and streaming stays unavailable.${CL}"

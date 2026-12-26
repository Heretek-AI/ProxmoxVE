#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090 # dynamic core boot source (CI excludes SC1090 for this pattern)
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Sources: https://github.com/jaedync/crucible-strix-halo
#          https://github.com/artlite-project/artlite

APP="Strix Inference"
var_tags="${var_tags:-ai;llm;inference;rocm;npu}"
var_cpu="${var_cpu:-8}"
var_ram="${var_ram:-32768}"
var_disk="${var_disk:-80}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"
var_nesting="${var_nesting:-1}"

# Only exported variables reach the install script through lxc-attach.
# All STRIX_*/CRUCIBLE_*/ARTLITE_* settings have no preset defaults here
# (empty) so the installer seeds its own documented defaults inside the
# LXC. Preset any of them before creating the container to override:
#   CRUCIBLE_MODEL / CRUCIBLE_HOST / CRUCIBLE_PORT / CRUCIBLE_VERSION
#   ARTLITE_BIND / ARTLITE_PORT / ARTLITE_VERSION / ARTLITE_SEED_MODELS
EMPTY_STR=""

export var_crucible_version="${var_crucible_version:-$EMPTY_STR}"
export var_artlite_version="${var_artlite_version:-$EMPTY_STR}"
export CRUCIBLE_MODEL="${CRUCIBLE_MODEL:-$EMPTY_STR}"
export CRUCIBLE_HOST="${CRUCIBLE_HOST:-$EMPTY_STR}"
export CRUCIBLE_PORT="${CRUCIBLE_PORT:-$EMPTY_STR}"
export CRUCIBLE_VERSION="${CRUCIBLE_VERSION:-$EMPTY_STR}"
export CRUCIBLE_TAG="${CRUCIBLE_TAG:-$EMPTY_STR}"
export ARTLITE_BIND="${ARTLITE_BIND:-$EMPTY_STR}"
export ARTLITE_PORT="${ARTLITE_PORT:-$EMPTY_STR}"
export ARTLITE_VERSION="${ARTLITE_VERSION:-$EMPTY_STR}"
export ARTLITE_SEED_MODELS="${ARTLITE_SEED_MODELS:-$EMPTY_STR}"
export ARTLITE_ALLOW_LAN="${ARTLITE_ALLOW_LAN:-$EMPTY_STR}"

header_info "$APP"
variables
# Guarantee the slug matches install/strix-inference-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="strix-inference"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/crucible-update || ! -x /usr/local/bin/artlite-update ]] ||
    [[ ! -s /opt/crucible/release.env || ! -s /opt/crucible/crucible.env || ! -s /opt/artlite/artlite.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # crucible-update and artlite-update each re-resolve their official
  # upstream release (Crucible: the newest jaedync/crucible-strix-halo
  # GitHub release, SHA256-verified before stopping anything, with
  # rollback to the previous release when the new one does not become
  # ready; Artlite: the requested upstream git ref re-synced through
  # uv). Settings in the env files are never touched. Preset
  # var_crucible_version to a specific upstream tag or ARTLITE_VERSION
  # to a specific ref to pin an update instead of floating latest.
  msg_info "Updating Crucible"
  if ! $STD /usr/local/bin/crucible-update "${var_crucible_version:-latest}"; then
    msg_error "Updating Crucible failed; the previous release was rolled back where the swap had happened. Check journalctl -u crucible-llm and /opt/crucible/crucible.env."
    exit 1
  fi
  msg_ok "Updated Crucible"

  msg_info "Updating Artlite"
  if ! $STD /usr/local/bin/artlite-update "${ARTLITE_VERSION:-latest}"; then
    msg_error "Updating Artlite failed. Check journalctl -u artlite-npu and /opt/artlite/artlite.env."
    exit 1
  fi
  msg_ok "Updated Artlite"

  msg_info "Restarting Inference Router"
  systemctl restart inference-router
  msg_ok "Restarted Inference Router"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container

# The core GPU passthrough (var_gpu=yes) already adds the AMD render nodes
# and /dev/kfd. The XDNA 2 NPU device has no core handling, so add it here:
# a dev entry for /dev/accel/accel0 plus its cgroup allowance, and unlimited
# memlock for kernel pinning under unified memory. The container is stopped
# first so the config change is picked up cleanly on the next start.
if [[ -n "${CTID:-$EMPTY_STR}" && -f "/etc/pve/lxc/${CTID}.conf" ]]; then
  msg_info "Adding XDNA 2 NPU passthrough (/dev/accel/accel0)"
  pct stop "$CTID" >/dev/null 2>&1 || true
  if ! grep -q "accel/accel0" "/etc/pve/lxc/${CTID}.conf"; then
    # /dev/accel/accel0 is char device 261:0 (ACCEL_MAJOR in drm_accel.h),
    # not 10:1. Derive the numbers from the host node (stat %t/%T are hex)
    # so the cgroup allowance matches the mounted device; 261:0 for accel0
    # is the fallback when the node cannot be stat'ed.
    accel_major=261
    accel_minor=0
    accel_stat=$(stat -c '%t:%T' /dev/accel/accel0 2>/dev/null || true)
    if [[ "$accel_stat" == *:* ]]; then
      accel_major=$((16#${accel_stat%%:*}))
      accel_minor=$((16#${accel_stat##*:}))
    fi
    {
      echo "lxc.mount.entry: /dev/accel/accel0 dev/accel/accel0 none bind,optional,create=file"
      echo "lxc.cgroup2.devices.allow: c ${accel_major}:${accel_minor} rwm"
    } >>"/etc/pve/lxc/${CTID}.conf"
  fi
  if ! grep -q "lxc.prlimit.memlock" "/etc/pve/lxc/${CTID}.conf"; then
    echo "lxc.prlimit.memlock: unlimited" >>"/etc/pve/lxc/${CTID}.conf"
  fi
  pct start "$CTID"
  msg_ok "Added XDNA 2 NPU passthrough (/dev/accel/accel0)"
else
  msg_warn "Container config not found; add the /dev/accel/accel0 passthrough manually (see frontend notes)"
fi

description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
# Scheme-less on purpose: the router API is plain HTTP on the container
# address (put a TLS terminator in front for untrusted networks), and
# a bare host keeps this banner free of any clear-text scheme literal.
echo -e "${INFO}${YW} OpenAI-compatible API (after the model downloads finish):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:13310/v1${CL}"
echo -e "${INFO}${YW} Chat goes to Crucible (:13309); embeddings, rerank, decisions and audio go to Artlite (:13307).${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/crucible/crucible.env and /opt/artlite/artlite.env${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update re-resolve the newest official upstream Crucible release (SHA256-verified with automatic rollback) and Artlite source ref. Preset var_crucible_version or ARTLITE_VERSION to pin an update.${CL}"

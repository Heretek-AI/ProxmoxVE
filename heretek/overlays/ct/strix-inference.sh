#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090 # dynamic core boot source (CI excludes SC1090 for this pattern)
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jaedync/crucible-strix-halo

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

  if [[ ! -x /opt/crucible/current/bin/crucible || ! -x /opt/artlite/current/bin/artlite-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  msg_info "Updating Crucible and Artlite"
  curl -fsSL "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func" -o /usr/local/bin/heretek-tap-pkg.func
  # shellcheck source=/dev/null
  source /usr/local/bin/heretek-tap-pkg.func
  tap_pkg_update crucible latest "${TAP_ARCH:-linux-x86_64}" || exit 1
  tap_pkg_update artlite latest "${TAP_ARCH:-linux-x86_64}" || exit 1
  msg_ok "Updated Crucible and Artlite"

  msg_info "Restarting Services"
  systemctl restart crucible-llm artlite-npu inference-router
  msg_ok "Restarted Services"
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
if [[ -n "${CTID:-}" && -f "/etc/pve/lxc/${CTID}.conf" ]]; then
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
echo -e "${INFO}${YW} OpenAI-compatible API (after the model downloads finish):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:13310/v1${CL}"
echo -e "${INFO}${YW} Chat goes to Crucible (:13309); embeddings, rerank, decisions and audio go to Artlite (:13307).${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/crucible/crucible.env and /opt/artlite/artlite.env${CL}"

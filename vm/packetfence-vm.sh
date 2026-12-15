#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.packetfence.com/ | https://www.packetfence.org/doc/PacketFence_Installation_Guide.html

# The VM runs install/packetfence-install.sh from this repository inside the
# image, through community-scripts/core's vm-app.func.
#
# PacketFence is VM-only in this catalogue, deliberately. Upstream 15.2
# requires Debian 12 (bookworm) on its own kernel, AppArmor disabled, its own
# iptables/DHCP stack and 16 GB RAM / 200 GB disk minimums, with a second NIC
# recommended for registration/inline enforcement. An LXC shares the host
# kernel (no matching linux-headers-<host kernel> in Debian) and stays under
# the host LXC AppArmor profile no matter what runs inside the guest, so the
# documented prerequisites cannot be met there. Upstream's ISO guide is
# tested on Proxmox VE VMs; this VM mirrors that tested shape.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/api/api.func")
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-core.func")
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-app.func")
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/vm/cloud-init.func") || true
load_functions

APP="PacketFence"
APP_TYPE="vm"
NSAPP="packetfence-vm"
APP_INSTALL_SCRIPT="packetfence"
var_os="debian"
var_version="12"

GEN_MAC=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
RANDOM_UUID="$(cat /proc/sys/kernel/random/uuid)"
METHOD=""
THIN="discard=on,ssd=1,"

set -e
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
# customize_vm_image (core vm-app.func) copies the expanded image into
# WORK_FILE, created with mktemp outside TEMP_DIR; core's cleanup only
# removes TEMP_DIR, so a failed guest build would leave a partially
# installed image in the host's /tmp. Chain the WORK_FILE removal in
# front of core cleanup on every exit path, preserving its exit code.
packetfence_cleanup() {
  local _rc=$?
  if [[ -n "${WORK_FILE:-}" && -f "${WORK_FILE}" ]]; then
    rm -f "${WORK_FILE}"
  fi
  (exit "$_rc")
  cleanup
}
trap packetfence_cleanup EXIT
# Exit nonzero after reporting: returning from the handler would let
# provisioning continue after the launcher was terminated.
trap 'post_update_to_api "failed" "INTERRUPTED" || true; exit 130' SIGINT
trap 'post_update_to_api "failed" "TERMINATED" || true; exit 143' SIGTERM

function error_handler() {
  local exit_code="$?"
  local line_number="$1"
  local command="$2"
  local error_message="${RD}[ERROR]${CL} in line ${RD}$line_number${CL}: exit code ${RD}$exit_code${CL}: while executing command ${YW}$command${CL}"
  post_update_to_api "failed" "${command}"
  echo -e "\n$error_message\n"
  cleanup_vmid
}

TEMP_DIR=$(mktemp -d)
pushd "$TEMP_DIR" >/dev/null

function default_settings() {
  vm_apply_machine_type "q35"
  VMID=$(get_valid_nextid)
  DISK_SIZE="200G"
  DISK_CACHE=""
  HN="packetfence"
  CPU_TYPE=" -cpu host"
  CORE_COUNT="4"
  RAM_SIZE="16384"
  BRG="vmbr0"
  MAC="$GEN_MAC"
  VLAN=""
  MTU=""
  START_VM="yes"
  METHOD="default"
  vm_echo_default_settings
}

function advanced_settings() {
  METHOD="advanced"
  vm_prompt_vmid "${VMID:-$(get_valid_nextid)}"
  vm_prompt_machine_type "q35"
  vm_prompt_disk_size "200G"
  vm_prompt_disk_cache "none"
  vm_prompt_hostname "packetfence"
  vm_prompt_cpu_model "host"
  vm_prompt_cpu_cores "4"
  vm_prompt_ram "16384"
  vm_prompt_bridge "vmbr0"
  vm_prompt_mac "$GEN_MAC"
  vm_prompt_vlan
  vm_prompt_mtu
  vm_prompt_verbose "no"
  vm_prompt_start_vm "yes"

  if vm_confirm_advanced_settings "Ready to create a ${APP} VM?"; then
    echo -e "${CREATING}${BOLD}${DGN}Creating a ${APP} VM using the above advanced settings${CL}"
  else
    header_info
    echo -e "${ADVANCED}${BOLD}${RD}Using Advanced Settings${CL}"
    advanced_settings
  fi
}

header_info "$APP"
get_app_metadata

# PacketFence 15.2 supports Debian 12 (bookworm) or RHEL 8 only; its apt
# repository ships bookworm packages. Pin the OS instead of offering the
# catalogue choice so a Debian 13/Ubuntu pick cannot half-install.
OS_TYPE="debian"
OS_VERSION="12"
OS_CODENAME="bookworm"
OS_DISPLAY="Debian 12 (Bookworm)"
USE_CLOUD_INIT="no"

vm_start_script "Use Default Settings?\n\nDefaults:\n• 4 CPU Cores\n• 16 GB RAM\n• 200 GB Disk\n• ${OS_DISPLAY}" 14 58

post_to_api_vm
vm_select_storage "$HN"

ensure_virt_customize
download_and_cache_image

# PacketFence plus its MariaDB/FreeRADIUS/Docker dependencies do not fit on
# the cloud image's small root, and the install runs before the disk is
# resized, so grow a copy of the image first and build from that.
EXPANDED_IMAGE="${TEMP_DIR}/packetfence-base.qcow2"
cp "$CACHE_FILE" "$EXPANDED_IMAGE"
vm_expand_image "$EXPANDED_IMAGE" "$DISK_SIZE" || {
  msg_error "Could not grow the image root filesystem to ${DISK_SIZE}; PacketFence would not fit"
  exit 1
}
CACHE_FILE="$EXPANDED_IMAGE"

customize_vm_image
create_app_vm
wait_for_vm_ip
show_app_vm_summary

echo -e "${INFO}${YW} Open the PacketFence configurator and finish the first-time setup (network, database, admin account):${CL}"
echo -e "${TAB}${BGN}https://${VM_IP:-<IP>}:1443${CL}"
echo -e "${INFO}${YW} This VM ships with one management NIC (upstream minimum). Out-of-band RADIUS enforcement works on it; for registration/inline VLAN enforcement add a second NIC on a VLAN trunk (the bridge must be VLAN-aware), e.g.:${CL}"
echo -e "${TAB}${BGN}qm set ${VMID} -net1 virtio,bridge=vmbr0,trunks=<registration-vlan>;<isolation-vlan>${CL}"
echo -e "${INFO}${YW} Upstream requires Secure Boot disabled and AppArmor off inside the guest; the installer disables AppArmor and this VM template does not enable Secure Boot. Do not re-enable either for PacketFence.${CL}"
echo -e "${INFO}${YW} Take a clean baseline snapshot once the configurator completes:${CL}"
echo -e "${TAB}${BGN}qm snapshot ${VMID} baseline-clean${CL}"

post_update_to_api "done" "none"
msg_ok "Completed successfully!\n"

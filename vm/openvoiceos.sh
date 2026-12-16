#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenVoiceOS/ovos-docker | https://github.com/OpenVoiceOS/ovos-installer

# The VM runs install/openvoiceos-install.sh from this repository inside the
# image, through community-scripts/core's vm-app.func.
#
# OpenVoiceOS is VM-only in this catalogue, deliberately, and only as the
# headless server profile. Upstream distributes the assistant as a family of
# services (message bus on the fixed port 8181, ovos-core, listener, audio,
# PHAL, one container per skill) installed by the interactive ovos-installer
# or run as the host-networked ovos-docker compose stack; the full local
# assistant additionally needs a microphone, a speaker and /dev/snd audio
# hardware at the listener, plus privileged PHAL, none of which a racked
# Proxmox host or an unprivileged container can honestly provide. The server
# profile upstream ships for exactly this split (its scenario-server.yml:
# containers method, profile server) is messagebus + ovos-core + the HiveMind
# hub listener/CLI plus the default skills, all host-networked inside the
# guest, with voice satellites elsewhere doing the listening. That is the
# shape built here: a Debian 12 VM whose first-boot systemd unit starts the
# pinned ovos-docker v2.2.0 server + skills compose stack, every image pinned
# by stable-channel digest in the guest install script. No microphone,
# speaker, wake word or GUI is claimed for this VM; without a HiveMind
# satellite with a microphone it is a brain with no ears.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/api/api.func")
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-core.func")
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-app.func")
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/vm/cloud-init.func") || true
load_functions

APP="OpenVoiceOS"
APP_TYPE="vm"
NSAPP="openvoiceos"
APP_INSTALL_SCRIPT="openvoiceos"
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
openvoiceos_cleanup() {
  local _rc=$?
  if [[ -n "${WORK_FILE:-}" && -f "${WORK_FILE}" ]]; then
    rm -f "${WORK_FILE}"
  fi
  (exit "$_rc")
  cleanup
}
trap openvoiceos_cleanup EXIT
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
  DISK_SIZE="32G"
  DISK_CACHE=""
  HN="openvoiceos"
  CPU_TYPE=" -cpu host"
  CORE_COUNT="4"
  RAM_SIZE="4096"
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
  vm_prompt_disk_size "32G"
  vm_prompt_disk_cache "none"
  vm_prompt_hostname "openvoiceos"
  vm_prompt_cpu_model "host"
  vm_prompt_cpu_cores "4"
  vm_prompt_ram "4096"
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

# The guest install pins Debian 12 (bookworm): Docker CE publishes its stable
# apt repository for bookworm, and pinning the OS here keeps a Debian 13 or
# Ubuntu catalogue pick from half-installing against the guest asserts.
OS_TYPE="debian"
OS_VERSION="12"
OS_CODENAME="bookworm"
OS_DISPLAY="Debian 12 (Bookworm)"
USE_CLOUD_INIT="no"

vm_start_script "Use Default Settings?\n\nDefaults:\n• 4 CPU Cores\n• 4 GB RAM\n• 32 GB Disk\n• ${OS_DISPLAY}" 14 58

post_to_api_vm
vm_select_storage "$HN"

ensure_virt_customize
download_and_cache_image

# Docker CE plus the pulled OVOS images do not fit on the cloud image's small
# root, and the install runs before the disk is resized, so grow a copy of
# the image first and build from that.
EXPANDED_IMAGE="${TEMP_DIR}/openvoiceos-base.qcow2"
cp "$CACHE_FILE" "$EXPANDED_IMAGE"
vm_expand_image "$EXPANDED_IMAGE" "$DISK_SIZE" || {
  msg_error "Could not grow the image root filesystem to ${DISK_SIZE}; the OVOS images would not fit"
  exit 1
}
CACHE_FILE="$EXPANDED_IMAGE"

customize_vm_image
create_app_vm
wait_for_vm_ip

# Honest readiness, bounded: the guest starts its stack from a first-boot
# systemd unit that pulls the fifteen pinned images, which takes minutes on
# a slow link, so probe the message bus port (8181, the fixed upstream bus
# port the compose healthcheck uses) for a bounded window and warn instead
# of failing VM creation when it has not answered yet. A listening bus
# proves messagebus + ovos-core came up headless; it says nothing about
# wake-word recognition, which needs a satellite microphone this VM does
# not have and this script does not claim.
if [[ -n "${VM_IP:-}" ]]; then
  msg_info "Probing the OpenVoiceOS message bus at ${VM_IP}:8181 (bounded, first-boot image pull can take several minutes)"
  bus_attempts=0
  while ((bus_attempts < 80)) &&
    ! timeout 2 bash -c "</dev/tcp/${VM_IP}/8181" 2>/dev/null; do
    bus_attempts=$((bus_attempts + 1))
    sleep 3
  done
  if ((bus_attempts < 80)); then
    msg_ok "OpenVoiceOS message bus is accepting connections on 8181"
  else
    msg_warn "Message bus did not answer on 8181 within the probe window; the first-boot pull may still be running. Check inside the guest with: systemctl status openvoiceos and docker ps"
  fi
  msg_info "Probing the HiveMind hub port 5678 (bounded)"
  hivemind_attempts=0
  while ((hivemind_attempts < 20)) &&
    ! timeout 2 bash -c "</dev/tcp/${VM_IP}/5678" 2>/dev/null; do
    hivemind_attempts=$((hivemind_attempts + 1))
    sleep 3
  done
  if ((hivemind_attempts < 20)); then
    msg_ok "HiveMind hub is accepting connections on 5678"
  else
    msg_warn "HiveMind hub did not answer on 5678 within the probe window; check docker ps and journalctl -u openvoiceos inside the guest"
  fi
else
  msg_warn "No VM IP was reported, skipping the message-bus probe; verify inside the guest with systemctl status openvoiceos once it is up"
fi

show_app_vm_summary

echo -e "${INFO}${YW} This is the headless OpenVoiceOS server: messagebus (8181), ovos-core, the HiveMind hub (5678) and the default skills. It has no microphone, speaker, wake word or GUI, and does not claim any:${CL}"
echo -e "${TAB}${BGN}Voice input needs a HiveMind satellite with a microphone (for example a Raspberry Pi running upstream raspOVOS, or a machine running ovos-installer with the listener or satellite profile)${CL}"
echo -e "${INFO}${YW} Create a satellite login in the guest (prints the access key and password to hand to the satellite; upstream generates them, nothing is stored in this repository):${CL}"
echo -e "${TAB}${BGN}docker compose -p openvoiceos --project-directory /opt/openvoiceos/compose exec hivemind_cli hivemind-core add-client --name <room>${CL}"
echo -e "${TAB}${BGN}docker compose -p openvoiceos --project-directory /opt/openvoiceos/compose exec hivemind_cli hivemind-core allow-msg ovos.utterance.handle <node-id>${CL}"
echo -e "${INFO}${YW} Security: the message bus port 8181 is unauthenticated upstream and the stack uses host networking inside the guest. Keep this VM on a trusted LAN or management VLAN and never port-forward 8181 or 5678 to the internet.${CL}"
echo -e "${INFO}${YW} Take a clean baseline snapshot once the stack is up:${CL}"
echo -e "${TAB}${BGN}qm snapshot ${VMID} baseline-clean${CL}"

post_update_to_api "done" "none"
msg_ok "Completed successfully!\n"

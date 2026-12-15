#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openccu.de/ | https://github.com/OpenCCU/OpenCCU

# RaspberryMatic was renamed to OpenCCU in release 3.83.6.20251025; this
# installer fetches the current OpenCCU appliance. OpenCCU ships as firmware
# images, not as a package installable into a Debian/Ubuntu cloud image, so
# this VM imports the official x86_64 OVA (`qm importovf`) instead of running
# install/raspberrymatic-install.sh through vm-app.func. That install script
# exists only as the in-guest reference for what the appliance already
# contains; it is never executed by this VM script.
#
# Evidence: OpenCCU releases publish a standalone `.ova` asset alongside its
# `.sha256` (release 3.89.14.20261121 re-verified), and upstream's own
# scripts/install-proxmox.sh imports it with `qm importovf` on x86_64, sets
# 2 vCPU / 2048 MiB, resizes scsi0 to the chosen disk size (minimum 6 GB,
# default 8 GB), attaches the network as virtio on vmbr0, enables the
# i6300esb watchdog, and passes a detected Homematic RF USB stick through
# as usb0. This script mirrors that shape through community-scripts/core
# helpers, adds SHA-256 verification from the release asset digest, and
# refuses ARM hosts honestly: the OVA is x86_64 only, and the ARM path needs
# the generic-aarch64 image plus OVMF/EFI, which this catalogue does not
# paper over with a cloud image.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-core.func")
load_functions

APP="RaspberryMatic (OpenCCU)"
APP_TYPE="vm"
NSAPP="raspberrymatic-vm"
var_os="openccu"
var_version=" "

GEN_MAC=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
RANDOM_UUID="$(cat /proc/sys/kernel/random/uuid)"
METHOD=""
THIN="discard=on,ssd=1,"

header_info "$APP"

set -Eeuo pipefail
shopt -s inherit_errexit
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'post_update_to_api "failed" "130"; exit 130' SIGINT
trap 'post_update_to_api "failed" "143"; exit 143' SIGTERM
trap 'post_update_to_api "failed" "129"; exit 129' SIGHUP

vm_require_arch amd64
vm_preflight
vm_require_tools jq tar unzip

TEMP_DIR=$(mktemp -d)
pushd "$TEMP_DIR" >/dev/null

function default_settings() {
  METHOD="default"
  VMID=$(get_valid_nextid)
  vm_apply_machine_type "q35"
  DISK_SIZE="8G"
  DISK_CACHE=""
  HN="openccu"
  CPU_TYPE=""
  CORE_COUNT="2"
  RAM_SIZE="2048"
  BRG="vmbr0"
  MAC="$GEN_MAC"
  VLAN=""
  MTU=""
  START_VM="yes"
  vm_echo_default_settings
}

function advanced_settings() {
  METHOD="advanced"
  vm_prompt_vmid "${VMID:-$(get_valid_nextid)}"
  vm_prompt_machine_type "q35"
  vm_prompt_disk_size "8G" "Set Disk Size in GiB (minimum 6, recommended 8)"
  vm_prompt_disk_cache "none"
  vm_prompt_hostname "openccu"
  vm_prompt_cpu_model "kvm64"
  vm_prompt_cpu_cores "2"
  vm_prompt_ram "2048"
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

# Upstream binds the first Homematic RF USB stick found on the host
# (HmIP-RFUSB, HB-RF-USB-2, HB-RF-USB, HM-CFG-USB-2). Mirror that detection
# so a stick plugged into the Proxmox host works without manual qm edits;
# no stick is fine too (an HB-RF-ETH LAN gateway needs no passthrough).
function select_usb_rf_device() {
  RF_USB_DEVICE=""
  [[ "${VM_UNATTENDED:-0}" == "1" ]] && return 0
  command -v lsusb >/dev/null 2>&1 || return 0

  local menu=() line id item
  while read -r line; do
    id="$(printf '%s\n' "$line" | awk '{print $6}')"
    case "$id" in
    1b1f:c020 | 10c4:8c07 | 0403:6f70 | 1b1f:c00f)
      item="$(printf '%s\n' "$line" | cut -d' ' -f7-)"
      menu+=("$id" "$item" "OFF")
      ;;
    esac
  done < <(lsusb 2>/dev/null || true)

  ((${#menu[@]} == 0)) && return 0
  if vm_dialog radiolist "HOMEMATIC RF USB" "Bind a Homematic RF USB stick on this host to the VM as usb0?\n\nTo bind none (for example when using an HB-RF-ETH LAN gateway), confirm with no entry highlighted." 14 70 5 "${menu[@]}"; then
    RF_USB_DEVICE="$VM_DIALOG_RESULT"
  else
    exit_script
  fi
  [[ -n "$RF_USB_DEVICE" ]] && msg_ok "Binding RF USB device ${CL}${BL}${RF_USB_DEVICE}${CL} as usb0"
}

vm_start_script "Use Default Settings?\n\nDefaults:\n• 2 CPU Cores\n• 2 GB RAM\n• 8 GB Disk (minimum 6 GB)\n• OpenCCU OVA (x86_64)" 14 58
post_to_api_vm
vm_select_storage "$HN"
select_usb_rf_device

msg_info "Retrieving the latest OpenCCU OVA release"
if ! vm_release_asset github OpenCCU/OpenCCU 'OpenCCU-[^/]*\.ova$'; then
  exit 1
fi
URL="$VM_RELEASE_URL"
OVA_VERSION="$VM_RELEASE_VERSION"
var_version="$OVA_VERSION"
msg_ok "Latest OpenCCU release: ${CL}${BL}${OVA_VERSION}${CL}"

CACHE_FILE="$(vm_image_cache_path "$URL")"
vm_fetch_image "$URL" "$CACHE_FILE" --cache --min-bytes $((50 * 1024 * 1024)) --sha256 "$VM_RELEASE_SHA256" || exit 115

msg_info "Extracting the OpenCCU OVA appliance"
OVA_DIR="${TEMP_DIR}/ova"
mkdir -p "$OVA_DIR"
tar -xf "$CACHE_FILE" -C "$OVA_DIR"
OVF_FILE="$(find "$OVA_DIR" -maxdepth 1 -name '*.ovf' -print -quit)"
if [[ -z "$OVF_FILE" ]]; then
  msg_error "The downloaded OVA contains no .ovf descriptor"
  exit 1
fi
msg_ok "Extracted $(basename "$OVF_FILE")"

vm_claim_vmid
msg_info "Importing the OpenCCU OVA into storage (${STORAGE})"
IMPORT_OPT=()
if [[ "${STORAGE_TYPE:-}" == "dir" || "${STORAGE_TYPE:-}" == "nfs" ]]; then
  IMPORT_OPT=(-format qcow2)
fi
qm importovf "$VMID" "$OVF_FILE" "$STORAGE" "${IMPORT_OPT[@]}"
vm_mark_created

DISK_ID="$(qm config "$VMID" | grep -E '^(sata|scsi)[0-9]+:' | head -n 1 | cut -d' ' -f2 | cut -d',' -f1)"
if [[ -z "$DISK_ID" ]]; then
  msg_error "Could not determine the imported OpenCCU disk from the VM configuration"
  exit 1
fi

msg_info "Configuring the OpenCCU VM (upstream profile: virtio NIC on ${BRG}, i6300esb watchdog, scsi0 boot)"
qm set "$VMID" \
  --acpi 1 \
  --vcpus "$CORE_COUNT" \
  --numa 1 \
  --agent 1,fstrim_cloned_disks=1,type=virtio \
  --hotplug network,disk,usb,cpu,memory \
  --net0 "virtio,bridge=${BRG},macaddr=${MAC}${VLAN}${MTU},firewall=1" \
  --onboot 1 \
  --tablet 0 \
  --watchdog model=i6300esb,action=reset \
  --ostype l26 \
  --scsihw virtio-scsi-single \
  --delete sata0 \
  --scsi0 "${DISK_ID},discard=on,iothread=1" \
  --boot order=scsi0 \
  --name "$HN" >/dev/null
qm set "$VMID" --memory "$RAM_SIZE" >/dev/null
if [[ -n "${RF_USB_DEVICE:-}" ]]; then
  qm set "$VMID" --usb0 "host=${RF_USB_DEVICE},usb3=1" >/dev/null
  msg_ok "Bound RF USB device ${RF_USB_DEVICE} as usb0"
fi
set_description

# Core's vm_resize_disk only grows the block device; OpenCCU grows its
# user partition on first boot, exactly as upstream's installer relies on.
# DISK_SIZE may arrive as a bare number via VM_DISK_SIZE, so normalise it.
[[ "$DISK_SIZE" =~ ^[0-9]+$ ]] && DISK_SIZE="${DISK_SIZE}G"
vm_resize_disk "scsi0" "$DISK_SIZE"

vm_start_vm "${APP} VM"
vm_wait_for_ip 360 || true
vm_print_summary "Version=${OVA_VERSION}" "Web UI=http://<VM-IP>/" "Console=Proxmox VM console"
vm_next_steps \
  "Wait for OpenCCU to finish first boot, then open http://<VM-IP>/ (:<port> per the WebUI first-run wizard) and set the admin password under Settings -> User management." \
  "Network: this VM is bridged on ${BRG}. Keep it on the LAN bridge (vmbr0) so Homematic IP devices, the HB-RF-ETH LAN gateway and broadcasts/multicast discovery stay on the same L2 segment; a routed/NAT network breaks RF device discovery." \
  "RF radio: bind a USB Homematic module (HmIP-RFUSB / HB-RF-USB-2) to the VM (USB passthrough, usb0) or point OpenCCU at an HB-RF-ETH LAN gateway. Without either, the WebUI runs but no Homematic devices can be paired." \
  "Updates: use the OpenCCU WebUI firmware update (Settings -> Control Panel -> Central maintenance) with the *-ova.zip asset; this script only installs the initial appliance." \
  "E2E waiver: the dockur/proxmox harness only exercises LXC creation and cannot boot this OVA appliance VM (no RF hardware, x86_64 OVA import), so CI E2E does not cover this script; see the PR body."
vm_finish "${APP} VM created. Open http://<VM-IP>/ after first boot to complete setup."

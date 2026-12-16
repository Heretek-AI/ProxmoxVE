#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gns3.com/ | https://github.com/GNS3/gns3-gui/releases

# GNS3 Server is VM-only in this catalogue, deliberately. The homebrew-tap
# assessment (Heretek-AI/homebrew-tap PR #196, docs/gns3-server-assessment.md)
# proved a formula cannot ship it: the ubridge interconnection helper needs
# root, a setuid binary, or the CAP_NET_RAW file capability, QEMU nodes need
# /dev/kvm, and the API plus console/VNC/UDP port ranges are LAN-facing by
# design. An unprivileged LXC drops the capabilities and has no /dev/kvm for
# nested nodes either. The supported shape is upstream's own GNS3 VM KVM
# appliance, so this script imports the official pinned archive with
# vm_import_disk instead of running install/gns3-server-install.sh through
# vm-app.func. That install script exists only as the in-guest reference for
# what the appliance already contains; it is never executed by this VM script.
#
# Evidence (re-verified 2026-12-15): GNS3/gns3-gui release v2.2.63 publishes
# GNS3.VM.KVM.2.2.63.tar.xz (688128744 bytes). Its SHA-256 below matches both
# the GitHub release asset digest and the release's GNS3.VM.checksums.sha256,
# and a local download of the archive hashed to the same value. The archive
# holds gns3vm-disk1.qcow2 (100G virtual system disk), gns3vm-disk2.qcow2
# (1T virtual sparse data disk), gns3vm_libvirt.xml and start-gns3vm.sh. The
# upstream libvirt profile is 2 vCPU host-passthrough, virtio disks in
# disk1-then-disk2 order and a virtio NIC; this script mirrors that shape
# with 4 vCPU and 4096 MiB RAM for nested lab nodes.
#
# Host requirement, checked before any download: nested virtualization must
# be enabled on the Proxmox host (kvm_intel or kvm_amd nested=Y) and the
# guest CPU is fixed to host passthrough, because GNS3 QEMU nodes inside the
# appliance need /dev/kvm and a portable CPU model exposes no vmx/svm flag
# to nest on. Portable models are therefore not offered as a choice.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-core.func")
load_functions

APP="GNS3 Server"
APP_TYPE="vm"
NSAPP="gns3-server"
var_os="gns3vm"
var_version="2.2.63"

GEN_MAC=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
RANDOM_UUID="$(cat /proc/sys/kernel/random/uuid)"
METHOD=""
THIN="discard=on,ssd=1,"

# Pinned official appliance archive. The VM-ID/disk size below is the
# appliance system disk's virtual size (100G); the second disk is a 1T
# sparse data disk and neither size is resized by this script.
GNS3_VERSION="2.2.63"
GNS3_ARCHIVE_SHA256="621e96da9b675374f079fbd80c2a21fbaabb38fea18aef638cc213a6b5f9b964"
GNS3_ARCHIVE_BYTES="688128744"
DISK_SIZE="100G"

header_info "$APP"

set -Eeuo pipefail
shopt -s inherit_errexit
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'post_update_to_api "failed" "130"; exit 130' SIGINT
trap 'post_update_to_api "failed" "143"; exit 143' SIGTERM
trap 'post_update_to_api "failed" "129"; exit 129' SIGHUP

# GNS3 nodes are QEMU/KVM guests inside this VM, so the host must expose
# nested virtualization. Fail closed before downloading ~660 MB when the
# module parameter is readable and disabled; an operator who knowingly
# wants an API-only VM (no nested nodes) can override explicitly.
function check_nested_virtualization() {
  local param="" nested=""

  if [[ -f /sys/module/kvm_intel/parameters/nested ]]; then
    param="/sys/module/kvm_intel/parameters/nested"
  elif [[ -f /sys/module/kvm_amd/parameters/nested ]]; then
    param="/sys/module/kvm_amd/parameters/nested"
  fi

  if [[ -n "$param" ]]; then
    nested="$(<"$param")"
    case "$nested" in
    Y | y | 1)
      msg_ok "Host nested virtualization is enabled (${param}=${nested})"
      ;;
    *)
      if [[ "${GNS3_ALLOW_NO_NESTED_VIRT:-0}" == "1" ]]; then
        msg_warn "Host nested virtualization is DISABLED (${param}=${nested}); continuing on operator override GNS3_ALLOW_NO_NESTED_VIRT=1. GNS3 QEMU/KVM nodes inside the VM will not start."
      else
        msg_error "Host nested virtualization is disabled (${param}=${nested}). GNS3 QEMU/KVM nodes need /dev/kvm inside the guest. Enable it on the Proxmox host (module parameter nested=1 for kvm_intel/kvm_amd, then reboot or reload), or re-run with GNS3_ALLOW_NO_NESTED_VIRT=1 for an API-only VM."
        exit 1
      fi
      ;;
    esac
  else
    msg_warn "Could not verify host nested virtualization (no kvm_intel/kvm_amd nested parameter found). Verify nested=Y on the Proxmox host before starting GNS3 nodes."
  fi

  if [[ ! -c /dev/kvm ]]; then
    msg_warn "No /dev/kvm character device on this host; VM creation will likely fail."
  fi
}

vm_require_arch amd64
vm_preflight
vm_require_tools jq tar xz
check_nested_virtualization

TEMP_DIR=$(mktemp -d)
pushd "$TEMP_DIR" >/dev/null

function default_settings() {
  METHOD="default"
  vm_apply_machine_type "q35"
  VMID=$(get_valid_nextid)
  DISK_SIZE="100G"
  DISK_CACHE=""
  HN="gns3-server"
  CPU_TYPE="host"
  CORE_COUNT="4"
  RAM_SIZE="4096"
  BRG="vmbr0"
  MAC="$GEN_MAC"
  VLAN=""
  MTU=""
  START_VM="yes"
  vm_echo_default_settings
}

function advanced_settings() {
  METHOD="advanced"
  CPU_TYPE="host"
  vm_prompt_vmid "${VMID:-$(get_valid_nextid)}"
  vm_prompt_machine_type "q35"
  vm_prompt_hostname "gns3-server"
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

vm_start_script "Use Default Settings?\n\nDefaults:\n• 4 CPU Cores (host passthrough, nested VMs)\n• 4 GB RAM\n• 100 GB system disk + 1 TB sparse data disk (appliance-fixed)\n• GNS3 VM KVM ${GNS3_VERSION} appliance" 16 58
post_to_api_vm
vm_select_storage "$HN"

msg_info "Retrieving the pinned GNS3 VM KVM ${GNS3_VERSION} appliance archive"
URL="https://github.com/GNS3/gns3-gui/releases/download/v${GNS3_VERSION}/GNS3.VM.KVM.${GNS3_VERSION}.tar.xz"
var_version="$GNS3_VERSION"
msg_ok "${CL}${BL}${URL}${CL}"

CACHE_FILE="$(vm_image_cache_path "$URL")"
vm_fetch_image "$URL" "$CACHE_FILE" --cache --exact-bytes "$GNS3_ARCHIVE_BYTES" --sha256 "$GNS3_ARCHIVE_SHA256" || exit 115

msg_info "Extracting the GNS3 VM appliance disks"
EXTRACT_DIR="${TEMP_DIR}/gns3-vm"
mkdir -p "$EXTRACT_DIR"
tar -xJf "$CACHE_FILE" -C "$EXTRACT_DIR"
DISK1_FILE="${EXTRACT_DIR}/gns3vm-disk1.qcow2"
DISK2_FILE="${EXTRACT_DIR}/gns3vm-disk2.qcow2"
for appliance_disk in "$DISK1_FILE" "$DISK2_FILE"; do
  if [[ ! -s "$appliance_disk" ]]; then
    msg_error "The extracted appliance archive is missing $(basename "$appliance_disk")"
    exit 1
  fi
done
msg_ok "Extracted the GNS3 VM system and data disks"

vm_claim_vmid
msg_info "Creating the GNS3 Server VM"
qm create "$VMID"${MACHINE} -agent 1 -tablet 0 -cpu "$CPU_TYPE" \
  -cores "$CORE_COUNT" -memory "$RAM_SIZE" -name "$HN" -tags community-script \
  -net0 "virtio,bridge=${BRG},macaddr=${MAC}${VLAN}${MTU},firewall=1" \
  -onboot 1 -ostype l26 -scsihw virtio-scsi-single -serial0 socket >/dev/null
vm_mark_created

msg_info "Importing the GNS3 appliance disks into storage (${STORAGE})"
vm_import_disk "$VMID" "$DISK1_FILE" "$STORAGE"
DISK1_REF="$VM_IMPORTED_DISK"
vm_import_disk "$VMID" "$DISK2_FILE" "$STORAGE"
DISK2_REF="$VM_IMPORTED_DISK"
rm -f "$DISK1_FILE" "$DISK2_FILE"

msg_info "Attaching the appliance disks (scsi0 system, scsi1 data)"
qm set "$VMID" \
  --scsi0 "${DISK1_REF}" \
  --scsi1 "${DISK2_REF}" \
  --boot order=scsi0 >/dev/null
msg_ok "Attached the GNS3 appliance disks"

# The appliance virtual disk sizes (100G system, 1T sparse data) are fixed
# by upstream and are deliberately not resized here.
set_description
msg_ok "Created the GNS3 Server VM ${CL}${BL}(${HN})"

vm_start_vm "${APP} VM"
vm_wait_for_ip 360 || true

# Bounded host-side readiness probe, only when the guest agent reported an
# IP. The appliance has no cloud-init contract for a fixed address, so when
# no IP is known the manual check in the next steps is the honest signal.
if [[ -n "${VM_IP:-}" ]]; then
  msg_info "Probing the GNS3 API at http://${VM_IP}:3080/v2/version (bounded)"
  api_ready="no"
  for ((attempt = 1; attempt <= 18; attempt++)); do
    if curl -fsS --max-time 5 --proto '=http' "http://${VM_IP}:3080/v2/version" >/dev/null 2>&1; then
      api_ready="yes"
      break
    fi
    sleep 10
  done
  if [[ "$api_ready" == "yes" ]]; then
    msg_ok "GNS3 API answered on port 3080"
  else
    msg_warn "GNS3 API did not answer yet; check manually once the appliance finishes booting: curl -fsS --max-time 5 http://${VM_IP}:3080/v2/version"
  fi
fi

vm_print_summary "Version=${GNS3_VERSION}" "Appliance=GNS3.VM.KVM.${GNS3_VERSION}.tar.xz" "API=http://<VM-IP>:3080" "Disks=scsi0 100G system, scsi1 1T data (sparse)" "Console=Proxmox VM console"
vm_next_steps \
  "Point the GNS3 GUI or web UI at http://<VM-IP>:3080 once the appliance has booted (assign a static DHCP reservation; the appliance itself uses DHCP)." \
  "Security first: upstream ships HTTP auth OFF (sample user/password). Before this API is reachable beyond a trusted lab LAN, open the VM console or SSH as the appliance user, set auth = True with a strong user and password in [Server] in gns3_server.conf, and restart the gns3server service. Do not expose port 3080 to the internet." \
  "Operator firewall steps (this script does not manage your firewall): from trusted lab clients only, allow TCP 3080 (API), TCP 5000-10000 (node console ports, including the 5900-10000 VNC console range) and UDP 20000-30000 (inter-node links) to <VM-IP>." \
  "Nested nodes need the host to keep nested virtualization enabled (kvm_intel/kvm_amd nested=Y) and this VM on host CPU passthrough. If a QEMU node fails with a KVM acceleration error inside GNS3, re-check the host setting first." \
  "Upload your own IOS/appliance images inside the VM (Dynamips and QEMU images are operator-supplied and licensed separately; nothing is bundled here), then create the topology in the GUI." \
  "Updates: import a newer pinned GNS3.VM.KVM appliance as a replacement VM (or follow upstream's in-appliance update path), and keep a backup of the data disk. This script only installs the initial appliance." \
  "E2E waiver: the dockur/proxmox harness only exercises LXC creation and cannot boot this nested-virtualization appliance VM (big pinned image, host nested virt required), so CI E2E does not cover this script; see the PR body." \
  "After first boot and auth is enabled, take a clean baseline snapshot: qm snapshot ${VMID} baseline-clean"
vm_finish "${APP} VM created. Open http://<VM-IP>:3080 after first boot, enable auth in gns3_server.conf, then connect the GNS3 GUI."

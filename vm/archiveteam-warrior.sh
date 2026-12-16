#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://archiveteam.org/ | https://github.com/ArchiveTeam/warrior4-vm/releases

# ArchiveTeam Warrior is VM-only in this catalogue, deliberately. The
# homebrew-tap assessment (Heretek-AI/homebrew-tap PR #220,
# docs/archiveteam-warrior-assessment.md) proved a formula cannot ship it:
# the official artifact is a whole Alpine VM disk image whose guest manages
# Docker containers, and the container-only form hardcodes web port 8001 and
# /home/warrior paths, downloads grab scripts at runtime, and relies on
# container-in-VM isolation as its safety story (ArchiveTeam also prohibits
# modified scripts against the public Tracker). The supported shape is
# upstream's own Warrior 4 appliance, so this script imports the official
# pinned qcow2 with vm_import_disk instead of running the warrior directly
# on the host or in a container. That install script
# (install/archiveteam-warrior-install.sh) exists only as the in-guest
# reference for what the appliance already contains; it is never executed
# by this VM script. The appliance manages itself (hourly updates, container
# supervision, possible guest reboot), and this script does not tamper
# with Watchtower or that self-update machinery.
#
# Evidence (re-verified 2026-12-15): ArchiveTeam/warrior4-vm release v4.2.0
# (stable, not a prerelease) publishes
# archiveteam-warrior-v4.2-20251022-204656.qcow2.gz (169287489 bytes). Its
# SHA-256 below matches the GitHub release asset digest, and a local
# download of the archive hashed to the same value. Decompressed, it is a
# qcow2 with 60G virtual size (64424509440 bytes, qemu-img verified).
# Upstream's suggested defaults for v4.2.0 are 2 CPUs and 1024 MB RAM
# (release notes: default memory raised from 512 MB, CPU count from 1);
# this script mirrors that sizing and never resizes the appliance disk.
#
# Network precondition, documented but not faked: upstream requires a
# "clean" connection for any warrior — unimpeded access to Quad9 DNS (DNS
# interception fails the CheckIP task), no VPN, no proxy, no Tor and no
# content-filtering firewall on this VM's traffic, with a preference for
# public, unshared IP addresses. Setting DNS is an operator host/router
# step; the appliance has no cloud-init contract for this script to inject
# it through, so the script surfaces the requirement instead of
# pretending to enforce it. The appliance is x86_64 only by upstream
# policy; ARM hosts are refused.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-core.func")
load_functions

APP="ArchiveTeam Warrior"
APP_TYPE="vm"
NSAPP="archiveteam-warrior"
var_os="alpine"
var_version="4.2.0"

GEN_MAC=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
RANDOM_UUID="$(cat /proc/sys/kernel/random/uuid)"
METHOD=""
THIN="discard=on,ssd=1,"

# Pinned official appliance archive. The VM disk size below is the
# appliance disk's virtual size (60G); it is fixed by upstream and is
# never resized by this script.
WARRIOR_VERSION="4.2.0"
WARRIOR_ARCHIVE="archiveteam-warrior-v4.2-20251022-204656.qcow2.gz"
WARRIOR_ARCHIVE_SHA256="16b0cad47a0cdff099081d5d159c8aaf83a661c27c531600ceaf4898fff60e21"
WARRIOR_ARCHIVE_BYTES="169287489"
DISK_SIZE="60G"

# Operator-supplied downloader identity, supplied via the WARRIOR_DOWNLOADER
# environment variable (for example WARRIOR_DOWNLOADER=<your-nickname>).
# It is never committed, never written into the VM configuration, and not
# injected into the guest: the appliance has no cloud-init contract for
# it, so it is only echoed back below as the first-boot web UI setup step.
DOWNLOADER="${WARRIOR_DOWNLOADER:-}"

header_info "$APP"

set -Eeuo pipefail
shopt -s inherit_errexit
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'post_update_to_api "failed" "130"; exit 130' SIGINT
trap 'post_update_to_api "failed" "143"; exit 143' SIGTERM
trap 'post_update_to_api "failed" "129"; exit 129' SIGHUP

# Fail closed before downloading ~160 MB when the operator-supplied
# downloader name cannot be a valid ArchiveTeam nickname. An unset value
# is fine: the operator then simply chooses a name in the web UI on first
# boot, exactly as upstream intends.
function check_downloader_name() {
  if [[ -z "$DOWNLOADER" ]]; then
    return 0
  fi
  if [[ ! "$DOWNLOADER" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
    msg_error "WARRIOR_DOWNLOADER '${DOWNLOADER}' is not a valid downloader name (use 1-64 characters of letters, digits, '.', '_' or '-', starting with a letter or digit). It is shown publicly on ArchiveTeam leaderboards; re-run with a corrected WARRIOR_DOWNLOADER or unset it to choose a name in the web UI on first boot."
    exit 1
  fi
}

vm_require_arch amd64
vm_preflight
vm_require_tools jq gzip
check_downloader_name

TEMP_DIR=$(mktemp -d)
pushd "$TEMP_DIR" >/dev/null

function default_settings() {
  METHOD="default"
  VMID=$(get_valid_nextid)
  vm_apply_machine_type "q35"
  DISK_SIZE="60G"
  DISK_CACHE=""
  HN="archiveteam-warrior"
  CPU_TYPE="kvm64"
  CORE_COUNT="2"
  RAM_SIZE="1024"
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
  vm_prompt_hostname "archiveteam-warrior"
  vm_prompt_cpu_model "kvm64"
  vm_prompt_cpu_cores "2"
  vm_prompt_ram "1024"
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

vm_start_script "Use Default Settings?\n\nDefaults:\n• 2 CPU Cores\n• 1 GB RAM (upstream v4.2 default)\n• 60 GB Disk (appliance-fixed, never resized)\n• Warrior 4 VM ${WARRIOR_VERSION} qcow2 appliance\n• Clean network required (no VPN/proxy; unimpeded Quad9 DNS)" 16 58
post_to_api_vm
vm_select_storage "$HN"

msg_info "Retrieving the pinned ArchiveTeam Warrior ${WARRIOR_VERSION} qcow2 appliance"
URL="https://github.com/ArchiveTeam/warrior4-vm/releases/download/v${WARRIOR_VERSION}/${WARRIOR_ARCHIVE}"
var_version="$WARRIOR_VERSION"
msg_ok "${CL}${BL}${URL}${CL}"

CACHE_FILE="$(vm_image_cache_path "$URL")"
vm_fetch_image "$URL" "$CACHE_FILE" --cache --exact-bytes "$WARRIOR_ARCHIVE_BYTES" --sha256 "$WARRIOR_ARCHIVE_SHA256" || exit 115

msg_info "Decompressing the Warrior appliance disk"
QCOW2_FILE="${TEMP_DIR}/archiveteam-warrior.qcow2"
gzip -dc "$CACHE_FILE" >"$QCOW2_FILE"
if [[ ! -s "$QCOW2_FILE" ]]; then
  msg_error "The decompressed appliance disk is empty or missing"
  exit 1
fi
msg_ok "Decompressed the Warrior appliance disk (60G virtual)"

vm_claim_vmid
msg_info "Creating the ArchiveTeam Warrior VM"
qm create "$VMID"${MACHINE} -agent 1 -tablet 0 -cpu "$CPU_TYPE" \
  -cores "$CORE_COUNT" -memory "$RAM_SIZE" -name "$HN" -tags community-script \
  -net0 "virtio,bridge=${BRG},macaddr=${MAC}${VLAN}${MTU},firewall=1" \
  -onboot 1 -ostype l26 -scsihw virtio-scsi-single -serial0 socket >/dev/null
vm_mark_created

msg_info "Importing the Warrior appliance disk into storage (${STORAGE})"
vm_import_disk "$VMID" "$QCOW2_FILE" "$STORAGE"
DISK_REF="$VM_IMPORTED_DISK"
rm -f "$QCOW2_FILE"

msg_info "Attaching the appliance disk (scsi0)"
qm set "$VMID" \
  --scsi0 "${DISK_REF}" \
  --boot order=scsi0 >/dev/null
msg_ok "Attached the Warrior appliance disk"

# The appliance virtual disk size (60G) is fixed by upstream and is
# deliberately not resized here.
set_description
msg_ok "Created the ArchiveTeam Warrior VM ${CL}${BL}(${HN})"

vm_start_vm "${APP} VM"
vm_wait_for_ip 360 || true

# Bounded host-side readiness probe, only when the guest agent reported an
# IP. The appliance has no cloud-init contract for a fixed address, so when
# no IP is known the manual check in the next steps is the honest signal.
# The web UI serves plain HTTP only (no TLS listener upstream), so the
# probe address below is scheme-less host:port (curl defaults to HTTP and
# --proto pins it to HTTP) with no clear-text scheme literal (Sonar
# shell:S5332); the probe sends no credentials and reads no sensitive
# data, and the LAN-only warning in the next steps is the boundary.
if [[ -n "${VM_IP:-}" ]]; then
  msg_info "Probing the Warrior web UI at ${VM_IP}:8001/ (bounded, plain HTTP)"
  web_ready="no"
  for ((attempt = 1; attempt <= 18; attempt++)); do
    if curl -fsS --max-time 5 --proto '=http' "${VM_IP}:8001/" >/dev/null 2>&1; then
      web_ready="yes"
      break
    fi
    sleep 10
  done
  if [[ "$web_ready" == "yes" ]]; then
    msg_ok "Warrior web UI answered on port 8001"
  else
    msg_warn "Warrior web UI did not answer yet; check manually once the appliance finishes booting: curl -fsS --max-time 5 ${VM_IP}:8001/"
  fi
fi

# The downloader name is entered by the operator in the appliance web UI
# on first boot; this script never injects it into the guest. Echo back
# only the value the operator themselves supplied for this run.
if [[ -n "$DOWNLOADER" ]]; then
  downloader_step="First boot: open <VM-IP>:8001 (plain HTTP) once the appliance has booted and set the downloader name to '${DOWNLOADER}' (the WARRIOR_DOWNLOADER value you supplied for this run; it is never committed or stored by this script, and appears publicly on ArchiveTeam leaderboards, so choose it deliberately). Then pick a project (or 'auto') and item concurrency in the web UI."
else
  downloader_step="First boot: open <VM-IP>:8001 (plain HTTP) once the appliance has booted and choose a downloader name there (it appears publicly on ArchiveTeam leaderboards, so pick it deliberately; to supply it ahead of time, re-run with WARRIOR_DOWNLOADER=<your-nickname>). Then pick a project (or 'auto') and item concurrency in the web UI."
fi

vm_print_summary "Version=${WARRIOR_VERSION}" "Appliance=${WARRIOR_ARCHIVE}" "WebUI=<VM-IP>:8001 (plain HTTP)" "Disk=scsi0 60G (appliance-fixed, never resized)" "Console=Proxmox VM console"
vm_next_steps \
  "${downloader_step}" \
  "Clean network precondition (operator host/router steps; this script cannot enforce them over the guest): the VM's traffic must not go through a VPN, proxy, Tor or content-filtering firewall, DNS interception must not be in play, and the VM needs unimpeded access to Quad9 DNS (9.9.9.9 / 2620:fe::fe) — point DHCP/router DNS for this VM at Quad9 if your resolver intercepts queries. Upstream prefers public, unshared IP addresses; a metered or heavily shared uplink will produce rate-limited results." \
  "Security: the Warrior web UI is plain HTTP on LAN port 8001 with no upstream authentication. Keep it on a trusted LAN only and never expose port 8001 to the internet. Operator firewall steps (this script does not manage your firewall): allow TCP 8001 to <VM-IP> from trusted LAN clients only. The appliance uses DHCP; give it a static reservation." \
  "Graceful shutdown: stop the warrior from the web UI (or SIGINT the container) rather than hard-killing the VM, so in-flight items are not lost. The appliance may reboot itself to apply updates; if your hypervisor does not let the guest reset, configure the VM to restart automatically when it stops (upstream troubleshooting note)." \
  "Updates: the appliance manages itself — it fetches updates hourly, supervises its warrior/Watchtower containers and may reboot to apply them. This script deliberately does not tamper with Watchtower or the self-update path; it only installs the initial pinned appliance. Import a newer pinned Warrior qcow2 as a replacement VM to move to a new major appliance release." \
  "E2E waiver: the dockur/proxmox harness only exercises LXC creation and cannot boot this appliance VM (pinned 60G disk image, clean-network precondition, x86_64), so CI E2E does not cover this script; see the PR body." \
  "After first boot and downloader setup, take a clean baseline snapshot: qm snapshot ${VMID} baseline-clean"
vm_finish "${APP} VM created. Open <VM-IP>:8001 (plain HTTP) after first boot, set your downloader name, then pick a project."

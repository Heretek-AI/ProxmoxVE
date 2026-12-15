#!/usr/bin/env bash
# bootstrap-dockur-pve.sh — initialize a fresh dockurr/proxmox guest so that
# community-scripts/core ct/*.sh scripts can run unattended inside it.
#
# Run INSIDE the dockurr/proxmox container (as root) before any pct/ct script:
#   bash bootstrap-dockur-pve.sh
#
# Fixes verified in Spike 2 (docs/IMPLEMENTATION_PROMPT.md §4.3):
#   1. /etc/pve/storage.cfg is missing on a fresh boot — create `dir: local`.
#   2. /dev/loop0..7 nodes may be absent — mknod them (best effort).
#   3. /sys/kernel/security is not mounted — mount securityfs, else fall back
#      to `lxc.apparmor.profile = unconfined` in the LXC common config.
#
# The script is idempotent: re-running it never duplicates config lines.

set -o pipefail

log() { printf '[bootstrap-dockur-pve] %s\n' "$*"; }

# --- 1. /etc/pve/storage.cfg -------------------------------------------------
if [[ ! -f /etc/pve/storage.cfg ]]; then
  mkdir -p /etc/pve /var/lib/vz
  cat >/etc/pve/storage.cfg <<'EOF'
dir: local
	path /var/lib/vz
	content images,rootdir,vztmpl,iso,backup
EOF
  log "wrote /etc/pve/storage.cfg"
else
  log "/etc/pve/storage.cfg already present, leaving untouched"
fi

# --- 2. /dev/loop0..7 --------------------------------------------------------
for i in 0 1 2 3 4 5 6 7; do
  if [[ ! -b "/dev/loop$i" ]]; then
    if mknod -m 660 "/dev/loop$i" b 7 "$i" 2>/dev/null; then
      log "created /dev/loop$i"
    else
      log "WARNING: could not create /dev/loop$i (kernel lacks loop support?)"
    fi
  fi
done

# --- 3. securityfs / AppArmor fallback ---------------------------------------
if [[ ! -d /sys/kernel/security ]]; then
  mkdir -p /sys/kernel/security
fi
if mount -t securityfs securityfs /sys/kernel/security 2>/dev/null; then
  log "mounted securityfs at /sys/kernel/security"
else
  log "securityfs mount unavailable; applying AppArmor unconfined fallback"
  common_conf=/usr/share/lxc/config/common.conf
  if [[ -f "$common_conf" ]] && ! grep -qx 'lxc.apparmor.profile = unconfined' "$common_conf"; then
    printf '%s\n' 'lxc.apparmor.profile = unconfined' >>"$common_conf"
    log "appended lxc.apparmor.profile = unconfined to $common_conf"
  else
    log "AppArmor fallback already present in $common_conf"
  fi
fi

log "bootstrap complete"

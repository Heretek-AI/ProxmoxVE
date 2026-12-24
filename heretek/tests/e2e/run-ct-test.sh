#!/usr/bin/env bash
# run-ct-test.sh — run one community-scripts/core ct/*.sh script unattended
# inside dockurr/proxmox, probe the resulting service, run /usr/bin/update,
# and always tear the container down.
#
# Usage:
#   run-ct-test.sh <ct_script_path> [probe_cmd]
#
#   <ct_script_path>  Path to ct/<app>.sh (relative to the repo checkout or
#                     absolute). Executed with the unattended env contract
#                     from docs/ARCHITECTURE_SPEC.md §3.
#   [probe_cmd]       Optional command run inside the CT via `pct exec`
#                     (e.g. "systemctl is-active myapp"). Default: check the
#                     CT is listed as running by `pct list`.
#
# Environment knobs (all optional):
#   CTID          Container ID to use (default: derived from the script name,
#                 hashed into the 200..299 range, overridable here).
#   APP_NAME      App slug override (default: basename minus .sh).
#   BOOTSTRAP     Set to 0 to skip bootstrap-dockur-pve.sh (default: run it).
#   PROBE_PORT    Optional catalog service port; when set and no explicit
#                 PROBE_CMD is given, probe 127.0.0.1:<port> inside the CT.
#   VAR_CPU / VAR_RAM / VAR_DISK
#                 Explicit overrides (VAR_RAM in MB, VAR_DISK in GB), always
#                 honoured verbatim. Unset: derived from the ct script's own
#                 var_cpu/var_ram/var_disk defaults (proposal 0.6), floored
#                 and capped below; the old fixed 2 CPU / 1024 MB / 8 GB is
#                 only the undeclared fallback.
#   KEEP_ON_FAIL  Set to 1 to keep the failed CT alive for debugging
#                 instead of destroying it in the EXIT trap. On failure the
#                 harness captures in-CT diagnostics (journal, failed
#                 units, listening ports, df, ip) into ARTIFACT_DIR and
#                 leaves the CT running; the caller owns teardown (e.g.
#                 `pct destroy <CTID> --purge` or a VM snapshot rollback).
#                 Default 0: always tear down, preserving prior behaviour.
#   ARTIFACT_DIR  Where the run log and failure artifacts are written.
#                 Default: <cwd>/run-ct-test-artifacts/<app_name>/. The ct
#                 script's stdout/stderr is always tee'd to
#                 $ARTIFACT_DIR/run-ct-test.log, pass or fail.
#
# Exit code: 0 only if create + probe + update all succeed. The EXIT trap
# always stops and destroys the CT. This script is meant to run INSIDE the
# dockurr/proxmox guest (bootstrap first); on a bare runner it fails fast via
# pct's own errors.

set -o pipefail

log() { printf '[run-ct-test] %s\n' "$*"; }
fail() {
  printf '[run-ct-test] ERROR: %s\n' "$*" >&2; exit 1
}

CT_SCRIPT="${1:-}"
PROBE_CMD="${2:-}"

[[ -n "$CT_SCRIPT" ]] || fail "usage: run-ct-test.sh <ct_script_path> [probe_cmd]"
[[ -f "$CT_SCRIPT" ]] || fail "ct script not found: $CT_SCRIPT"
command -v pct >/dev/null 2>&1 || fail "pct not found — run inside dockurr/proxmox (see bootstrap-dockur-pve.sh)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="${APP_NAME:-$(basename "$CT_SCRIPT" .sh)}"

# Deterministic CTID in 200..299 from the app slug (cksum is POSIX-stable).
if [[ -z "${CTID:-}" ]]; then
  hash_val="$(printf '%s' "$APP_NAME" | cksum | awk '{print $1}')"
  CTID=$((200 + (hash_val % 100)))
fi

CREATED_CTID=""

ARTIFACT_DIR="${ARTIFACT_DIR:-$PWD/run-ct-test-artifacts/$APP_NAME}"
RUN_LOG="$ARTIFACT_DIR/run-ct-test.log"
# Fail closed before touching any CT: an unusable artifact path must not
# turn a passing CT script into a bogus failure at the tee stage (and
# must not leave a CT behind because the run log could not be opened).
if ! mkdir -p -- "$ARTIFACT_DIR"; then
  fail "cannot create artifact directory: $ARTIFACT_DIR"
fi
if [[ ! -d "$ARTIFACT_DIR" || ! -w "$ARTIFACT_DIR" ]]; then
  fail "artifact directory is not writable: $ARTIFACT_DIR"
fi
if ! : >>"$RUN_LOG"; then
  fail "cannot write run log: $RUN_LOG"
fi

# Capture post-mortem diagnostics from a kept failed CT. Best-effort only:
# every probe is allowed to fail (the CT may be half-built) and must never
# mask the original failure exit code.
capture_artifacts() {
  local ctid="$1"
  mkdir -p "$ARTIFACT_DIR" || return 0
  {
    echo "== pct list =="
    pct list 2>&1
    echo "== pct status $ctid =="
    pct status "$ctid" 2>&1
  } >"$ARTIFACT_DIR/pct.txt" 2>&1 || true
  timeout 30 pct exec "$ctid" -- journalctl -n 500 --no-pager \
    >"$ARTIFACT_DIR/journal.txt" 2>&1 || true
  timeout 30 pct exec "$ctid" -- sh -c '
    systemctl --failed --no-pager 2>&1; echo ---ss---
    ss -tlnp 2>&1; echo ---df---
    df -h 2>&1; echo ---ip---
    ip a 2>&1' >"$ARTIFACT_DIR/in-ct-status.txt" 2>&1 || true
}

cleanup() {
  local rc=$?
  # KEEP_ON_FAIL=1: on failure, leave the CT this run created running for
  # interactive debugging and capture its diagnostics first. The caller
  # owns teardown. Success (rc=0) always destroys, as before.
  if [[ -n "$CREATED_CTID" && "$rc" -ne 0 && "${KEEP_ON_FAIL:-0}" == "1" ]]; then
    log "KEEP_ON_FAIL=1: keeping failed CT $CREATED_CTID for debugging; artifacts in $ARTIFACT_DIR"
    capture_artifacts "$CREATED_CTID"
    exit "$rc"
  fi
  # Only tear down a CT this run actually created. The ct script allocates
  # its own ID (community-scripts/core picks the next free ID, usually 100),
  # so CREATED_CTID is discovered below; never destroy a pre-existing CT.
  if [[ -n "$CREATED_CTID" ]]; then
    log "teardown: stopping and destroying CT $CREATED_CTID"
    pct shutdown "$CREATED_CTID" --timeout 30 2>/dev/null || pct stop "$CREATED_CTID" 2>/dev/null || true
    pct destroy "$CREATED_CTID" --purge 2>/dev/null || true
  else
    log "teardown: no CT created by this run; nothing to destroy"
  fi
  exit "$rc"
}
trap cleanup EXIT

# --- Bootstrap the guest (storage.cfg, loop nodes, securityfs) ---------------
if [[ "${BOOTSTRAP:-1}" != "0" && -f "$SCRIPT_DIR/bootstrap-dockur-pve.sh" ]]; then
  log "bootstrapping dockur/proxmox guest"
  bash "$SCRIPT_DIR/bootstrap-dockur-pve.sh" 2>&1 | tee -a "$RUN_LOG" || fail "bootstrap-dockur-pve.sh failed"
fi

# --- Create the CT unattended -------------------------------------------------
# Env contract (docs/ARCHITECTURE_SPEC.md §3 / IMPLEMENTATION_PROMPT.md §4.3):
#   mode=default is lowercase — ui/menu.func reads ${mode:-${1:-}}.
#   SSH_CLIENT="" avoids the core.func `set -u` unbound-variable failure.
#   var_timezone=UTC avoids pct_timezone failure on a fresh guest.
# Upstream core allocates the next free CTID itself; snapshot `pct list`
# before/after so teardown only ever destroys the CT this run created.
list_ids() { pct list 2>/dev/null | awk 'NR > 1 {print $1}' | sort -n; }
BEFORE_IDS="$(list_ids)" || fail "could not list CTs before creating the test CT"

# --- Guest sizing: script-derived, proposal 0.6 -------------------------------
# The old fixed 2 CPU / 1024 MB / 8 GB override forced every app through
# caps below its own declared defaults (most Heretek ct scripts declare
# 2048 MB+ / 8 GB+), so oversized installs failed or vacuously passed.
# Derive the guest size from the ct script's own var_cpu/var_ram/var_disk
# defaults instead. Multi-branch scripts (ct/caddy.sh declares per-OS
# 256/512 MB) resolve to the MAXIMUM declared value, so the guest
# satisfies whichever branch the script actually takes. Floors keep tiny
# scripts bootable (the dockur guest + bootstrap need headroom); caps
# bound the job's proven envelope — above the cap the waiver registry
# (tests/heretek/e2e_waivers.json) owns the exception, never a silent
# oversized guest.
#   VAR_CPU:  floor 1, cap 4, fallback 2    VAR_RAM (MB): floor 1024,
#   cap 8192, fallback 1024                 VAR_DISK (GB): floor 8,
#   cap 32, fallback 8
declared_max() {
  # $1 = var name (var_cpu|var_ram|var_disk); prints max declared integer
  # default across the script, or empty when undeclared/non-numeric.
  # Matches the repo's var assignment shape var_ram="${var_ram:-4096}"
  # (anchored on the var name so a longer var_ name cannot bleed in) and
  # returns the numeric default only.
  grep -Eo "${1}=\"\\\$\\{${1}:-[0-9]+\\}\"" "$CT_SCRIPT" 2>/dev/null |
    grep -Eo -- '-[0-9]+' | tr -d '-' | sort -n | tail -n 1 || true
}
clamp_num() {
  # $1=value $2=floor $3=cap $4=fallback
  local v="$1"
  case "$v" in '' | *[!0-9]*) v="$4" ;; esac
  if [ "$v" -lt "$2" ]; then v="$2"; fi
  if [ "$v" -gt "$3" ]; then v="$3"; fi
  printf '%s\n' "$v"
}
if [[ -z "${VAR_CPU:-}" ]]; then VAR_CPU="$(clamp_num "$(declared_max var_cpu)" 1 4 2)"; fi
if [[ -z "${VAR_RAM:-}" ]]; then VAR_RAM="$(clamp_num "$(declared_max var_ram)" 1024 8192 1024)"; fi
if [[ -z "${VAR_DISK:-}" ]]; then VAR_DISK="$(clamp_num "$(declared_max var_disk)" 8 32 8)"; fi
log "guest sizing: var_cpu=$VAR_CPU var_ram=${VAR_RAM}MB var_disk=${VAR_DISK}GB (script-derived, floored/capped; VAR_* env overrides)"

log "running $CT_SCRIPT unattended (APP=$APP_NAME)"
if ! mode=default \
  PHS_SILENT=1 \
  TERM=xterm-256color \
  SSH_CLIENT="" \
  var_timezone=UTC \
  var_cpu="$VAR_CPU" \
  var_ram="$VAR_RAM" \
  var_disk="$VAR_DISK" \
  var_brg=vmbr0 \
  var_net=dhcp \
  var_unprivileged=1 \
  var_verbose=yes \
  var_caddy_xcaddy="${var_caddy_xcaddy:-N}" \
  bash "$CT_SCRIPT" </dev/null 2>&1 | tee -a "$RUN_LOG"; then
  # Even on failure the script may have left a half-built CT behind; claim
  # any new ID for teardown before reporting the failure.
  AFTER_IDS="$(list_ids)"
  CREATED_CTID="$(comm -13 <(printf '%s\n' "$BEFORE_IDS") <(printf '%s\n' "$AFTER_IDS") | head -n 1)"
  fail "ct script failed: $CT_SCRIPT"
fi
AFTER_IDS="$(list_ids)"
CREATED_CTID="$(comm -13 <(printf '%s\n' "$BEFORE_IDS") <(printf '%s\n' "$AFTER_IDS") | head -n 1)"
CTID="${CREATED_CTID:-$CTID}"
[[ -n "$CREATED_CTID" ]] || fail "could not determine the created CTID via pct list delta"
log "created CT $CTID for $APP_NAME"

# --- Verify the CT is running --------------------------------------------------
if ! pct list | awk -v id="$CTID" '$1 == id && $2 == "running" {found=1} END {exit !found}'; then
  fail "CT $CTID is not in running state after create"
fi
log "CT $CTID is running"

# --- Probe the service inside the CT -------------------------------------------
if [[ -n "$PROBE_CMD" ]]; then
  log "probing CT $CTID: $PROBE_CMD"
  pct exec "$CTID" -- bash -c "$PROBE_CMD" </dev/null || fail "probe failed: $PROBE_CMD"
elif [[ -n "${PROBE_PORT:-}" ]]; then
  [[ "$PROBE_PORT" =~ ^[0-9]+$ ]] || fail "PROBE_PORT must be numeric: $PROBE_PORT"
  log "probing catalog interface_port $PROBE_PORT inside CT $CTID"
  pct exec "$CTID" -- sh -c "
    if command -v bash >/dev/null 2>&1; then
      timeout 8 bash -c 'exec 3<>/dev/tcp/127.0.0.1/${PROBE_PORT}'
    elif command -v curl >/dev/null 2>&1; then
      timeout 8 curl -sS -o /dev/null http://127.0.0.1:${PROBE_PORT}/
    elif command -v wget >/dev/null 2>&1; then
      timeout 8 wget -q -O /dev/null http://127.0.0.1:${PROBE_PORT}/
    else
      echo 'no probe client (bash/curl/wget) available inside CT' >&2
      exit 1
    fi
  " </dev/null || fail "probe failed for port $PROBE_PORT"
else
  log "no probe_cmd/PROBE_PORT given; running default liveness check"
  pct exec "$CTID" -- true </dev/null || fail "default probe (pct exec true) failed"
fi

# --- Run the in-CT updater -------------------------------------------------------
log "running /usr/bin/update inside CT $CTID (first pass)"
pct exec "$CTID" -- test -x /usr/bin/update </dev/null || fail "/usr/bin/update missing inside CT $CTID"
pct exec "$CTID" -- /usr/bin/update </dev/null || fail "/usr/bin/update failed inside CT $CTID"
log "running /usr/bin/update inside CT $CTID (second pass, idempotence)"
pct exec "$CTID" -- /usr/bin/update </dev/null || fail "second /usr/bin/update failed inside CT $CTID"

log "PASS: $APP_NAME (CTID=$CTID) created, probed, and updated successfully"
exit 0

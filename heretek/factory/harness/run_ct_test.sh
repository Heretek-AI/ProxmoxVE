#!/usr/bin/env bash
# run_ct_test.sh — run one community-scripts ProxmoxVE ct/*.sh inside a nested
# PVE test VM (pve-test-fast / pve-test-slow), verify service/port health,
# run the candidate commit's update_script inside the CT, and always destroy
# the deterministic test CT in an EXIT trap.
#
# Usage:
#   run_ct_test.sh --commit <40-hex-sha> --app <slug> --slot <1..8> --timeout <sec>
#
# Slot N maps deterministically to VMID=900N (no nextid races). Fast lane uses
# slots 1..6 on pve-test-fast; slow lane uses slots 7..8 on pve-test-slow.
#
# Environment (optional):
#   FACTORY_REPO_DIR       checked-out ProxmoxVE worktree (default: $PWD)
#   FACTORY_CORE_DIR       local community-scripts/core checkout (default /srv/factory/core if present)
#   FACTORY_ARTIFACT_DIR   log/result directory (default /var/log/factory)
#   FACTORY_RESULT_JSON    override result JSON path
#   FACTORY_PROBE_PORT     probe port override (also --probe-port)
#   FACTORY_PROBE_CMD      explicit probe command inside the CT (also --probe-cmd)
#   FACTORY_MAX_CPU/RAM_MB/DISK_GB  per-run caps (defaults 4 / 3072 / 16)
#   FACTORY_TEMPLATE_STORAGE / FACTORY_CONTAINER_STORAGE (defaults local / local-lvm)
#   FACTORY_NESTED_OK=1    allow running outside pve-test-* (tests only)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

COMMIT=""
APP=""
SLOT=""
TIMEOUT=""
PROBE_PORT="${FACTORY_PROBE_PORT:-}"
PROBE_CMD="${FACTORY_PROBE_CMD:-}"
RESULT_JSON="${FACTORY_RESULT_JSON:-}"
REPO_DIR="${FACTORY_REPO_DIR:-$PWD}"
ARTIFACT_DIR="${FACTORY_ARTIFACT_DIR:-/var/log/factory}"
CORE_DIR="${FACTORY_CORE_DIR:-/srv/factory/core}"
MAX_CPU="${FACTORY_MAX_CPU:-4}"
MAX_RAM="${FACTORY_MAX_RAM_MB:-3072}"
MAX_DISK="${FACTORY_MAX_DISK_GB:-16}"
var_template_storage="${FACTORY_TEMPLATE_STORAGE:-local}"
var_container_storage="${FACTORY_CONTAINER_STORAGE:-local-lvm}"

log() { printf '[run-ct-test] %s\n' "$*"; }
die() { printf '[run-ct-test] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage: run_ct_test.sh --commit <sha> --app <name> --slot <1..8> --timeout <sec> [--probe-port N] [--probe-cmd CMD] [--result-json PATH] [--repo-dir DIR]
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
  --commit) COMMIT="${2:-}"; shift 2 ;;
  --app) APP="${2:-}"; shift 2 ;;
  --slot) SLOT="${2:-}"; shift 2 ;;
  --timeout) TIMEOUT="${2:-}"; shift 2 ;;
  --probe-port) PROBE_PORT="${2:-}"; shift 2 ;;
  --probe-cmd) PROBE_CMD="${2:-}"; shift 2 ;;
  --result-json) RESULT_JSON="${2:-}"; shift 2 ;;
  --repo-dir) REPO_DIR="${2:-}"; shift 2 ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[ -n "$COMMIT" ] || die "--commit is required"
[ -n "$APP" ] || die "--app is required"
[ -n "$SLOT" ] || die "--slot is required"
[ -n "$TIMEOUT" ] || die "--timeout is required"
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "--commit must be a full 40-char lowercase hex SHA"
[[ "$APP" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "invalid --app slug: $APP"
[[ "$SLOT" =~ ^[1-8]$ ]] || die "--slot must be 1..8"
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "--timeout must be positive seconds"

if [ "${FACTORY_NESTED_OK:-0}" != "1" ]; then
  case "$(hostname)" in
  pve-test-*) ;;
  *) die "refusing to run outside nested pve-test-fast/pve-test-slow (host=$(hostname))" ;;
  esac
fi

VMID="900${SLOT}"
# Each slot maps to a deterministic VMID; all workflows on this shard share
# the same slot numbers. Serialize access per slot so two workers can never
# destroy each other's in-flight container.
LOCK_DIR="${FACTORY_LOCK_DIR:-/run/lock}"
mkdir -p "$LOCK_DIR" 2>/dev/null || true
SLOT_LOCK="$LOCK_DIR/factory-slot-${SLOT}.lock"
exec 9>"$SLOT_LOCK" || die "cannot open slot lock $SLOT_LOCK"
if ! flock -w "$TIMEOUT" 9; then
  die "slot $SLOT is busy (lock $SLOT_LOCK)"
fi
CT_SCRIPT="$REPO_DIR/ct/$APP.sh"
[ -f "$CT_SCRIPT" ] || die "ct script not found: $CT_SCRIPT"
command -v pct >/dev/null 2>&1 || die "pct not found"
command -v git >/dev/null 2>&1 || die "git not found"
command -v python3 >/dev/null 2>&1 || die "python3 not found"
command -v timeout >/dev/null 2>&1 || die "timeout not found"

head_sha="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || true)"
[ "$head_sha" = "$COMMIT" ] || die "repo HEAD ($head_sha) does not match --commit ($COMMIT)"

mkdir -p "$ARTIFACT_DIR" || die "cannot create artifact dir: $ARTIFACT_DIR"
LOG_FILE="$ARTIFACT_DIR/${APP}-slot${SLOT}.log"
: >"$LOG_FILE" || die "cannot write log: $LOG_FILE"
[ -n "$RESULT_JSON" ] || RESULT_JSON="$ARTIFACT_DIR/${APP}-slot${SLOT}.json"
SHIM_DIR=""
TMP_TAR=""
HOST_LOG_MARKER="$(mktemp "${TMPDIR:-/tmp}/factory-hostlog-marker.XXXXXX")"
START_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
START_SECONDS=$SECONDS
DEADLINE=$((START_SECONDS + TIMEOUT))

destroy_vmid() {
  if pct status "$VMID" >/dev/null 2>&1; then
    timeout 30 pct stop "$VMID" >/dev/null 2>&1 || true
    timeout 60 pct destroy "$VMID" --purge >/dev/null 2>&1 || true
  fi
  # Prune dump artifacts and any orphaned disk volume left by a failed create.
  rm -f /var/lib/vz/dump/vzdump-lxc-"${VMID}"-* 2>/dev/null || true
  if command -v pvesm >/dev/null 2>&1; then
    pvesm free "local-lvm:vm-${VMID}-disk-0" >/dev/null 2>&1 || true
  fi
}

cleanup() {
  local rc=$?
  if [ -n "$SHIM_DIR" ] && [ -d "$SHIM_DIR" ]; then
    rm -rf "$SHIM_DIR" 2>/dev/null || true
  fi
  if [ -n "$TMP_TAR" ] && [ -f "$TMP_TAR" ]; then
    rm -f "$TMP_TAR" 2>/dev/null || true
  fi
  if [[ -n "${HOST_LOG_MARKER:-}" && -f "$HOST_LOG_MARKER" ]]; then
    rm -f "$HOST_LOG_MARKER" 2>/dev/null || true
  fi
  if [ -n "${VMID:-}" ]; then
    log "cleanup: destroying CT $VMID (exit $rc)"
    destroy_vmid
  fi
  exit "$rc"
}
trap cleanup EXIT

export DIAGNOSTICS=no
export var_diagnostics=no
export TELEMETRY_URL="http://127.0.0.1:0/disabled"
export COMMUNITY_SCRIPTS_NO_TELEMETRY=1
export _API_TELEMETRY_LOADED=1
export _CS_HANGUP=1
export APT_CACHER="${FACTORY_APT_CACHER:-yes}"
export APT_CACHER_IP="${FACTORY_APT_CACHER_IP:-10.99.0.1}"
export var_apt_cacher="${var_apt_cacher:-yes}"
export FACTORY_GH_API_PROXY="${FACTORY_GH_API_PROXY:-http://192.168.31.150:8081}"
export FACTORY_DOCKER_MIRROR="${FACTORY_DOCKER_MIRROR:-http://192.168.31.150:5000}"

# shellcheck source=noninteractive_shim.sh
source "$SCRIPT_DIR/noninteractive_shim.sh" || die "failed to source noninteractive_shim.sh"
SHIM_DIR="${FACTORY_SHIM_DIR:-}"
export FACTORY_SHIM_LOG="$ARTIFACT_DIR/whiptail-shim.log"

if [ -f "$CORE_DIR/core/build.func" ]; then
  export COMMUNITY_SCRIPTS_CORE_DIR="$CORE_DIR"
fi
export COMMUNITY_SCRIPTS_ROOT="$REPO_DIR"

declared_max() {
  local name="$1"
  grep -Eo "${name}=\"\\\$\{${name}:-[0-9]+\}\"" "$CT_SCRIPT" 2>/dev/null |
    grep -Eo -- '-[0-9]+' | tr -d '-' | sort -n | tail -n 1 || true
}
clamp_num() {
  local value="$1" floor="$2" cap="$3" fallback="$4"
  case "$value" in '' | *[!0-9]*) value="$fallback" ;; esac
  [ "$value" -lt "$floor" ] && value="$floor"
  [ "$value" -gt "$cap" ] && value="$cap"
  printf '%s\n' "$value"
}
VAR_CPU="$(clamp_num "$(declared_max var_cpu)" 1 "$MAX_CPU" 1)"
VAR_RAM="$(clamp_num "$(declared_max var_ram)" 512 "$MAX_RAM" 1024)"
VAR_DISK="$(clamp_num "$(declared_max var_disk)" 4 "$MAX_DISK" 8)"

resolve_probe_port() {
  if [ -n "$PROBE_PORT" ]; then
    printf '%s\n' "$PROBE_PORT"
    return 0
  fi
  local catalog="$REPO_DIR/frontend/public/json/$APP.json"
  if [ -f "$catalog" ]; then
    python3 - "$catalog" <<'PY'
import json
import sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
    port = data.get("interface_port")
    if isinstance(port, int):
        print(port)
    elif isinstance(port, str) and port.strip().isdigit():
        print(port.strip())
except Exception:
    pass
PY
  fi
  case "$APP" in
  caddy) printf '80\n' ;;
  esac
}
PROBE_PORT_RESOLVED="$(resolve_probe_port)"

if [ -n "$PROBE_PORT_RESOLVED" ] && ! [[ "$PROBE_PORT_RESOLVED" =~ ^[0-9]+$ ]]; then
  die "probe port is not numeric: $PROBE_PORT_RESOLVED"
fi

destroy_vmid
touch "$HOST_LOG_MARKER"
log "app=$APP commit=$COMMIT slot=$SLOT vmid=$VMID timeout=${TIMEOUT}s cpu=$VAR_CPU ram=${VAR_RAM}MB disk=${VAR_DISK}GB probe_port=${PROBE_PORT_RESOLVED:-auto}"

install_rc=0
update_rc=0
probe_rc=0
last_rc=0
timed_out=0
probe_failed=0

# --- Phase 1: fresh install ---------------------------------------------------
log "phase=install start"
(
  cd "$REPO_DIR" || exit 1
  env \
    PATH="$PATH" HOME="${HOME:-/root}" TMPDIR="${TMPDIR:-/tmp}" \
    PHS_SILENT=1 mode=default MODE=default TERM=dumb \
    SSH_CLIENT="" DEBIAN_FRONTEND=noninteractive \
    var_timezone=UTC var_brg=vmbr0 var_net=dhcp var_unprivileged=1 var_verbose=yes \
    var_ctid="$VMID" var_cpu="$VAR_CPU" var_ram="$VAR_RAM" var_disk="$VAR_DISK" \
    var_template_storage="$var_template_storage" var_container_storage="$var_container_storage" \
    var_caddy_xcaddy=N \
    FACTORY_SHIM_LOG="$FACTORY_SHIM_LOG" \
    DIAGNOSTICS=no var_diagnostics=no \
    TELEMETRY_URL="$TELEMETRY_URL" \
    COMMUNITY_SCRIPTS_NO_TELEMETRY=1 \
    _API_TELEMETRY_LOADED=1 \
    _CS_HANGUP=1 \
    APT_CACHER="$APT_CACHER" APT_CACHER_IP="$APT_CACHER_IP" \
    var_apt_cacher="$var_apt_cacher" \
    FACTORY_GH_API_PROXY="$FACTORY_GH_API_PROXY" \
    FACTORY_DOCKER_MIRROR="$FACTORY_DOCKER_MIRROR" \
    timeout --kill-after=30s "${TIMEOUT}s" bash "$CT_SCRIPT" </dev/null
) >>"$LOG_FILE" 2>&1
install_rc=$?
last_rc=$install_rc
log "phase=install rc=$install_rc"
if [ "$install_rc" -eq 124 ] || [ "$install_rc" -eq 137 ]; then
  timed_out=1
  log "phase=install timed out"
fi

if [ "$install_rc" -ne 0 ]; then
  log "phase=install failed; skipping probe/update"
else
  # --- Phase 2: service / port health ----------------------------------------
  if ! pct status "$VMID" 2>/dev/null | grep -q 'status: running'; then
    log "phase=probe failed: CT $VMID is not running"
    probe_rc=1
    probe_failed=1
  else
    probe_once() {
      local phase="$1"
      if [ -n "$PROBE_CMD" ]; then
        timeout 30 pct exec "$VMID" -- bash -c "$PROBE_CMD" </dev/null
        return $?
      fi
      if [ -n "$PROBE_PORT_RESOLVED" ]; then
        local attempt failed
        for attempt in 1 2 3 4 5 6 7 8 9 10; do
          if timeout 10 pct exec "$VMID" -- bash -c "exec 3<>/dev/tcp/127.0.0.1/${PROBE_PORT_RESOLVED}" </dev/null >/dev/null 2>&1; then
            failed="$(timeout 15 pct exec "$VMID" -- bash -c 'systemctl --failed --no-legend 2>/dev/null | wc -l' </dev/null 2>/dev/null | tr -d '[:space:]')"
            if [ "${failed:-1}" = "0" ]; then
              log "phase=probe ($phase) port $PROBE_PORT_RESOLVED listening (0 failed units)"
              return 0
            fi
          fi
          sleep 1
        done
        log "phase=probe ($phase) port $PROBE_PORT_RESOLVED not healthy after 10 attempts"
        return 1
      fi
      # Generic fallback for apps with no catalog interface_port: require a
      # non-SSH TCP listener or an active non-base systemd service.
      timeout 20 pct exec "$VMID" -- bash -c '
        if command -v ss >/dev/null 2>&1 && ss -H -tln 2>/dev/null | awk "{print \$4}" | grep -vE "(:22)$" | grep -q .; then
          exit 0
        fi
        systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null |
          awk "{print \$1}" | grep -vE "^(ssh|systemd-|cron|dbus|getty|networking|rsyslog|qemu-guest-agent|chrony|unattended-upgrades|ifupdown)" | grep -q .
      ' </dev/null
      return $?
    }
    probe_once install
    probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
      probe_failed=1
    fi
  fi

  if [ "$probe_failed" -eq 0 ]; then
    # --- Phase 3: update_script from the candidate commit -------------------
    remaining=$((DEADLINE - SECONDS))
    if [ "$remaining" -le 5 ]; then
      timed_out=1
      last_rc=124
      log "phase=update skipped: timeout budget exhausted"
    else
      log "phase=update start (remaining ${remaining}s)"
      tar_paths=(ct install heretek/factory/harness/noninteractive_shim.sh)
      if [ -d "$REPO_DIR/heretek/lib" ]; then
        tar_paths+=(heretek/lib)
      fi
      tmp_tar="$(mktemp "${TMPDIR:-/tmp}/factory-repo-XXXXXX.tar")"
      TMP_TAR="$tmp_tar"
      tar_rc=0
      tar -C "$REPO_DIR" -cf "$tmp_tar" "${tar_paths[@]}" >>"$LOG_FILE" 2>&1 || tar_rc=$?
      if [ "$tar_rc" -eq 0 ]; then
        timeout 60 pct exec "$VMID" -- mkdir -p /root/factory-repo </dev/null >>"$LOG_FILE" 2>&1 || tar_rc=$?
      fi
      if [ "$tar_rc" -eq 0 ]; then
        timeout 60 pct push "$VMID" "$tmp_tar" /tmp/factory-repo.tar </dev/null >>"$LOG_FILE" 2>&1 || tar_rc=$?
      fi
      rm -f "$tmp_tar" 2>/dev/null || true
      TMP_TAR=""
      if [ "$tar_rc" -eq 0 ]; then
        timeout 60 pct exec "$VMID" -- bash -c 'tar -xf /tmp/factory-repo.tar -C /root/factory-repo && rm -f /tmp/factory-repo.tar' </dev/null >>"$LOG_FILE" 2>&1 || tar_rc=$?
      fi
      if [ "$tar_rc" -ne 0 ]; then
        update_rc=$tar_rc
        last_rc=$update_rc
        log "phase=update failed staging repo archive (rc=$tar_rc)"
      else
        timeout --kill-after=30s "${remaining}s" pct exec "$VMID" -- \
          env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
          HOME=/root PHS_SILENT=1 mode=default MODE=default TERM=dumb \
          SSH_CLIENT="" DEBIAN_FRONTEND=noninteractive \
          DIAGNOSTICS=no var_diagnostics=no \
          TELEMETRY_URL="http://127.0.0.1:0/disabled" \
          COMMUNITY_SCRIPTS_NO_TELEMETRY=1 \
          _API_TELEMETRY_LOADED=1 \
          _CS_HANGUP=1 \
          FACTORY_GH_API_PROXY="$FACTORY_GH_API_PROXY" \
          FACTORY_DOCKER_MIRROR="$FACTORY_DOCKER_MIRROR" \
          var_cpu="$VAR_CPU" var_ram="$VAR_RAM" var_disk="$VAR_DISK" \
          var_unprivileged=1 var_verbose=yes var_brg=vmbr0 var_net=dhcp var_timezone=UTC \
          bash -c 'source /root/factory-repo/heretek/factory/harness/noninteractive_shim.sh; exec bash "/root/factory-repo/ct/$1.sh"' _ "$APP" </dev/null >>"$LOG_FILE" 2>&1
        update_rc=$?
        if [ "$update_rc" -eq 124 ] || [ "$update_rc" -eq 137 ]; then
          timed_out=1
        fi
        last_rc=$update_rc
        log "phase=update rc=$update_rc"
        if [ "$update_rc" -eq 0 ]; then
          probe_once update
          probe_rc=$?
          if [ "$probe_rc" -ne 0 ]; then
            probe_failed=1
          fi
        fi
      fi
    fi
  fi
fi

capture_host_install_logs() {
  # Modern community-scripts core writes host progress/errors to a host-side
  # BUILD_LOG (/tmp/create-lxc-<session>.log) and a combined failure log
  # (/tmp/<app>-<ctid>-<session>.log), not to stdout.  Append them before the
  # telemetry-noise filter and classification so real errors reach agents.
  [[ -n "${HOST_LOG_MARKER:-}" && -f "$HOST_LOG_MARKER" ]] || return 0
  local combined_files=() f base session
  while IFS= read -r f; do
    [[ -n "$f" ]] && combined_files+=("$f")
  done < <(
    find /tmp -maxdepth 1 -type f -name "*-${VMID}-*.log" -newer "$HOST_LOG_MARKER" \
      -printf '%T@ %p\n' 2>/dev/null | sort -n | awk '{ $1=""; sub(/^ /, ""); print }'
  )
  {
    if [[ "${#combined_files[@]}" -gt 0 ]]; then
      for f in "${combined_files[@]}"; do
        base="$(basename "$f")"
        session="${base#*-${VMID}-}"
        session="${session%.log}"
        printf '\n=== FACTORY HOST COMBINED LOG (%s) ===\n' "$base"
        tail -c 200000 "$f" 2>/dev/null || true
        if [[ -n "$session" && -f "/tmp/create-lxc-${session}.log" ]]; then
          printf '\n=== FACTORY HOST BUILD LOG (create-lxc-%s.log) ===\n' "$session"
          tail -c 200000 "/tmp/create-lxc-${session}.log" 2>/dev/null || true
        fi
        if [[ -n "$session" ]] && pct status "$VMID" >/dev/null 2>&1; then
          printf '\n=== FACTORY CT INSTALL LOG (/root/.install-%s.log) ===\n' "$session"
          timeout 15 pct exec "$VMID" -- cat "/root/.install-${session}.log" </dev/null 2>/dev/null |
            tail -c 200000 || true
        fi
      done
    else
      # Creation failures may happen before the combined failure log exists.
      local build_files=() matched=0
      while IFS= read -r f; do
        [[ -n "$f" ]] && build_files+=("$f")
      done < <(
        find /tmp -maxdepth 1 -type f -name 'create-lxc-*.log' -newer "$HOST_LOG_MARKER" \
          -printf '%T@ %p\n' 2>/dev/null | sort -n | awk '{ $1=""; sub(/^ /, ""); print }'
      )
      for f in "${build_files[@]}"; do
        if grep -q "Container ID: ${VMID}" "$f" 2>/dev/null || [[ "${#build_files[@]}" -eq 1 ]]; then
          printf '\n=== FACTORY HOST BUILD LOG (%s) ===\n' "$(basename "$f")"
          tail -c 200000 "$f" 2>/dev/null || true
          matched=1
        fi
      done
      [[ "$matched" -eq 1 ]] || true
    fi
  } >>"$LOG_FILE" 2>&1
}

strip_telemetry_noise() {
  [ -f "$LOG_FILE" ] || return 0
  python3 - "$LOG_FILE" <<'PY' || true
import re
import sys
from pathlib import Path

p = Path(sys.argv[1])
noise = (
    "Reporting failure to telemetry",
    "Failure reported",
    "Finalizing telemetry report",
    "Telemetry finalized",
    "What would you like to do?",
    "Remove container and exit",
    "Keep container for debugging",
    "Retry with verbose mode",
    "Select option [1-",
    "auto-remove in 60s",
    "kept for debugging",
)
ansi_re = re.compile(r"\x1b(?:\[[0-9;?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[()][A-Za-z0-9]|[@-Z\\-_])")
lines = p.read_text(encoding="utf-8", errors="replace").splitlines(keepends=True)
kept = [
    line for line in lines
    if not any(n in ansi_re.sub("", line) for n in noise)
]
if len(kept) != len(lines):
    p.write_text("".join(kept), encoding="utf-8")
PY
}

capture_ct_diagnostics() {
  if [ "$install_rc" -eq 0 ] && [ "$probe_failed" -eq 0 ] && [ "$update_rc" -eq 0 ]; then
    return 0
  fi
  if ! pct status "$VMID" 2>/dev/null | grep -q 'status: running'; then
    return 0
  fi
  log "capturing pre-destroy diagnostics from CT $VMID"
  {
    printf '\n=== FACTORY CT DIAGNOSTICS ===\n'
    printf -- '--- systemctl --failed ---\n'
    timeout 15 pct exec "$VMID" -- systemctl --failed --no-pager </dev/null 2>&1 || true
    printf -- '--- journalctl -p err..emerg -n 60 ---\n'
    timeout 15 pct exec "$VMID" -- journalctl -p err..emerg -n 60 --no-pager </dev/null 2>&1 || true

    local units
    units="$(
      {
        timeout 10 pct exec "$VMID" -- systemctl --failed --no-legend --plain --no-pager </dev/null 2>/dev/null | awk '{print $1}'
        grep -Eo 'Job for [A-Za-z0-9_.@-]+\.service failed' "$LOG_FILE" 2>/dev/null | awk '{print $3}'
        grep -Eo 'systemctl enable --now [A-Za-z0-9_.@-]+' "$LOG_FILE" 2>/dev/null | awk '{u=$4; if (u !~ /\.service$/) u=u".service"; print u}'
      } | grep -E '^[A-Za-z0-9_.@-]+\.service$' | awk '!seen[$0]++' | head -n 3
    )"
    if [ -n "$units" ]; then
      local unit
      while IFS= read -r unit; do
        [ -n "$unit" ] || continue
        printf -- '--- systemctl status %s ---\n' "$unit"
        timeout 10 pct exec "$VMID" -- systemctl status "$unit" --no-pager -l </dev/null 2>&1 || true
        printf -- '--- journalctl -u %s -n 50 ---\n' "$unit"
        timeout 15 pct exec "$VMID" -- journalctl -u "$unit" -n 50 --no-pager </dev/null 2>&1 || true
      done <<<"$units"
    fi

    printf -- '--- ss -tlnp ---\n'
    timeout 10 pct exec "$VMID" -- ss -tlnp </dev/null 2>&1 || true
    printf -- '--- df -h / ---\n'
    timeout 10 pct exec "$VMID" -- df -h / </dev/null 2>&1 || true
    printf -- '--- free -m ---\n'
    timeout 10 pct exec "$VMID" -- free -m </dev/null 2>&1 || true
  } >>"$LOG_FILE" 2>&1
}

capture_host_install_logs
strip_telemetry_noise
capture_ct_diagnostics

# --- Classification and result JSON -------------------------------------------
CLASS_ARGS=(--log "$LOG_FILE" --exit-code "$last_rc" --install-rc "$install_rc" --update-rc "$update_rc" --json)
if [ "$timed_out" -eq 1 ]; then
  CLASS_ARGS+=(--timed-out)
fi
if [ "$probe_failed" -eq 1 ]; then
  CLASS_ARGS+=(--probe-failed)
fi
CLASS_JSON="$(python3 "$SCRIPT_DIR/classify_failure.py" "${CLASS_ARGS[@]}" 2>/dev/null || true)"
CLASSIFICATION="$(python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("category","FAIL_OTHER"))
except Exception:
    print("FAIL_OTHER")' <<<"$CLASS_JSON")"
[ -n "$CLASSIFICATION" ] || CLASSIFICATION="FAIL_OTHER"

# Cleanup runs before final result? Keep result file outside CT; write now and
# let the EXIT trap destroy the CT. Overall pass requires cleanup too, so mark
# PASS here only when all phases and probes passed.
if [ "$CLASSIFICATION" = "PASS" ]; then
  overall_rc=0
else
  overall_rc=1
fi
if [ "$last_rc" -eq 0 ] && [ "$probe_failed" -eq 0 ] && [ "$timed_out" -eq 0 ]; then
  overall_rc=0
else
  overall_rc=1
fi

FINISH_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
DURATION=$((SECONDS - START_SECONDS))
python3 - "$RESULT_JSON" "$APP" "$COMMIT" "$SLOT" "$VMID" "$(hostname)" "$CLASSIFICATION" \
  "$install_rc" "$update_rc" "$probe_rc" "$PROBE_PORT_RESOLVED" "$DURATION" "$timed_out" \
  "$probe_failed" "$LOG_FILE" "$START_TS" "$FINISH_TS" <<'PY'
import json
import sys

(
    path,
    app,
    commit,
    slot,
    vmid,
    lane,
    classification,
    install_rc,
    update_rc,
    probe_rc,
    probe_port,
    duration,
    timed_out,
    probe_failed,
    log_file,
    started_at,
    finished_at,
) = sys.argv[1:18]
payload = {
    "app": app,
    "commit_sha": commit,
    "slot": int(slot),
    "vmid": int(vmid),
    "lane": lane,
    "status": classification,
    "classification": classification,
    "install_rc": int(install_rc),
    "update_rc": int(update_rc),
    "probe_rc": int(probe_rc),
    "probe_port": int(probe_port) if probe_port.isdigit() else None,
    "duration_seconds": int(duration),
    "timed_out": bool(int(timed_out)),
    "probe_failed": bool(int(probe_failed)),
    "log_path": log_file,
    "started_at": started_at,
    "finished_at": finished_at,
}
with open(path, "w", encoding="utf-8") as handle:
    json.dump(payload, handle, sort_keys=True)
    handle.write("\n")
print(json.dumps(payload, sort_keys=True))
PY

log "result classification=$CLASSIFICATION install_rc=$install_rc update_rc=$update_rc probe_rc=$probe_rc duration=${DURATION}s"
exit "$overall_rc"

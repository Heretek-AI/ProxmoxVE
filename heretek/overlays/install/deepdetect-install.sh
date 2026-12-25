#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jolibrain/deepdetect

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# DeepDetect settings. All values can be preset for unattended installs.
#   DEEPDETECT_VERSION  Pinned deepdetect-cpu wheel version (default: 0.30.2,
#                       matching the SHA256-verified official CPU wheel)
#   DEEPDETECT_HOST     Listen address written to DEEPDETECT_HOST in the
#                       env file (default: var_deepdetect_host from the ct
#                       script, else 127.0.0.1. Must be loopback/wildcard/
#                       localhost or a dotted-quad IPv4 literal; the Python
#                       facade speaks plain HTTP.)
#   DEEPDETECT_PORT     Listen port (default: var_deepdetect_port from the
#                       ct script, else 18144; upstream C++ dede defaults to
#                       localhost:8080)
# Installs the official deepdetect-cpu 0.30.2 cp312 Python wheel (pinned URL
# + verified SHA256) plus PyTorch 2.12.1 / torchvision 0.27.1 CPU wheels
# natively into a Python 3.12 venv under /opt/deepdetect/var/deepdetect via uv.
# Upstream publishes no standalone Linux dede server binary (the C++ REST
# server is Docker-only); the wheel embeds the same runtime and ships the
# deepdetect CLI, while /usr/local/bin/deepdetect-serve provides a loopback
# HTTP facade over that embedded runtime (/info, /services, /predict, /train).
# Models and datasets are not bundled: /opt/deepdetect/models is created for
# operator-supplied files.
DEEPDETECT_VERSION="${DEEPDETECT_VERSION:-0.30.2}"
DEEPDETECT_HOST="${DEEPDETECT_HOST:-${var_deepdetect_host:-127.0.0.1}}"
DEEPDETECT_PORT="${DEEPDETECT_PORT:-${var_deepdetect_port:-18144}}"
DEEPDETECT_DIR="/opt/deepdetect"
DEEPDETECT_LIBEXEC="${DEEPDETECT_DIR}/libexec"
DEEPDETECT_ENV_FILE="${DEEPDETECT_DIR}/deepdetect.env"
DEEPDETECT_VAR_DIR="${DEEPDETECT_DIR}/var/deepdetect"
DEEPDETECT_MODELS_DIR="${DEEPDETECT_DIR}/models"

DEEPDETECT_WHEEL_URL="https://www.deepdetect.com/download/wheels/files/cpu/deepdetect_cpu-0.30.2-cp312-cp312-linux_x86_64.whl"
DEEPDETECT_WHEEL_SHA256="70b2405b457df996a376e77b0fa809a0c14cc1b48068c26a65a90a755ff16027"
DEEPDETECT_TORCH_VERSION="2.12.1"
DEEPDETECT_TORCHVISION_VERSION="0.27.1"
DEEPDETECT_TORCH_INDEX_URL="https://download.pytorch.org/whl/cpu"
DEEPDETECT_WHEEL_INDEX_URL="https://www.deepdetect.com/download/wheels/simple"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range.
deepdetect_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *) ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

deepdetect_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! deepdetect_port_valid DEEPDETECT_PORT "$DEEPDETECT_PORT"; then
  exit 1
fi
if ! deepdetect_host_valid "$DEEPDETECT_HOST"; then
  msg_error "Invalid DEEPDETECT_HOST value: $DEEPDETECT_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$DEEPDETECT_VERSION" == "latest" || ! "$DEEPDETECT_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$DEEPDETECT_VERSION" == *".."* ]]; then
  msg_error "Invalid DEEPDETECT_VERSION value: $DEEPDETECT_VERSION (expected an exact version such as 0.30.2)"
  exit 1
fi

deepdetect_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DEEPDETECT_ENV_FILE" 2>/dev/null | tail -n 1
}

deepdetect_env_host() {
  local host=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    host="$(deepdetect_env_value DEEPDETECT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="$DEEPDETECT_HOST"
    ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

deepdetect_env_port() {
  local port=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    port="$(deepdetect_env_value DEEPDETECT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$DEEPDETECT_PORT"
    ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$DEEPDETECT_PORT"
  fi
  printf '%s\n' "$port"
}

deepdetect_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

deepdetect_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"code":200'* && "$body" == *'"method":"/info"'* ]]
}

deepdetect_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(deepdetect_probe_host "$(deepdetect_env_host)")"
  port="$(deepdetect_env_port)"
  probe_url="http://${probe_host}:${port}/info"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if deepdetect_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libgomp1 \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
deepdetect_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$deepdetect_python_bin" || ! -x "$deepdetect_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${deepdetect_python_bin:-empty})."
  exit 1
fi
ln -sf "$deepdetect_python_bin" /usr/local/bin/python3.12
unset deepdetect_python_bin
deepdetect_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$deepdetect_python_minor" != "3.12" ]]; then
  msg_error "DeepDetect requires CPython 3.12.x (found: ${deepdetect_python_minor:-none})."
  exit 1
fi
unset deepdetect_python_minor
if ! command -v uv >/dev/null 2>&1; then
  msg_error "uv not found on PATH after setup_uv."
  exit 1
fi
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null)) and uv ($(uv --version 2>/dev/null))"

msg_info "Installing native DeepDetect runtime scripts and HTTP facade"
install -d -m 0755 "$DEEPDETECT_DIR" "$DEEPDETECT_LIBEXEC"
deepdetect_runtime_id="$(printf '%s\0%s\0%s\0%s' "$DEEPDETECT_VERSION" "$DEEPDETECT_WHEEL_SHA256" "$DEEPDETECT_TORCH_VERSION" "$DEEPDETECT_TORCHVISION_VERSION" | sha256sum | awk '{print $1}')"

cat <<EOF >"${DEEPDETECT_LIBEXEC}/deepdetect-version"
DEEPDETECT_VERSION=${DEEPDETECT_VERSION}
DEEPDETECT_WHEEL_URI=${DEEPDETECT_WHEEL_URL}
DEEPDETECT_WHEEL_SHA256=${DEEPDETECT_WHEEL_SHA256}
DEEPDETECT_TORCH_VERSION=${DEEPDETECT_TORCH_VERSION}
DEEPDETECT_TORCHVISION_VERSION=${DEEPDETECT_TORCHVISION_VERSION}
DEEPDETECT_TORCH_INDEX_URL=${DEEPDETECT_TORCH_INDEX_URL}
DEEPDETECT_WHEEL_INDEX_URL=${DEEPDETECT_WHEEL_INDEX_URL}
DEEPDETECT_RUNTIME_ID=${deepdetect_runtime_id}
DEEPDETECT_PYTHON=/usr/local/bin/python3.12
DEEPDETECT_UV=$(command -v uv)
DEEPDETECT_VAR_ROOT="\${DEEPDETECT_VAR:-${DEEPDETECT_VAR_DIR}}"
if [[ "\$DEEPDETECT_VAR_ROOT" == /* ]]; then
  DEEPDETECT_VAR_ROOT="\$(realpath -m -- "\$DEEPDETECT_VAR_ROOT")"
fi
DEEPDETECT_HOST="\${DEEPDETECT_HOST:-127.0.0.1}"
DEEPDETECT_PORT="\${DEEPDETECT_PORT:-18144}"
EOF
unset deepdetect_runtime_id

cat <<'DCOMMON' >"${DEEPDETECT_LIBEXEC}/deepdetect-common.sh"
#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "/opt/deepdetect/libexec/deepdetect-version"

DEEPDETECT_STATE="$DEEPDETECT_VAR_ROOT/cpu"
DEEPDETECT_VENV="$DEEPDETECT_STATE/venv"
DEEPDETECT_READY="$DEEPDETECT_STATE/.ready"
DEEPDETECT_LOG="$DEEPDETECT_STATE/setup.log"

deepdetect_usage() {
  cat <<'USAGE'
Usage: deepdetect <command> [options]
       deepdetect-serve [--host HOST] [--port PORT]
       deepdetect-setup [--status|--json|--check|--repair|--reset --yes|--log]

  deepdetect        official upstream CLI (train, infer, export, job, inspect)
  deepdetect-serve  loopback HTTP facade over the embedded DeepDetect runtime
  deepdetect-setup  create or manage the Python 3.12 runtime
USAGE
}

deepdetect_is_ready() {
  [[ -f "$DEEPDETECT_READY" ]] || return 1
  [[ "$(cat "$DEEPDETECT_READY" 2>/dev/null || true)" == "$DEEPDETECT_RUNTIME_ID" ]] || return 1
  [[ -x "$DEEPDETECT_VENV/bin/deepdetect" ]] || return 1
  [[ -x "$DEEPDETECT_VENV/bin/python" ]] || return 1
  "$DEEPDETECT_PYTHON" - "$DEEPDETECT_STATE/state.json" "$DEEPDETECT_RUNTIME_ID" <<'PY' 2>/dev/null
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
ok = (
    isinstance(data, dict)
    and data.get("schema") == 1
    and data.get("status") == "ready"
    and data.get("runtime_id") == sys.argv[2]
)
if not ok:
    raise ValueError("not ready")
PY
}

deepdetect_lock_shared() {
  mkdir -p "$DEEPDETECT_VAR_ROOT" || return $?
  exec 9>"$DEEPDETECT_VAR_ROOT/.cpu.lock" || return $?
  flock -s 9 || return $?
  if ! deepdetect_is_ready; then
    printf 'deepdetect: runtime changed while waiting for its lock; retry the command\n' >&2
    return 2
  fi
}

deepdetect_ensure_runtime() {
  if deepdetect_is_ready; then
    deepdetect_lock_shared || return $?
    return 0
  fi
  if [[ "${DEEPDETECT_NO_BOOTSTRAP:-0}" == "1" ]]; then
    printf 'deepdetect: runtime not initialized. Run: deepdetect-setup\n' >&2
    return 2
  fi
  local rc
  set +e
  if [[ -t 1 ]]; then
    /opt/deepdetect/libexec/deepdetect-bootstrap
  else
    /opt/deepdetect/libexec/deepdetect-bootstrap >/dev/null 2>&1
  fi
  rc=$?
  set -e
  if ((rc != 0)); then
    printf 'deepdetect: setup failed (exit %d); log: %s\n' "$rc" "$DEEPDETECT_LOG" >&2
    if [[ -f "$DEEPDETECT_LOG" ]]; then
      tail -n 40 "$DEEPDETECT_LOG" >&2 || true
    fi
    return "$rc"
  fi
  deepdetect_lock_shared || return $?
}
DCOMMON
chmod 0755 "${DEEPDETECT_LIBEXEC}/deepdetect-common.sh"

cat <<'DBOOT' >"${DEEPDETECT_LIBEXEC}/deepdetect-bootstrap"
#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck disable=SC1091
source "/opt/deepdetect/libexec/deepdetect-common.sh"

STATUS=0 JSON=0 CHECK=0 REPAIR=0 RESET=0 YES=0 LOGONLY=0 QUIET=0

STATE="$DEEPDETECT_VAR_ROOT/cpu"
VENV="$STATE/venv"
STATE_JSON="$STATE/state.json"
READY="$STATE/.ready"
MANAGED="$STATE/.managed"
LOG="$STATE/setup.log"
LOCK="$DEEPDETECT_VAR_ROOT/.cpu.lock"

usage() {
  cat <<'USAGE'
Usage: deepdetect-setup [options]

  (no options)   create or update the runtime
  --status       print runtime status (read-only)
  --json         machine-readable output for --status
  --check        verify the runtime imports (needs the runtime)
  --repair       force a full runtime repair (reinstall dependencies)
  --reset --yes  delete the managed runtime directory
  --log          print the setup log
USAGE
}

while (($#)); do
  case "$1" in
  --status) STATUS=1; shift ;;
  --json) JSON=1; shift ;;
  --check) CHECK=1; shift ;;
  --repair) REPAIR=1; shift ;;
  --reset) RESET=1; shift ;;
  --yes | -y) YES=1; shift ;;
  --log) LOGONLY=1; shift ;;
  --quiet) QUIET=1; shift ;;
  -h | --help) usage; exit 0 ;;
  *) printf 'deepdetect-setup: unknown option: %s\n' "$1" >&2; exit 2 ;;
  esac
done

if [[ "$DEEPDETECT_VAR_ROOT" != /* ]]; then
  printf 'deepdetect-setup: refusing non-absolute runtime root: %s\n' "$DEEPDETECT_VAR_ROOT" >&2
  exit 1
fi
case "$DEEPDETECT_VAR_ROOT" in
/ | "${HOME:-}" | /home | /root | /usr | /etc | /var | /tmp)
  printf 'deepdetect-setup: refusing unsafe runtime root: %s\n' "$DEEPDETECT_VAR_ROOT" >&2
  exit 1
  ;;
*) ;;
esac
if [[ "$(dirname -- "$STATE")" != "$DEEPDETECT_VAR_ROOT" ]]; then
  printf 'deepdetect-setup: refusing non-immediate runtime path: %s\n' "$STATE" >&2
  exit 1
fi

if ((LOGONLY)); then
  if [[ -f "$LOG" ]]; then
    cat "$LOG"
  else
    printf 'deepdetect-setup: no setup log at %s\n' "$LOG" >&2
    exit 1
  fi
  exit 0
fi

emit_status() {
  local ready=false status="absent"
  if [[ -f "$STATE_JSON" ]]; then
    status="$("$DEEPDETECT_PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status","unknown"))' "$STATE_JSON" 2>/dev/null || echo unknown)"
  fi
  if deepdetect_is_ready; then
    ready=true
  fi
  if ((JSON)); then
    "$DEEPDETECT_PYTHON" - "$ready" "$status" "$STATE" "$DEEPDETECT_VERSION" <<'PY'
import json, sys
ready, status, state, version = sys.argv[1:]
print(json.dumps({
    "variant": "cpu",
    "ready": ready == "true",
    "status": status,
    "state": state,
    "version": version,
}, separators=(",", ":")))
PY
  else
    printf 'variant:  cpu\nstate:    %s\nstatus:   %s\nready:    %s\nversion:  %s\n' \
      "$STATE" "$status" "$ready" "$DEEPDETECT_VERSION"
  fi
}

write_state() {
  local status="$1" step="${2:-}"
  "$DEEPDETECT_PYTHON" - "$STATE_JSON.tmp" "$DEEPDETECT_VERSION" "$DEEPDETECT_RUNTIME_ID" "$status" "$step" <<'PY'
import json, sys
path, version, runtime_id, status, step = sys.argv[1:]
with open(path, "w", encoding="utf-8") as handle:
    json.dump({
        "schema": 1,
        "formula_version": version,
        "runtime_id": runtime_id,
        "status": status,
        "step": step,
    }, handle, separators=(",", ":"))
PY
  mv -f "$STATE_JSON.tmp" "$STATE_JSON"
}

if ((STATUS)); then
  emit_status
  exit 0
fi

if ((RESET)); then
  if ((!YES)); then
    printf 'deepdetect-setup: --reset requires --yes\n' >&2
    exit 2
  fi
  mkdir -p "$DEEPDETECT_VAR_ROOT"
  exec 9>"$LOCK"
  flock 9
  if [[ ! -f "$MANAGED" ]]; then
    printf 'deepdetect-setup: no managed runtime at %s\n' "$STATE" >&2
    exit 1
  fi
  rm -rf -- "$STATE"
  printf 'deepdetect-setup: removed %s\n' "$STATE"
  exit 0
fi

if ((CHECK && !REPAIR)); then
  if ! deepdetect_is_ready; then
    printf 'deepdetect-setup: runtime not initialized. Run: deepdetect-setup\n' >&2
    exit 2
  fi
  mkdir -p "$DEEPDETECT_VAR_ROOT"
  exec 9>"$LOCK"
  flock -s 9
  if ! deepdetect_is_ready; then
    printf 'deepdetect-setup: runtime changed while waiting for its lock; retry the command\n' >&2
    exit 2
  fi
  "$VENV/bin/python" -c 'import deepdetect, torch; info = deepdetect.DeepDetect().build_info; assert info is not None' >/dev/null
  exit 0
fi

if ((!REPAIR)) && deepdetect_is_ready; then
  exit 0
fi

if ((!QUIET)); then
  printf 'deepdetect-setup: provisioning runtime under %s\n' "$STATE"
fi
mkdir -p "$DEEPDETECT_VAR_ROOT"
exec 9>"$LOCK"
if ! flock -n 9; then
  printf 'deepdetect-setup: another setup is running; waiting...\n' >&2
  flock 9
fi
if ((!REPAIR)) && deepdetect_is_ready; then
  exit 0
fi

PRESERVE_READY=0
if ((REPAIR)) && deepdetect_is_ready; then
  PRESERVE_READY=1
fi
mkdir -p "$STATE/cache/uv" "$STATE/tmp"
exec > >(tee -a "$LOG") 2>&1
touch "$MANAGED"
CURRENT_STEP=preflight
# shellcheck disable=SC2034
STATE_WRITTEN=0
WHEEL_TMP=""
cleanup_wheel_tmp() {
  if [[ -n "$WHEEL_TMP" ]]; then
    rm -f -- "$WHEEL_TMP"
  fi
}
cleanup_on_failure() {
  local rc="$1"
  cleanup_wheel_tmp
  if ((rc != 0)); then
    printf '[deepdetect] failed at %s (exit %d)\n' "${CURRENT_STEP:-unknown}" "$rc" >&2
    if ((STATE_WRITTEN == 0 && PRESERVE_READY == 0)); then
      write_state failed "${CURRENT_STEP:-unknown}" 2>/dev/null || true
    fi
  fi
}
trap 'cleanup_on_failure "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
fail() {
  printf '[deepdetect] ERROR: %s\n' "$*" >&2
  if ((PRESERVE_READY == 0)); then
    write_state failed "$CURRENT_STEP" 2>/dev/null || true
  fi
  printf '[deepdetect] log: %s\n' "$LOG" >&2
  exit 1
}

if ! command -v "$DEEPDETECT_PYTHON" >/dev/null 2>&1; then
  fail "python3.12 not found at $DEEPDETECT_PYTHON"
fi
if ! command -v "$DEEPDETECT_UV" >/dev/null 2>&1; then
  fail "uv not found at $DEEPDETECT_UV"
fi
if ! command -v curl >/dev/null 2>&1; then
  fail "curl not found on PATH"
fi
if [[ "${DEEPDETECT_SKIP_DISK_CHECK:-0}" != "1" ]]; then
  avail_kb="$(df -Pk "$DEEPDETECT_VAR_ROOT" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [[ -n "$avail_kb" ]] && ((avail_kb < 8388608)); then
    fail "need at least 8 GiB free under $DEEPDETECT_VAR_ROOT (have $((avail_kb / 1048576)) GiB); set DEEPDETECT_SKIP_DISK_CHECK=1 to override"
  fi
fi

export UV_CACHE_DIR="$STATE/cache/uv"
export UV_LINK_MODE=copy
export UV_PYTHON_DOWNLOADS=never
export UV_NO_PROGRESS=1
export TMPDIR="$STATE/tmp"

CURRENT_STEP=wheel
WHEEL="$STATE/cache/deepdetect_cpu-${DEEPDETECT_VERSION}-cp312-cp312-linux_x86_64.whl"
wheel_ok() {
  [[ -f "$1" ]] || return 1
  local got
  got="$(sha256sum "$1" 2>/dev/null | awk '{print $1}')"
  [[ "$got" == "$DEEPDETECT_WHEEL_SHA256" ]]
}
if ! wheel_ok "$WHEEL"; then
  rm -f -- "$WHEEL"
  WHEEL_TMP="$WHEEL.tmp.$$"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -o "$WHEEL_TMP" "$DEEPDETECT_WHEEL_URI" \
    || fail "failed to download $DEEPDETECT_WHEEL_URI"
  if ! wheel_ok "$WHEEL_TMP"; then
    rm -f -- "$WHEEL_TMP"
    WHEEL_TMP=""
    fail "SHA256 mismatch for deepdetect-cpu ${DEEPDETECT_VERSION}"
  fi
  mv -f -- "$WHEEL_TMP" "$WHEEL"
  WHEEL_TMP=""
fi

CURRENT_STEP=venv
rm -f -- "$READY"
PRESERVE_READY=0
rm -rf -- "$VENV"
"$DEEPDETECT_UV" venv --python "$DEEPDETECT_PYTHON" \
  --python-preference only-system "$VENV" \
  || fail "failed to create the Python 3.12 venv"

CURRENT_STEP=torch
"$DEEPDETECT_UV" pip install \
  --python "$VENV/bin/python" \
  --only-binary :all: \
  --index-url "$DEEPDETECT_TORCH_INDEX_URL" \
  "torch==$DEEPDETECT_TORCH_VERSION" \
  "torchvision==$DEEPDETECT_TORCHVISION_VERSION" \
  || fail "failed to install PyTorch CPU wheels"

CURRENT_STEP=deepdetect
"$DEEPDETECT_UV" pip install \
  --python "$VENV/bin/python" \
  --only-binary :all: \
  --extra-index-url "$DEEPDETECT_WHEEL_INDEX_URL" \
  "$WHEEL" \
  || fail "failed to install the deepdetect-cpu wheel"

CURRENT_STEP=verify
"$VENV/bin/python" -c 'import deepdetect, torch; info = deepdetect.DeepDetect().build_info; assert isinstance(info, dict) and info' >/dev/null \
  || fail "import check failed (deepdetect runtime); see $LOG"

rm -f -- "$READY"
write_state ready ""
printf '%s' "$DEEPDETECT_RUNTIME_ID" >"$READY"
rm -rf -- "$STATE/tmp"
printf 'deepdetect-setup: runtime ready at %s\n' "$STATE"
DBOOT
chmod 0755 "${DEEPDETECT_LIBEXEC}/deepdetect-bootstrap"

cat <<'DSETUP' >"${DEEPDETECT_LIBEXEC}/deepdetect-setup"
#!/usr/bin/env bash
set -euo pipefail
exec /opt/deepdetect/libexec/deepdetect-bootstrap "$@"
DSETUP
chmod 0755 "${DEEPDETECT_LIBEXEC}/deepdetect-setup"

cat <<'DCLI' >"${DEEPDETECT_LIBEXEC}/deepdetect"
#!/usr/bin/env bash
set -euo pipefail
# shellcheck disable=SC1091
source "/opt/deepdetect/libexec/deepdetect-common.sh"

case "${1:-}" in
-h | --help)
  deepdetect_usage
  exit 0
  ;;
--version)
  printf 'deepdetect %s (upstream jolibrain/deepdetect %s, official Python wheel)\n' \
    "$DEEPDETECT_VERSION" "$DEEPDETECT_VERSION"
  exit 0
  ;;
*) ;;
esac

deepdetect_ensure_runtime
exec "$DEEPDETECT_VENV/bin/deepdetect" "$@"
DCLI
chmod 0755 "${DEEPDETECT_LIBEXEC}/deepdetect"

cat <<'DSERVE' >"${DEEPDETECT_LIBEXEC}/deepdetect-serve"
#!/usr/bin/env bash
set -euo pipefail
# shellcheck disable=SC1091
source "/opt/deepdetect/libexec/deepdetect-common.sh"

case "${1:-}" in
-h | --help)
  deepdetect_usage
  exit 0
  ;;
--version)
  printf 'deepdetect-serve %s (local HTTP facade over upstream jolibrain/deepdetect %s)\n' \
    "$DEEPDETECT_VERSION" "$DEEPDETECT_VERSION"
  exit 0
  ;;
*) ;;
esac

case "${DEEPDETECT_HOST:-}" in
'' | *[!A-Za-z0-9.:-]*)
  printf 'deepdetect-serve: invalid DEEPDETECT_HOST: %s\n' "${DEEPDETECT_HOST:-}" >&2
  exit 1
  ;;
*) ;;
esac
case "${DEEPDETECT_PORT:-}" in
'' | *[!0-9]*)
  printf 'deepdetect-serve: invalid DEEPDETECT_PORT: %s\n' "${DEEPDETECT_PORT:-}" >&2
  exit 1
  ;;
*) ;;
esac
if ((DEEPDETECT_PORT < 1 || DEEPDETECT_PORT > 65535)); then
  printf 'deepdetect-serve: DEEPDETECT_PORT out of range (1-65535): %s\n' "$DEEPDETECT_PORT" >&2
  exit 1
fi

deepdetect_ensure_runtime
exec "$DEEPDETECT_VENV/bin/python" \
  "/opt/deepdetect/libexec/deepdetect-httpd.py" \
  --host "$DEEPDETECT_HOST" --port "$DEEPDETECT_PORT" "$@"
DSERVE
chmod 0755 "${DEEPDETECT_LIBEXEC}/deepdetect-serve"

cat <<'DPY' >"${DEEPDETECT_LIBEXEC}/deepdetect-httpd.py"
#!/usr/bin/env python3
"""Compact HTTP facade over the official deepdetect-cpu Python wheel."""
from __future__ import annotations

import argparse
import json
import sys
import threading
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit

import deepdetect

MAX_BODY = 256 * 1024 * 1024


def status_payload(code: int, msg: str) -> dict:
    return {"status": {"code": code, "msg": msg}}


def envelope(
    body: dict | None = None,
    head: dict | None = None,
    code: int = 200,
    msg: str = "OK",
) -> dict:
    payload: dict = {"status": {"code": code, "msg": msg}}
    if head is not None:
        payload["head"] = head
    if body is not None:
        payload["body"] = body
    return payload


class DeepDetectHandler(BaseHTTPRequestHandler):
    server_version = "deepdetect-python-httpd"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write("deepdetect-serve: %s - %s\n" % (self.address_string(), fmt % args))

    @property
    def dd(self) -> deepdetect.DeepDetect:
        return self.server.dd  # type: ignore[attr-defined]

    def send_json(self, code: int, payload: dict) -> None:
        content_length = (self.headers.get("Content-Length") or "").strip()
        unread_body = not getattr(self, "_body_read", False) and (
            self.headers.get("Transfer-Encoding") is not None
            or content_length not in ("", "0")
        )
        if unread_body:
            self.close_connection = True
        raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        if self.close_connection:
            self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(raw)

    def read_json(self) -> dict:
        if self.headers.get("Transfer-Encoding") is not None:
            raise ValueError("unsupported Transfer-Encoding; use Content-Length")
        length_header = self.headers.get("Content-Length")
        if length_header is None:
            self._body_read = True
            return {}
        try:
            length = int(length_header)
        except ValueError as error:
            raise ValueError("invalid Content-Length") from error
        if length < 0 or length > MAX_BODY:
            raise ValueError("request body too large")
        if length == 0:
            self._body_read = True
            return {}
        raw = self.rfile.read(length)
        if len(raw) != length:
            raise ValueError("incomplete request body")
        self._body_read = True
        try:
            value = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise ValueError("invalid JSON request body") from error
        if not isinstance(value, dict):
            raise ValueError("JSON request body must be an object")
        return value

    def service_name(self, path: str) -> str:
        name = unquote(path.split("/services/", 1)[1]).strip().strip("/")
        if not name or "/" in name:
            raise ValueError("missing or invalid service name")
        return name

    def route(self) -> tuple[str, dict[str, list[str]]]:
        self._body_read = False
        parsed = urlsplit(self.path)
        return parsed.path, parse_qs(parsed.query)

    def handle_error(self, error: Exception) -> None:
        if isinstance(error, deepdetect.DeepDetectError):
            payload = (
                error.response
                if isinstance(error.response, dict) and error.response
                else status_payload(error.status_code or 400, error.message)
            )
            self.send_json(error.status_code or 400, payload)
            return
        if isinstance(error, (ValueError, TypeError, KeyError)):
            self.send_json(400, status_payload(400, str(error)))
            return
        traceback.print_exc()
        self.send_json(500, status_payload(500, "internal error"))

    def do_GET(self) -> None:
        try:
            path, query = self.route()
            if path == "/health":
                self.send_json(200, envelope({"status": "ok"}))
                return
            if path == "/info":
                info = self.dd.info()
                self.send_json(200, envelope(head=info))
                return
            if path.startswith("/services/"):
                name = self.service_name(path)
                body = self.dd.service(name).info()
                self.send_json(200, envelope(body=body))
                return
            if path == "/train":
                service = (query.get("service") or [""])[0]
                job = (query.get("job") or [""])[0]
                if not service or not job:
                    raise ValueError("GET /train requires service and job query parameters")
                job_obj = deepdetect.TrainingJob(self.dd.service(service), int(job))
                body = job_obj.status()
                self.send_json(200, envelope(body=body, head={"status": body.get("status", "")}))
                return
            self.send_json(404, status_payload(404, "not found"))
        except Exception as error:
            self.handle_error(error)

    def do_PUT(self) -> None:
        try:
            path, _query = self.route()
            if not path.startswith("/services/"):
                self.send_json(404, status_payload(404, "not found"))
                return
            name = self.service_name(path)
            request = self.read_json()
            if not isinstance(request.get("model"), dict):
                raise ValueError("service creation requires a model object")
            params = request.get("parameters")
            if params is None:
                params = {}
            if not isinstance(params, dict):
                raise ValueError("parameters must be an object")
            with self.server.runtime_lock:  # type: ignore[attr-defined]
                self.dd.create_service(
                    name,
                    model=request["model"],
                    mllib=str(request.get("mllib", "torch")),
                    input_parameters=params.get("input", {}) or {},
                    mllib_parameters=params.get("mllib", {}) or {},
                    output_parameters=params.get("output", {}) or {},
                    service_type=str(request.get("type", "supervised")),
                    description=request.get("description"),
                )
            self.send_json(201, status_payload(201, "Created"))
        except Exception as error:
            self.handle_error(error)

    def do_DELETE(self) -> None:
        try:
            path, query = self.route()
            if path.startswith("/services/"):
                name = self.service_name(path)
                request = self.read_json()
                clear = request["clear"] if "clear" in request else (query.get("clear") or [None])[0]
                with self.server.runtime_lock:  # type: ignore[attr-defined]
                    self.dd.service(name).delete(clear=clear)
                self.send_json(200, status_payload(200, "OK"))
                return
            if path == "/train":
                request = self.read_json()
                service = str(request.get("service") or (query.get("service") or [""])[0])
                job = str(request.get("job") or (query.get("job") or [""])[0])
                if not service or not job:
                    raise ValueError("DELETE /train requires service and job")
                job_obj = deepdetect.TrainingJob(self.dd.service(service), int(job))
                job_obj.cancel(wait=request.get("wait", True), force=request.get("force", False))
                self.send_json(200, status_payload(200, "OK"))
                return
            self.send_json(404, status_payload(404, "not found"))
        except Exception as error:
            self.handle_error(error)

    def do_POST(self) -> None:
        try:
            path, _query = self.route()
            request = self.read_json()
            service = str(request.get("service", "")).strip().lower()
            if not service:
                raise ValueError("request requires a service")
            params = request.get("parameters")
            if params is None:
                params = {}
            if not isinstance(params, dict):
                raise ValueError("parameters must be an object")
            if path == "/predict":
                body = self.dd.service(service).predict(
                    request.get("data", []),
                    input_parameters=params.get("input", {}) or {},
                    mllib_parameters=params.get("mllib", {}) or {},
                    output_parameters=params.get("output", {}) or {},
                )
                self.send_json(200, envelope(body=body))
                return
            if path == "/train":
                result = self.dd.service(service).train(
                    request.get("data", []),
                    input_parameters=params.get("input", {}) or {},
                    mllib_parameters=params.get("mllib", {}) or {},
                    output_parameters=params.get("output", {}) or {},
                    asynchronous=bool(request.get("async", False)),
                )
                if isinstance(result, deepdetect.TrainingJob):
                    self.send_json(
                        201,
                        envelope(head={"job": result.job, "status": "running"}, code=201, msg="Created"),
                    )
                    return
                self.send_json(200, envelope(body=result))
                return
            self.send_json(404, status_payload(404, "not found"))
        except Exception as error:
            self.handle_error(error)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="deepdetect-serve")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=18144)
    args = parser.parse_args(argv)
    if not 1 <= args.port <= 65535:
        parser.error("port must be between 1 and 65535")
    if not args.host or any(ch.isspace() for ch in args.host):
        parser.error("host must be an address or hostname")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    dd = deepdetect.DeepDetect()
    server = ThreadingHTTPServer((args.host, args.port), DeepDetectHandler)
    server.daemon_threads = True
    server.dd = dd  # type: ignore[attr-defined]
    server.runtime_lock = threading.Lock()  # type: ignore[attr-defined]
    sys.stderr.write(
        "deepdetect-serve: DeepDetect Python HTTP facade listening on http://%s:%d\n"
        % (args.host, args.port)
    )
    sys.stderr.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    if main() != 0:
        raise RuntimeError("deepdetect-httpd failed")
DPY
chmod 0755 "${DEEPDETECT_LIBEXEC}/deepdetect-httpd.py"

for deepdetect_cmd in deepdetect deepdetect-serve deepdetect-setup; do
  ln -sf "${DEEPDETECT_LIBEXEC}/${deepdetect_cmd}" "/usr/local/bin/${deepdetect_cmd}"
done
unset deepdetect_cmd
msg_ok "Installed native DeepDetect runtime scripts ($(/usr/local/bin/deepdetect --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating DeepDetect state and model directories"
mkdir -p "$DEEPDETECT_VAR_DIR" "$DEEPDETECT_MODELS_DIR"
chmod 700 "$DEEPDETECT_VAR_DIR" "$DEEPDETECT_MODELS_DIR"
msg_ok "Created ${DEEPDETECT_VAR_DIR} and ${DEEPDETECT_MODELS_DIR}"

msg_info "Seeding DeepDetect service environment"
if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
  msg_info "Existing ${DEEPDETECT_ENV_FILE} preserved"
else
  (
    umask 077
    {
      printf '# deepdetect service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart deepdetect\n'
      printf 'DEEPDETECT_VAR=%s\n' "$DEEPDETECT_VAR_DIR"
      printf 'DEEPDETECT_HOST=%s\n' "$DEEPDETECT_HOST"
      printf 'DEEPDETECT_PORT=%s\n' "$DEEPDETECT_PORT"
      printf '# Convenience models directory (paths in API requests are local to the server):\n'
      printf '# DEEPDETECT_MODELS=%s\n' "$DEEPDETECT_MODELS_DIR"
    } >"$DEEPDETECT_ENV_FILE"
  )
  msg_ok "Seeded ${DEEPDETECT_ENV_FILE} (mode 0600)"
fi
chmod 600 "$DEEPDETECT_ENV_FILE"

msg_info "Provisioning the DeepDetect Python 3.12 runtime (downloads the pinned deepdetect-cpu 0.30.2 wheel + PyTorch CPU wheels; several minutes)"
if ! $STD env DEEPDETECT_VAR="$DEEPDETECT_VAR_DIR" deepdetect-setup; then
  msg_error "DeepDetect runtime setup failed (pinned wheel SHA256 verification, uv venv creation, or import check). See /opt/deepdetect/var/deepdetect/cpu/setup.log and retry deepdetect-setup."
  exit 1
fi
deepdetect_setup_status="$(DEEPDETECT_VAR="$DEEPDETECT_VAR_DIR" deepdetect-setup --status --json 2>/dev/null || true)"
if [[ "$deepdetect_setup_status" != *'"ready":true'* ]]; then
  msg_error "DeepDetect runtime status is not ready after setup: ${deepdetect_setup_status:-empty}. See /opt/deepdetect/var/deepdetect/cpu/setup.log."
  exit 1
fi
unset deepdetect_setup_status
msg_ok "Provisioned the DeepDetect runtime under ${DEEPDETECT_VAR_DIR}/cpu"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/deepdetect.service
[Unit]
Description=DeepDetect AI inference server (Python runtime HTTP facade)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${DEEPDETECT_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/deepdetect-serve
WorkingDirectory=${DEEPDETECT_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q deepdetect
systemctl restart deepdetect
msg_ok "Created Service"

msg_info "Waiting for DeepDetect health probe"
if ! deepdetect_wait_for_health; then
  msg_error "DeepDetect did not pass the /info probe within 180 seconds on $(deepdetect_env_host):$(deepdetect_env_port). Check: journalctl -u deepdetect"
  exit 1
fi
msg_ok "DeepDetect health probe passed"

case "$(deepdetect_env_host)" in
127.*)
  msg_info "Note: the server binds loopback ($(deepdetect_env_host):$(deepdetect_env_port)) in plain HTTP and has no authentication of its own. Front it with your own TLS reverse proxy for LAN or public use; do not expose the plain-HTTP port raw to the internet."
  ;;
*)
  msg_info "Warning: the server binds $(deepdetect_env_host):$(deepdetect_env_port) in plain HTTP with no authentication of its own (no TLS listener is configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: this package wraps the official deepdetect-cpu 0.30.2 Python wheel (embedded runtime + upstream deepdetect CLI) and serves a loopback HTTP facade over it (/info, /services, /predict, /train, /health). Upstream's C++ dede REST server is Docker-only and is not packaged; Swagger UI, service_start_list, the full dede error catalogue, GPU/CUDA/TensorRT and built-in auth/TLS are not available here. Use the upstream Docker image for those."
msg_info "Note: models, weights and datasets are not bundled. Store them under ${DEEPDETECT_MODELS_DIR} (or any path readable by the service) and pass those local paths in API requests; there is no database. Keep backups of that tree and of ${DEEPDETECT_VAR_DIR} (the venv is rebuildable with deepdetect-setup --repair). Status: deepdetect-setup --status; logs: journalctl -u deepdetect and ${DEEPDETECT_VAR_DIR}/cpu/setup.log."
msg_info "Note: configuration lives in ${DEEPDETECT_ENV_FILE} (mode 0600): DEEPDETECT_HOST, DEEPDETECT_PORT and DEEPDETECT_VAR. Apply edits with systemctl restart deepdetect. Updates via /usr/bin/update upgrade OS packages, refresh the runtime via deepdetect-setup --repair with backup/rollback, restart the service, and gate on the /info probe."

motd_ssh
customize
cleanup_lxc

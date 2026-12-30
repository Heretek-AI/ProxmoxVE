#!/usr/bin/env bash
# Copyright (c) 2026 Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
#
# Prove one app on a disposable Proxmox VE host: install, reboot, update, and
# confirm data and settings survive. Run as root on Proxmox, from the repo root.
#
# Usage: tests/bench.sh APP [COMMIT]

set -Eeuo pipefail

APP="${1:-}"
COMMIT="${2:-}"

WORK=""
SERVER_PID=""
CTID=""
APP_SERVICE=""
SUCCESS=0
LOG_INSTALL=""
LOG_UPDATE=""
HOST_CA_FILE=""
CA_INSTALLED=0

usage() {
  echo "Usage: tests/bench.sh APP [COMMIT]" >&2
}

if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage
  exit 2
fi

if [[ ! "$APP" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
  echo "BENCH FAIL: invalid app slug '$APP'" >&2
  exit 2
fi

stop_server() {
  if [[ -n "$SERVER_PID" ]]; then
    kill "$SERVER_PID" >/dev/null 2>&1 || true
    wait "$SERVER_PID" >/dev/null 2>&1 || true
    SERVER_PID=""
  fi
}

remove_host_ca() {
  if [[ "$CA_INSTALLED" -eq 1 && -n "$HOST_CA_FILE" ]]; then
    rm -f "$HOST_CA_FILE"
    update-ca-certificates >/dev/null 2>&1 || true
    CA_INSTALLED=0
  fi
}

diagnose() {
  set +e
  echo "--- bench diagnostics for $APP ---" >&2
  if [[ -n "$WORK" && -d "$WORK" ]]; then
    echo "logs: $WORK" >&2
    for log in "$LOG_INSTALL" "$LOG_UPDATE"; do
      if [[ -n "$log" && -s "$log" ]]; then
        echo "--- $(basename "$log") (last 100 lines) ---" >&2
        tail -n 100 "$log" >&2
      fi
    done
    if [[ -s "$WORK/server.log" ]]; then
      echo "--- fixture server (last 20 lines) ---" >&2
      tail -n 20 "$WORK/server.log" >&2
    fi
  fi
  if [[ -n "$CTID" ]] && pct status "$CTID" >/dev/null 2>&1; then
    echo "--- container $CTID ---" >&2
    pct status "$CTID" >&2 || true
    if [[ -n "$APP_SERVICE" ]]; then
      pct exec "$CTID" -- systemctl status "$APP_SERVICE" --no-pager -l >&2 || true
      pct exec "$CTID" -- journalctl -u "$APP_SERVICE" -n 40 --no-pager >&2 || true
    fi
  fi
  echo "--- end diagnostics ---" >&2
}

die() {
  set +e
  echo "BENCH FAIL $APP: $*" >&2
  diagnose
  exit 1
}

on_error() {
  local line="$1"
  local rc="$2"
  set +e
  echo "BENCH FAIL $APP: command failed at line $line (exit $rc)" >&2
  diagnose
  exit "$rc"
}

cleanup() {
  local rc=$?
  trap - EXIT
  set +e
  stop_server
  remove_host_ca
  if [[ "$SUCCESS" -eq 1 && -n "$CTID" ]]; then
    pct stop "$CTID" >/dev/null 2>&1 || true
    pct destroy "$CTID" >/dev/null 2>&1 || true
  fi
  exit "$rc"
}

trap cleanup EXIT
trap 'on_error "$LINENO" "$?"' ERR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if ! command -v pveversion >/dev/null 2>&1 || ! command -v pct >/dev/null 2>&1; then
  die "this script must run as root on Proxmox VE"
fi
if [[ "$(id -u)" != "0" ]]; then
  die "this script must run as root"
fi

for tool in curl jq python3 openssl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt-get update failed"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$tool" || die "could not install $tool"
  fi
done
if ! command -v update-ca-certificates >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt-get update failed"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates || die "could not install ca-certificates"
fi

if [[ -z "$COMMIT" ]]; then
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    COMMIT="$(git rev-parse HEAD)"
  else
    die "COMMIT is required when running outside a git checkout"
  fi
fi
if [[ ! "$COMMIT" =~ ^[0-9a-f]{7,40}$ ]]; then
  die "invalid commit '$COMMIT'"
fi

REQUIRED_FILES=(
  "ct/$APP.sh"
  "ct/headers/$APP"
  "install/$APP-install.sh"
  "frontend/public/json/$APP.json"
)
for file in "${REQUIRED_FILES[@]}"; do
  [[ -f "$file" ]] || die "missing $file"
done

WORK="$(mktemp -d "/root/bench-${APP}.XXXXXX")"
LOG_INSTALL="$WORK/install.log"
LOG_UPDATE="$WORK/update.log"

JSON_FILE="frontend/public/json/$APP.json"
APP_NAME="$(jq -er '.name | select(type == "string" and length > 0)' "$JSON_FILE")" || die "missing name in $JSON_FILE"
APP_PROTOCOL="$(jq -r '.bench.protocol // "http"' "$JSON_FILE")" || die "invalid $JSON_FILE"
case "$APP_PROTOCOL" in
http | https | tcp | udp | dns) ;;
*) die "unsupported bench.protocol '$APP_PROTOCOL'" ;;
esac

PORT="$(jq -r '.interface_port // empty | tostring' "$JSON_FILE")" || die "could not read interface_port"
if [[ ! "$PORT" =~ ^[0-9]+$ ]] || ((PORT < 1 || PORT > 65535)); then
  die "invalid interface_port '$PORT'"
fi

PROBE_PATH="$(jq -r '.bench.path // "/"' "$JSON_FILE")" || die "could not read bench.path"
if [[ "$PROBE_PATH" != /* || "$PROBE_PATH" == *$'\n'* || "$PROBE_PATH" == *$'\r'* ]]; then
  die "bench.path must start with / and be one line"
fi

EXPECT="$(jq -r '.bench.expect // .name' "$JSON_FILE")" || die "could not read bench.expect"
if [[ -z "$EXPECT" ]]; then
  die "bench.expect is empty"
fi

APP_SERVICE="$(jq -r --arg fallback "$APP" '.bench.service // $fallback' "$JSON_FILE")" || die "could not read bench.service"
if [[ ! "$APP_SERVICE" =~ ^[A-Za-z0-9_.@-]+$ ]]; then
  die "invalid bench.service '$APP_SERVICE'"
fi

DATA_DIR="$(jq -r '.bench.data_dir // empty' "$JSON_FILE")" || die "could not read bench.data_dir"
if [[ -z "$DATA_DIR" ]]; then
  DATA_DIR="$(jq -r '
    if (.config_path | type) == "array" then (.config_path[0] // "")
    elif (.config_path | type) == "string" then (.config_path | split(",")[0] // "")
    else "" end | gsub("^\\s+|\\s+$"; "")
  ' "$JSON_FILE")" || die "could not derive data_dir from config_path"
fi
if [[ "$DATA_DIR" != /* || "$DATA_DIR" == "/" || "$DATA_DIR" == *$'\n'* || "$DATA_DIR" == *$'\r'* ]]; then
  die "invalid bench.data_dir '$DATA_DIR'"
fi
while [[ "$DATA_DIR" == */ && "$DATA_DIR" != "/" ]]; do DATA_DIR="${DATA_DIR%/}"; done

SETTINGS_PATH="$(jq -r '.bench.settings // empty' "$JSON_FILE")" || die "could not read bench.settings"
if [[ -n "$SETTINGS_PATH" ]]; then
  if [[ "$SETTINGS_PATH" != /* || "$SETTINGS_PATH" == "/" || "$SETTINGS_PATH" == *$'\n'* || "$SETTINGS_PATH" == *$'\r'* ]]; then
    die "invalid bench.settings '$SETTINGS_PATH'"
  fi
  while [[ "$SETTINGS_PATH" == */ && "$SETTINGS_PATH" != "/" ]]; do SETTINGS_PATH="${SETTINGS_PATH%/}"; done
fi

VERSION_STAMP_INPUT="$(jq -r '.bench.version_stamp // empty' "$JSON_FILE")" || die "could not read bench.version_stamp"
if [[ -z "$VERSION_STAMP_INPUT" ]]; then
  VERSION_STAMP_INPUT="$APP"
fi
VERSION_STAMP="${VERSION_STAMP_INPUT,,}"
VERSION_STAMP="${VERSION_STAMP// /}"
if [[ ! "$VERSION_STAMP" =~ ^[a-z0-9_()+@.-]+$ || "$VERSION_STAMP" == "." || "$VERSION_STAMP" == ".." ]]; then
  die "invalid bench.version_stamp '$VERSION_STAMP_INPUT'"
fi
VERSION_FILE="/root/.${VERSION_STAMP}"

DNS_QUERY="$(jq -r '.bench.dns_query // empty' "$JSON_FILE")" || die "could not read bench.dns_query"
if [[ "$APP_PROTOCOL" == "dns" ]]; then
  if [[ ! "$DNS_QUERY" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    die "bench.dns_query is required for dns probes"
  fi
  if ! command -v dig >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt-get update failed"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq dnsutils || die "could not install dnsutils"
  fi
fi

list_contains() {
  local wanted="$1"
  shift
  local item
  for item in "$@"; do
    [[ "$item" == "$wanted" ]] && return 0
  done
  return 1
}

pick_storage() {
  local label="$1"
  local override="$2"
  local content="$3"
  shift 3
  local -a active=()
  mapfile -t active < <(pvesm status -content "$content" 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1}')
  ((${#active[@]} > 0)) || die "no active storage for $label ($content)"
  if [[ -n "$override" ]]; then
    list_contains "$override" "${active[@]}" || die "storage '$override' is not active for $label"
    printf '%s\n' "$override"
    return 0
  fi
  local preferred
  for preferred in "$@"; do
    if list_contains "$preferred" "${active[@]}"; then
      printf '%s\n' "$preferred"
      return 0
    fi
  done
  printf '%s\n' "${active[0]}"
}

ROOT_STORAGE="$(pick_storage "container rootfs" "${BENCH_ROOT_STORAGE:-}" rootdir local-lvm local)"
TEMPLATE_STORAGE="$(pick_storage "container templates" "${BENCH_TEMPLATE_STORAGE:-}" vztmpl local)"

ensure_storage_config() {
  [[ -r /etc/pve/storage.cfg ]] && return 0
  mountpoint -q /etc/pve 2>/dev/null || die "/etc/pve is not mounted and storage.cfg is missing"
  echo "Storage API is available but /etc/pve/storage.cfg is missing; writing a minimal runner config..." >&2
  local staging="$WORK/storage.cfg" id info type path content
  local -a storage_ids=()
  mapfile -t storage_ids < <(printf '%s\n' "$ROOT_STORAGE" "$TEMPLATE_STORAGE" | awk '!seen[$0]++')
  : >"$staging"
  for id in "${storage_ids[@]}"; do
    info="$(pvesh get "/storage/$id" --output-format json 2>/dev/null)" || die "could not read storage '$id' from the API"
    type="$(jq -r '.type // empty' <<<"$info")"
    path="$(jq -r '.path // empty' <<<"$info")"
    content="$(jq -r '.content // empty' <<<"$info")"
    [[ "$type" == "dir" ]] || die "cannot synthesize storage.cfg for non-directory storage '$id' ($type)"
    [[ -n "$path" && -n "$content" ]] || die "storage '$id' API record lacks path or content"
    {
      printf 'dir: %s\n' "$id"
      printf '\tpath %s\n' "$path"
      printf '\tcontent %s\n' "$content"
      printf '\tprune-backups keep-all=1\n'
    } >>"$staging"
  done
  cat "$staging" >/etc/pve/storage.cfg || die "could not write /etc/pve/storage.cfg"
  [[ -r /etc/pve/storage.cfg ]] || die "/etc/pve/storage.cfg is still unreadable"
}
ensure_storage_config

BRG="${BENCH_BRIDGE:-vmbr0}"
ip link show "$BRG" >/dev/null 2>&1 || die "bridge '$BRG' does not exist"
BRG_IP="$(ip -4 -o addr show dev "$BRG" scope global | awk '{split($4, a, "/"); print a[1]; exit}')"
[[ "$BRG_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "no IPv4 address on bridge '$BRG'"

CTID="$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]')"
[[ "$CTID" =~ ^[0-9]+$ ]] || die "could not get next container ID"
if pct status "$CTID" >/dev/null 2>&1; then
  die "container ID $CTID already exists"
fi

CORE_REF="${BENCH_CORE_REF:-450bcc04c112af7f0a5d24a0c44726f88659386d}"
if [[ -n "${COMMUNITY_SCRIPTS_CORE_DIR:-}" ]]; then
  CORE_DIR="$(cd "$COMMUNITY_SCRIPTS_CORE_DIR" 2>/dev/null && pwd)" || die "COMMUNITY_SCRIPTS_CORE_DIR does not exist"
else
  [[ "$CORE_REF" =~ ^[0-9a-f]{40}$ ]] || die "invalid core commit '$CORE_REF'"
  CORE_DIR="$WORK/core"
  mkdir -p "$CORE_DIR"
  echo "Fetching community-scripts/core ${CORE_REF:0:12}..."
  curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 \
    -o "$WORK/core.tar.gz" "https://github.com/community-scripts/core/archive/${CORE_REF}.tar.gz" ||
    die "could not download core @ $CORE_REF"
  tar -xzf "$WORK/core.tar.gz" --strip-components=1 -C "$CORE_DIR" || die "could not unpack core"
fi
[[ -f "$CORE_DIR/core/build.func" ]] || die "core checkout has no core/build.func"
if [[ "$CORE_DIR" == "$WORK/core" && -s "$REPO_ROOT/ct/headers/$APP" ]]; then
  mkdir -p "$CORE_DIR/headers/ct"
  cp "$REPO_ROOT/ct/headers/$APP" "$CORE_DIR/headers/ct/$APP"
fi

STAGE="$WORK/www"
mkdir -p "$STAGE"
ln -s "$REPO_ROOT/ct" "$STAGE/ct"
ln -s "$REPO_ROOT/install" "$STAGE/install"
ln -s "$CORE_DIR" "$STAGE/__core"

TLS_DIR="$WORK/tls"
mkdir -p "$TLS_DIR"
HOST_CA_FILE="/usr/local/share/ca-certificates/heretek-bench-${APP}-$$.crt"

openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
  -subj "/CN=Heretek Bench Fixture CA" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" >/dev/null 2>&1 ||
  die "could not create fixture CA"
openssl req -newkey rsa:2048 -nodes -subj "/CN=$BRG_IP" \
  -keyout "$TLS_DIR/server.key" -out "$TLS_DIR/server.csr" >/dev/null 2>&1 ||
  die "could not create fixture server key"
cat >"$TLS_DIR/server.ext" <<EOF
subjectAltName=IP:$BRG_IP
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
openssl x509 -req -in "$TLS_DIR/server.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" \
  -CAcreateserial -days 2 -out "$TLS_DIR/server.crt" -extfile "$TLS_DIR/server.ext" >/dev/null 2>&1 ||
  die "could not sign fixture server certificate"

cp "$TLS_DIR/ca.crt" "$HOST_CA_FILE"
chmod 644 "$HOST_CA_FILE"
CA_INSTALLED=1
update-ca-certificates >/dev/null 2>&1 || die "could not trust fixture CA on host"

python3 - "$BRG_IP" "$STAGE" "$WORK/server.port" "$TLS_DIR/server.crt" "$TLS_DIR/server.key" >"$WORK/server.log" 2>&1 <<'PY' &
import functools
import http.server
import os
import ssl
import sys

host, root, port_file, cert_file, key_file = sys.argv[1:6]


class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *args):
        super().log_message(fmt, *args)


handler = functools.partial(Handler, directory=root)


class Server(http.server.ThreadingHTTPServer):
    allow_reuse_address = True


server = Server((host, 0), handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(certfile=cert_file, keyfile=key_file)
server.socket = context.wrap_socket(server.socket, server_side=True)
tmp = port_file + ".tmp"
with open(tmp, "w", encoding="ascii") as handle:
    handle.write(str(server.server_port))
os.replace(tmp, port_file)
server.serve_forever()
PY
SERVER_PID=$!

for _ in $(seq 1 100); do
  [[ -s "$WORK/server.port" ]] && break
  sleep 0.1
done
[[ -s "$WORK/server.port" ]] || die "fixture HTTPS server did not start"
FIXTURE_PORT="$(cat "$WORK/server.port")"
[[ "$FIXTURE_PORT" =~ ^[0-9]+$ ]] || die "invalid fixture server port"
FIXTURE_BASE="https://${BRG_IP}:${FIXTURE_PORT}"
curl -fsS --cacert "$TLS_DIR/ca.crt" --max-time 5 "$FIXTURE_BASE/ct/$APP.sh" -o /dev/null ||
  die "fixture server is not serving the checkout"

COMMUNITY_SCRIPTS_URL="$FIXTURE_BASE"
COMMUNITY_SCRIPTS_CORE_URL="$FIXTURE_BASE/__core"
COMMUNITY_SCRIPTS_WEBSITE_URL="http://127.0.0.1:9"
export COMMUNITY_SCRIPTS_URL COMMUNITY_SCRIPTS_CORE_URL COMMUNITY_SCRIPTS_WEBSITE_URL

echo "Installing $APP in container $CTID (rootfs $ROOT_STORAGE, templates $TEMPLATE_STORAGE)..."
set +e
timeout 1800 env \
  TERM=xterm mode=default MODE=default PHS_SILENT=1 var_unattended=yes \
  var_timezone=UTC var_ctid="$CTID" var_brg="$BRG" var_net=dhcp \
  var_container_storage="$ROOT_STORAGE" var_template_storage="$TEMPLATE_STORAGE" \
  var_inherit_host_ca=yes \
  "COMMUNITY_SCRIPTS_CORE_DIR=$CORE_DIR" "COMMUNITY_SCRIPTS_ROOT=$REPO_ROOT" \
  "COMMUNITY_SCRIPTS_URL=$FIXTURE_BASE" "COMMUNITY_SCRIPTS_CORE_URL=$FIXTURE_BASE/__core" \
  "COMMUNITY_SCRIPTS_WEBSITE_URL=$COMMUNITY_SCRIPTS_WEBSITE_URL" \
  bash "ct/$APP.sh" </dev/null >"$LOG_INSTALL" 2>&1
install_rc=$?
set -e
if ((install_rc != 0)); then
  die "install failed with exit $install_rc"
fi
remove_host_ca

CT_IP=""
wait_for_ip() {
  local attempt ip
  for attempt in $(seq 1 60); do
    ip="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      CT_IP="$ip"
      return 0
    fi
    sleep 2
  done
  return 1
}

check_service() {
  local attempt restarts
  for attempt in $(seq 1 60); do
    if pct exec "$CTID" -- systemctl is-active --quiet "$APP_SERVICE" >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done
  pct exec "$CTID" -- systemctl is-active --quiet "$APP_SERVICE" >/dev/null 2>&1 ||
    die "service $APP_SERVICE is not active"
  restarts="$(pct exec "$CTID" -- systemctl show -p NRestarts --value "$APP_SERVICE" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ "$restarts" == "0" ]] || die "service $APP_SERVICE has NRestarts='$restarts' (expected 0)"
}

check_no_docker() {
  if pct exec "$CTID" -- sh -c 'command -v docker >/dev/null 2>&1 || command -v podman >/dev/null 2>&1'; then
    die "container runtime found in container"
  fi
}

probe_once() {
  case "$APP_PROTOCOL" in
  http | https)
    local scheme="http"
    local -a options=(-sS -L --max-redirs 5 --max-time 15 -o "$WORK/probe.body" -w '%{http_code}')
    if [[ "$APP_PROTOCOL" == "https" ]]; then
      scheme="https"
      options=(-k "${options[@]}")
    fi
    local code
    code="$(curl "${options[@]}" "${scheme}://${CT_IP}:${PORT}${PROBE_PATH}" 2>/dev/null)" || return 1
    [[ "$code" =~ ^[23][0-9][0-9]$ ]] || return 1
    grep -Fq -- "$EXPECT" "$WORK/probe.body"
    ;;
  tcp)
    timeout 5 bash -c "exec 3<>/dev/tcp/${CT_IP}/${PORT}" >/dev/null 2>&1
    ;;
  udp)
    python3 - "$CT_IP" "$PORT" "$EXPECT" >/dev/null 2>&1 <<'PY'
import socket
import sys

host, port, expected = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode()
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(5)
sock.connect((host, port))
sock.send(b"\n")
try:
    reply = sock.recv(65535)
except (ConnectionRefusedError, socket.timeout):
    sys.exit(1)
sys.exit(0 if expected in reply else 1)
PY
    ;;
  dns)
    local answer
    answer="$(dig +time=2 +tries=1 +short "@$CT_IP" -p "$PORT" "$DNS_QUERY" A 2>/dev/null)" || return 1
    [[ -n "$answer" ]] || return 1
    grep -Fq -- "$EXPECT" <<<"$answer"
    ;;
  *)
    return 1
    ;;
  esac
}

probe() {
  local attempt
  for attempt in $(seq 1 60); do
    if probe_once; then
      return 0
    fi
    sleep 2
  done
  return 1
}

init_start_time() {
  pct exec "$CTID" -- awk '{print $22}' /proc/1/stat 2>/dev/null | tr -d '[:space:]' || true
}

wait_for_ip || die "container $CTID did not get an IPv4 address"
check_service
probe || die "$APP_PROTOCOL probe failed for ${CT_IP}:${PORT}${PROBE_PATH}"
check_no_docker
echo "Install checks passed."

BEFORE_BOOT="$(init_start_time)"
[[ -n "$BEFORE_BOOT" ]] || die "could not read container init start time"
pct reboot "$CTID" || die "pct reboot failed"
rebooted=0
for _ in $(seq 1 60); do
  AFTER_BOOT="$(init_start_time)"
  if [[ -n "$AFTER_BOOT" && "$AFTER_BOOT" != "$BEFORE_BOOT" ]]; then
    rebooted=1
    break
  fi
  sleep 2
done
((rebooted == 1)) || die "container did not reboot"
wait_for_ip || die "container did not get an IPv4 address after reboot"
check_service
probe || die "$APP_PROTOCOL probe failed after reboot"
check_no_docker
echo "Reboot checks passed."

pct exec "$CTID" -- test -d "$DATA_DIR" 2>/dev/null || die "data directory $DATA_DIR does not exist"
MARKER_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
pct exec "$CTID" -- sh -c 'printf "%s\n" "$1" > "$2/.bench-marker"' sh "$MARKER_TOKEN" "$DATA_DIR" ||
  die "could not write marker in $DATA_DIR"

hash_settings() {
  local listing
  listing="$(pct exec "$CTID" -- sh -c '
    path="$1"
    if [ -L "$path" ]; then
      echo "settings path is a symlink: $path" >&2
      exit 2
    fi
    if [ -d "$path" ]; then
      odd="$(find "$path" ! -type f ! -type d -print -quit)"
      if [ -n "$odd" ]; then
        echo "unsupported entry under settings path: $odd" >&2
        exit 2
      fi
      cd "$path" || exit 1
      find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
    elif [ -f "$path" ]; then
      sha256sum "$path"
    else
      echo "settings path is not a regular file or directory: $path" >&2
      exit 2
    fi
  ' sh "$SETTINGS_PATH")" || return 1
  printf '%s\n' "$listing" | sha256sum | awk '{print $1}'
}

SETTINGS_BEFORE=""
if [[ -n "$SETTINGS_PATH" ]]; then
  pct exec "$CTID" -- test -e "$SETTINGS_PATH" 2>/dev/null || die "settings path $SETTINGS_PATH does not exist"
  SETTINGS_BEFORE="$(hash_settings)" || die "could not hash settings path $SETTINGS_PATH (symlinks and special files are not supported)"
  [[ "$SETTINGS_BEFORE" =~ ^[0-9a-f]{64}$ ]] || die "could not hash settings path $SETTINGS_PATH"
fi

pct exec "$CTID" -- sh -c 'test -s "$1"' sh "$VERSION_FILE" 2>/dev/null ||
  die "version file $VERSION_FILE is missing after install"
pct exec "$CTID" -- sh -c 'printf "0.0.0\n" > "$1"' sh "$VERSION_FILE" ||
  die "could not set $VERSION_FILE to 0.0.0"

echo "Running the real update path..."
set +e
timeout 1800 pct exec "$CTID" -- env PHS_SILENT=1 var_unattended=yes TERM=xterm /usr/bin/update \
  </dev/null >"$LOG_UPDATE" 2>&1
update_rc=$?
set -e
if ((update_rc != 0)); then
  die "update failed with exit $update_rc"
fi

NEW_VERSION="$(pct exec "$CTID" -- cat "$VERSION_FILE" 2>/dev/null | tr -d '[:space:]' || true)"
[[ -n "$NEW_VERSION" && "$NEW_VERSION" != "0.0.0" ]] ||
  die "recorded version in $VERSION_FILE did not change from 0.0.0 (found '$NEW_VERSION')"

check_service
probe || die "$APP_PROTOCOL probe failed after update"

ACTUAL_MARKER="$(pct exec "$CTID" -- cat "$DATA_DIR/.bench-marker" 2>/dev/null || true)"
ACTUAL_MARKER="${ACTUAL_MARKER//$'\r'/}"
ACTUAL_MARKER="${ACTUAL_MARKER//$'\n'/}"
[[ "$ACTUAL_MARKER" == "$MARKER_TOKEN" ]] || die "data marker changed or disappeared during update"

if [[ -n "$SETTINGS_PATH" ]]; then
  SETTINGS_AFTER="$(hash_settings)" || die "could not hash settings path $SETTINGS_PATH after update"
  [[ "$SETTINGS_AFTER" == "$SETTINGS_BEFORE" ]] || die "settings at $SETTINGS_PATH changed during update"
fi

check_no_docker
echo "Update checks passed (version $NEW_VERSION)."

stop_server
pct stop "$CTID" >/dev/null 2>&1 || true
pct destroy "$CTID" >/dev/null 2>&1 || die "could not destroy container $CTID"
CTID=""
SUCCESS=1
rm -rf "$WORK"
printf 'BENCH PASS %s %s\n' "$APP" "$COMMIT"

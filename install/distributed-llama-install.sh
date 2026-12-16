#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/b4rtaz/distributed-llama

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Distributed Llama settings. All values can be preset for unattended installs.
#   DLLAMA_VERSION    Tap package version (default: 0.17.1, the version pinned
#                     by homebrew-tap pkg/packages.json and its formula)
#   DLLAMA_HOST       Listen address written to the env file as DLLAMA_HOST
#                     (default: var_distributed_llama_host from the ct
#                     script, else 127.0.0.1, the tap formula service bind).
#                     Set 0.0.0.0 or a LAN address only behind a TLS reverse
#                     proxy or on a trusted cluster network: dllama-api speaks
#                     plain HTTP with no authentication.
#   DLLAMA_PORT       Listen port (default: var_distributed_llama_port from
#                     the ct script, else 18135, the tap registry port;
#                     upstream's dllama-api default is 9990)
#   TAP_ARCH          Tap package arch (default: linux-x86_64, the only arch
#                     the standalone pipeline publishes for this package)
#   TAP_RELEASE_BASE  Tap release base override (default: the per-package
#                     distributed-llama-latest rolling release)
# The tap package is the native dllama CLI/worker plus the dllama-api
# OpenAI-compatible server and a self-locating launcher. No model weights are
# bundled in the package: the installer downloads upstream's small default
# qwen3_0.6b_q40 Q40 model and tokenizer (~0.9 GB + ~2 MB) into the stable
# /opt/distributed-llama/var/distributed-llama/models tree from a pinned
# Hugging Face commit so the service probe can pass (upstream publishes no
# checksums for its models). The mode-0600 env file at
# /opt/distributed-llama/distributed-llama.env is seeded once from the
# packaged sample, never regenerated over operator edits, and holds host/port
# plus model paths; the app needs no generated secrets.
DLLAMA_VERSION="${DLLAMA_VERSION:-0.17.1}"
DLLAMA_HOST="${DLLAMA_HOST:-${var_distributed_llama_host:-127.0.0.1}}"
DLLAMA_PORT="${DLLAMA_PORT:-${var_distributed_llama_port:-18135}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
DLLAMA_ENV_FILE="/opt/distributed-llama/distributed-llama.env"
DLLAMA_SAMPLE_ENV="/opt/distributed-llama/current/share/distributed-llama/distributed-llama.env.example"
DLLAMA_VAR_DIR="/opt/distributed-llama/var/distributed-llama"
DLLAMA_MODELS_DIR="${DLLAMA_VAR_DIR}/models/qwen3_0.6b_q40"
DLLAMA_MODEL_FILE="${DLLAMA_MODELS_DIR}/dllama_model_qwen3_0.6b_q40.m"
DLLAMA_TOKENIZER_FILE="${DLLAMA_MODELS_DIR}/dllama_tokenizer_qwen3_0.6b_q40.t"
DLLAMA_HF_COMMIT="bb0720ff3930f04b06f825c3361800a940493bc3"
DLLAMA_MODEL_URL="https://huggingface.co/b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama/resolve/${DLLAMA_HF_COMMIT}/dllama_model_qwen3_0.6b_q40.m?download=true"
DLLAMA_TOKENIZER_URL="https://huggingface.co/b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama/resolve/${DLLAMA_HF_COMMIT}/dllama_tokenizer_qwen3_0.6b.t?download=true"

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace, IPv6
# literals other than ::1) never reaches the env file.
dllama_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost | ::1)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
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

dllama_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  ((10#$port >= 1 && 10#$port <= 65535))
}

if ! dllama_port_valid "$DLLAMA_PORT"; then
  msg_error "Invalid DLLAMA_PORT value: $DLLAMA_PORT (expected 1-65535)"
  exit 1
fi
if ! dllama_host_valid "$DLLAMA_HOST"; then
  msg_error "Invalid DLLAMA_HOST value: $DLLAMA_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, ::1, localhost, or a LAN IPv4 address)"
  exit 1
fi
if [[ "$DLLAMA_VERSION" == "latest" || ! "$DLLAMA_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$DLLAMA_VERSION" == *".."* ]]; then
  msg_error "Invalid DLLAMA_VERSION value: $DLLAMA_VERSION (expected an exact version such as 0.17.1)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets/values
# to the terminal. Callers pass only the fixed DLLAMA_HOST/DLLAMA_PORT keys.
dllama_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DLLAMA_ENV_FILE" 2>/dev/null | tail -n 1
}

dllama_config_host() {
  local host=""
  if [[ -s "$DLLAMA_ENV_FILE" ]]; then
    host="$(dllama_env_value DLLAMA_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

dllama_config_port() {
  local port=""
  if [[ -s "$DLLAMA_ENV_FILE" ]]; then
    port="$(dllama_env_value DLLAMA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18135"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18135"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
dllama_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream OpenAI-compatible models route. In
# upstream v0.17.1 GET /v1/models answers HTTP 200 with JSON
# {"data":[...],"object":"list"} once the model is loaded. dllama-api has no
# separate health/auth route and no TLS listener, so the probe checks status
# 200 plus the list shape and is bounded by --connect-timeout/--max-time.
dllama_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"object"'* && "$body" == *'"list"'* && "$body" == *'"data"'* ]]
}

dllama_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(dllama_probe_host "$(dllama_config_host)")"
  port="$(dllama_config_port)"
  probe_url="http://${probe_host}:${port}/v1/models"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if dllama_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Download one operator-independent model/tokenizer file over HTTPS with
# protocol restrictions, preserving an existing non-empty file. Writes to a
# .part temp path first so a failed/truncated transfer never replaces a file;
# no checksum is published upstream, so visible size/provenance guidance is in
# the notes and the pinned Hugging Face commit fixes the file revision.
dllama_fetch_file() {
  local url="$1" dest="$2" tmp
  if [[ -s "$dest" ]]; then
    msg_info "Preserving existing $(basename -- "$dest")"
    return 0
  fi
  mkdir -p "$(dirname -- "$dest")"
  tmp="${dest}.part.$$"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 30 -o "$tmp" "$url"; then
    rm -f -- "$tmp"
    return 1
  fi
  if [[ ! -s "$tmp" ]]; then
    rm -f -- "$tmp"
    return 1
  fi
  mv -f -- "$tmp" "$dest"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libstdc++6 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (distributed-llama-latest / distributed-llama-<version>, never the
# repository-wide latest), so point tap-pkg at the per-package tag unless the
# operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until
# the distributed-llama standalone artifact is published this fails closed
# and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/distributed-llama-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Distributed Llama from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest" resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest
# ({"schema_version":1,"package":...,"latest":...,
# "releases":{"0.17.1":{"linux-x86_64":{...}}}}), so resolving "latest" finds
# no entry and fails closed. Keep the pin in step with homebrew-tap
# pkg/packages.json.
if ! tap_pkg_install distributed-llama "$DLLAMA_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of distributed-llama failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=distributed-llama); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/distributed-llama/current/bin/distributed-llama || ! -x /opt/distributed-llama/current/bin/dllama || ! -x /opt/distributed-llama/current/bin/dllama-api ]]; then
  msg_error "Tap package activated but bin/distributed-llama, bin/dllama or bin/dllama-api is missing or not executable."
  exit 1
fi
if grep -q '/home/linuxbrew' "$(readlink -f /opt/distributed-llama/current/bin/distributed-llama)"; then
  msg_error "Distributed Llama launcher still references the Homebrew prefix; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
  exit 1
fi
ln -sf /opt/distributed-llama/current/bin/distributed-llama /usr/local/bin/distributed-llama
ln -sf /opt/distributed-llama/current/bin/dllama /usr/local/bin/dllama
ln -sf /opt/distributed-llama/current/bin/dllama-api /usr/local/bin/dllama-api
msg_ok "Installed Distributed Llama from the tap ($(distributed-llama --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding Distributed Llama service environment"
if [[ -s "$DLLAMA_ENV_FILE" ]]; then
  msg_info "Existing ${DLLAMA_ENV_FILE} preserved; not overwritten"
else
  if [[ ! -s "$DLLAMA_SAMPLE_ENV" ]]; then
    msg_error "Packaged env sample not found at ${DLLAMA_SAMPLE_ENV}; the tap package is incomplete."
    exit 1
  fi
  mkdir -p /opt/distributed-llama
  (
    umask 077
    cp "$DLLAMA_SAMPLE_ENV" "$DLLAMA_ENV_FILE"
    sed -i \
      -e "s|^DLLAMA_HOST=.*|DLLAMA_HOST=${DLLAMA_HOST}|" \
      -e "s|^DLLAMA_PORT=.*|DLLAMA_PORT=${DLLAMA_PORT}|" \
      "$DLLAMA_ENV_FILE"
  )
  msg_ok "Seeded ${DLLAMA_ENV_FILE} from the packaged sample with validated host/port"
fi
chmod 600 "$DLLAMA_ENV_FILE"

msg_info "Downloading default qwen3_0.6b_q40 model and tokenizer (about 0.9 GB)"
if ! dllama_fetch_file "$DLLAMA_MODEL_URL" "$DLLAMA_MODEL_FILE"; then
  msg_error "Failed to download the default Q40 model into ${DLLAMA_MODEL_FILE}. Supply your own verified Q40 model/tokenizer at those paths or set DLLAMA_MODEL/DLLAMA_TOKENIZER in ${DLLAMA_ENV_FILE}, then re-run the installer."
  exit 1
fi
if ! dllama_fetch_file "$DLLAMA_TOKENIZER_URL" "$DLLAMA_TOKENIZER_FILE"; then
  msg_error "Failed to download the default tokenizer into ${DLLAMA_TOKENIZER_FILE}. Supply a matching tokenizer or set DLLAMA_TOKENIZER in ${DLLAMA_ENV_FILE}, then re-run the installer."
  exit 1
fi
msg_ok "Model files ready under ${DLLAMA_MODELS_DIR}"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/distributed-llama.service
[Unit]
Description=Distributed Llama API server (dllama-api)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${DLLAMA_ENV_FILE}
Environment=DLLAMA_VAR=${DLLAMA_VAR_DIR}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/distributed-llama
WorkingDirectory=/opt/distributed-llama
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q distributed-llama
systemctl restart distributed-llama
msg_ok "Created Service"

msg_info "Waiting for Distributed Llama /v1/models probe"
if ! dllama_wait_for_health; then
  msg_error "Distributed Llama did not pass the /v1/models probe within 180 seconds on $(dllama_config_host):$(dllama_config_port). Check: journalctl -u distributed-llama"
  exit 1
fi
msg_ok "Distributed Llama health probe passed"

case "$(dllama_config_host)" in
127.* | localhost | ::1)
  msg_info "Note: Distributed Llama binds loopback ($(dllama_config_host):$(dllama_config_port)) in plain HTTP with no authentication. For LAN or public use set DLLAMA_HOST/DLLAMA_PORT in ${DLLAMA_ENV_FILE}, put a TLS reverse proxy in front (the packaged dllama-api has no TLS listener), and restart: systemctl restart distributed-llama."
  ;;
*)
  msg_info "Warning: Distributed Llama binds $(dllama_config_host):$(dllama_config_port) in plain HTTP with no authentication (the packaged dllama-api has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted private cluster network."
  ;;
esac
msg_info "Note: The installer downloaded the small default qwen3_0.6b_q40 model from the pinned b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama Hugging Face commit ${DLLAMA_HF_COMMIT} into ${DLLAMA_MODELS_DIR}. To use a larger model or a tokenizer you verified yourself, place the files and edit DLLAMA_MODEL/DLLAMA_TOKENIZER in ${DLLAMA_ENV_FILE} (or set DLLAMA_WORKERS on the root and DLLAMA_MODE=worker on worker nodes for a multi-node 2^n cluster), then restart the service. Upstream publishes no model checksums; the model and env file live outside the versioned tap keg so updates preserve them."
msg_info "Note: Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 0.17.1 (the per-package distributed-llama-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; keep the pin in step with homebrew-tap pkg/packages.json), relink the launcher/binaries, restart the service, and gate on the bounded /v1/models probe, rolling back to the previous version when the probe fails. Licence: MIT (upstream b4rtaz/distributed-llama)."

motd_ssh
customize
cleanup_lxc

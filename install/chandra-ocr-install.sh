#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/datalab-to/chandra

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Chandra OCR settings. All values can be preset for unattended installs.
#   CHANDRA_OCR_VERSION         Tap package version (default: 0.3.0, the
#                               version pinned by homebrew-tap
#                               pkg/packages.json and its formula). The
#                               published manifest uses the per-package
#                               "releases" schema, which tap-pkg latest
#                               resolution cannot read, so keep the exact
#                               pin.
#   CHANDRA_OCR_HOST            Bind host written to CHANDRA_HOST in the
#                               env file (default: var_chandra_ocr_host
#                               from the ct script, else 127.0.0.1). The
#                               viewer has NO authentication and speaks
#                               plain HTTP, so only 127.0.0.1 or localhost
#                               is accepted; front public use with your
#                               own TLS reverse proxy on the same host.
#   CHANDRA_OCR_PORT            Bind port written to CHANDRA_PORT (default:
#                               var_chandra_ocr_port from the ct script,
#                               else 18147, the tap registry port; upstream
#                               viewer default is 8000).
#   CHANDRA_OCR_VLLM_API_BASE   Optional external OpenAI-compatible vLLM
#                               server URL seeded into VLLM_API_BASE on
#                               first install (for example
#                               https://vllm.example.com:8000/v1). No vLLM
#                               server and no model weights are bundled;
#                               the default seeded value points at the
#                               loopback 8000 port upstream uses, so set
#                               this (or edit the env file) to a reachable
#                               endpoint serving datalab-to/chandra-ocr-2.
#   CHANDRA_OCR_VLLM_API_KEY    Optional API key for that vLLM server,
#                               seeded once into VLLM_API_KEY in the
#                               mode-0600 env file and never printed
#                               (leave unset for keyless servers).
#   TAP_ARCH                    Tap package arch (default: linux-x86_64,
#                               the only arch the standalone pipeline
#                               publishes for this package).
#   TAP_RELEASE_BASE            Tap release base override (default: the
#                               per-package chandra-ocr-latest rolling
#                               release, which carries the pinned 0.3.0
#                               artifact, manifest and SHA256SUMS).
# The tap package is base-install only: the upstream chandra_cli/viewer
# Python deps (no hf extra, no torch/transformers/vLLM) are venv-free
# cp312 wheels under libexec/site-packages and require CPython 3.12 on
# PATH as python3.12 plus a system libz.so.1 (Pillow/pypdfium2 NEEDs).
# The env file holds VLLM_API_BASE/VLLM_API_KEY/VLLM_MODEL_NAME and the
# viewer bind; it is seeded once from the packaged pristine sample and
# never overwritten on reinstall or update.
CHANDRA_OCR_VERSION="${CHANDRA_OCR_VERSION:-0.3.0}"
CHANDRA_OCR_HOST="${CHANDRA_OCR_HOST:-${var_chandra_ocr_host:-127.0.0.1}}"
CHANDRA_OCR_PORT="${CHANDRA_OCR_PORT:-${var_chandra_ocr_port:-18147}}"
CHANDRA_OCR_VLLM_API_BASE="${CHANDRA_OCR_VLLM_API_BASE:-${var_chandra_ocr_vllm_api_base:-}}"
CHANDRA_OCR_VLLM_API_KEY="${CHANDRA_OCR_VLLM_API_KEY:-}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. CHANDRA_VAR pins
# the var tree (the standalone launcher default is <package>/var/chandra-ocr
# inside the version directory, which a tap update would orphan), and the
# env file lives next to it under /opt/chandra-ocr so updates preserve both.
CHANDRA_OCR_VAR_DIR="/opt/chandra-ocr/var/chandra-ocr"
CHANDRA_OCR_ENV_FILE="/opt/chandra-ocr/chandra-ocr.env"
CHANDRA_OCR_SAMPLE_ENV="/opt/chandra-ocr/current/share/chandra-ocr/chandra-ocr.env.example"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback only: the viewer has no authentication and no TLS listener, so
# a wildcard or LAN bind would expose document upload/OCR to the network
# raw. Front public use with a TLS reverse proxy on the same host.
chandra_ocr_host_valid() {
  local host="$1"
  case "$host" in
  127.0.0.1 | localhost)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

chandra_ocr_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! chandra_ocr_port_valid CHANDRA_OCR_PORT "$CHANDRA_OCR_PORT"; then
  exit 1
fi
if ! chandra_ocr_host_valid "$CHANDRA_OCR_HOST"; then
  msg_error "Invalid CHANDRA_OCR_HOST value: $CHANDRA_OCR_HOST (only 127.0.0.1 or localhost are accepted: the viewer has no authentication and no TLS listener; front it with a TLS reverse proxy instead of exposing it on a wildcard/LAN address)"
  exit 1
fi
if [[ -n "$CHANDRA_OCR_VLLM_API_BASE" && ! "$CHANDRA_OCR_VLLM_API_BASE" =~ ^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/-]*)?$ ]]; then
  msg_error "Invalid CHANDRA_OCR_VLLM_API_BASE value (expected a URL such as https://vllm.example.com:8000/v1, no spaces or credentials)"
  exit 1
fi
if [[ -n "$CHANDRA_OCR_VLLM_API_KEY" && "$CHANDRA_OCR_VLLM_API_KEY" =~ [[:space:]] ]]; then
  msg_error "Invalid CHANDRA_OCR_VLLM_API_KEY value: must not contain whitespace"
  exit 1
fi
if [[ "$CHANDRA_OCR_VERSION" != "latest" && (! "$CHANDRA_OCR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$CHANDRA_OCR_VERSION" == *".."*) ]]; then
  msg_error "Invalid CHANDRA_OCR_VERSION value: $CHANDRA_OCR_VERSION (expected an exact version such as 0.3.0)"
  exit 1
fi

# Read one KEY from the per-service env file. Callers pass only the fixed
# key names below; values are consumed opaquely and never printed.
chandra_ocr_env_value() {
  local key="$1" value=""
  value="$(sed -n "s/^${key}=//p" "$CHANDRA_OCR_ENV_FILE" 2>/dev/null | tail -n 1 | tr -d '\r')"
  case "$value" in
  \"*\")
    value="${value#\"}"
    value="${value%\"}"
    ;;
  *)
    # Unquoted values pass through unchanged.
    ;;
  esac
  printf '%s\n' "$value"
}

# HOSTNAME/PORT from the env file (operator-editable), falling back to the
# validated install-time values. The probe always targets loopback.
chandra_ocr_config_host() {
  local host=""
  host="$(chandra_ocr_env_value CHANDRA_HOST)"
  case "$host" in
  127.0.0.1 | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "127.0.0.1"
    ;;
  esac
}

chandra_ocr_config_port() {
  local port=""
  port="$(chandra_ocr_env_value CHANDRA_PORT)"
  case "$port" in
  '' | *[!0-9]*)
    port="$CHANDRA_OCR_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$CHANDRA_OCR_PORT"
  fi
  printf '%s\n' "$port"
}

# Seed the editable env file from the packaged pristine sample once, never
# overwriting an existing file (operator edits and API keys persist across
# reinstalls/updates). Values are written to a mode-0600 file and never
# echoed. Returns non-zero when the sample is missing or the key is invalid.
chandra_ocr_seed_env() {
  local env_file="$1" sample="$2" host="$3" port="$4" base="${5:-}" key="${6:-}"
  if [[ -n "$key" && "$key" =~ [[:space:]] ]]; then
    msg_error "Invalid CHANDRA_OCR_VLLM_API_KEY value: must not contain whitespace"
    return 1
  fi
  if [[ -s "$env_file" ]]; then
    # Preserve operator edits and provider keys across reinstalls.
    chmod 600 "$env_file"
    msg_info "Existing ${env_file} preserved"
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged pristine env sample not found at ${sample}; refusing to invent provider configuration."
    return 1
  fi
  (
    umask 077
    cp "$sample" "$env_file"
  ) || return 1
  chmod 600 "$env_file"
  sed -i \
    -e "s|^CHANDRA_HOST=.*|CHANDRA_HOST=${host}|" \
    -e "s|^CHANDRA_PORT=.*|CHANDRA_PORT=${port}|" \
    "$env_file"
  if [[ -n "$base" ]]; then
    local esc_base
    esc_base="$(printf '%s' "$base" | sed 's/[&|\\]/\\&/g')"
    if grep -q '^VLLM_API_BASE=' "$env_file"; then
      sed -i "s|^VLLM_API_BASE=.*|VLLM_API_BASE=${esc_base}|" "$env_file"
    else
      printf 'VLLM_API_BASE=%s\n' "$base" >>"$env_file"
    fi
  fi
  if [[ -n "$key" ]]; then
    local esc_key
    esc_key="$(printf '%s' "$key" | sed 's/[&|\\]/\\&/g')"
    if grep -q '^VLLM_API_KEY=' "$env_file"; then
      sed -i "s|^VLLM_API_KEY=.*|VLLM_API_KEY=${esc_key}|" "$env_file"
    else
      printf 'VLLM_API_KEY=%s\n' "$key" >>"$env_file"
    fi
  fi
  chmod 600 "$env_file"
  msg_ok "Seeded ${env_file} (mode 0600) from the packaged pristine sample"
  return 0
}

# One bounded probe of the upstream viewer GET /info route. That route
# answers JSON (version/model_checkpoint/methods/defaults) without calling
# a vLLM server, so it is a local liveness probe only; OCR still requires a
# reachable external vLLM backend configured in the env file.
chandra_ocr_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* && "$body" == *'"model_checkpoint"'* ]]
}

chandra_ocr_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(chandra_ocr_config_host)"
  port="$(chandra_ocr_config_port)"
  probe_url="http://${probe_host}:${port}/info"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if chandra_ocr_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  zlib1g \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
chandra_ocr_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$chandra_ocr_python_bin" || ! -x "$chandra_ocr_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${chandra_ocr_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH; put
# the uv-managed interpreter on PATH for it and for the systemd service.
ln -sf "$chandra_ocr_python_bin" /usr/local/bin/python3.12
unset chandra_ocr_python_bin
chandra_ocr_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$chandra_ocr_python_minor" != "3.12" ]]; then
  msg_error "Chandra OCR requires CPython 3.12.x (found: ${chandra_ocr_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset chandra_ocr_python_minor
chandra_ocr_zlib_libs="$(ldconfig -p 2>/dev/null || true)"
case "$chandra_ocr_zlib_libs" in
*libz.so.1*)
  # Host zlib present; Pillow/pypdfium2 NEEDs resolve via the loader path.
  ;;
*)
  msg_error "System libz.so.1 not found after installing zlib1g; the standalone package requires it for Pillow/pypdfium2."
  exit 1
  ;;
esac
unset chandra_ocr_zlib_libs
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null)) and host libz"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (chandra-ocr-latest / chandra-ocr-<version>, both with --latest=false), so
# the repository-wide releases/latest/download default in tap-pkg.func
# never resolves to this package. Point the helper at the rolling tag unless
# the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
# The rolling release carries the pinned 0.3.0 artifact, manifest and
# SHA256SUMS, and the exact version pin bypasses tap-pkg latest resolution,
# which cannot read the per-package releases schema.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/chandra-ocr-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Chandra OCR from the homebrew-tap standalone release"
if ! tap_pkg_install chandra-ocr "$CHANDRA_OCR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of chandra-ocr failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=chandra-ocr); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/chandra-ocr/current/bin/chandra_app ]]; then
  msg_error "Tap package activated but /opt/chandra-ocr/current/bin/chandra_app is missing or not executable."
  exit 1
fi
ln -sf /opt/chandra-ocr/current/bin/chandra /usr/local/bin/chandra
ln -sf /opt/chandra-ocr/current/bin/chandra_app /usr/local/bin/chandra_app
ln -sf /opt/chandra-ocr/current/bin/chandra_vllm /usr/local/bin/chandra_vllm
msg_ok "Installed Chandra OCR from the tap ($(chandra_app --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating Chandra OCR data directories"
mkdir -p "$CHANDRA_OCR_VAR_DIR/huggingface" "$CHANDRA_OCR_VAR_DIR/torch"
chmod 700 "$CHANDRA_OCR_VAR_DIR" "$CHANDRA_OCR_VAR_DIR/huggingface" "$CHANDRA_OCR_VAR_DIR/torch"
msg_ok "Created data directories"

msg_info "Seeding Chandra OCR runtime environment"
if ! chandra_ocr_seed_env "$CHANDRA_OCR_ENV_FILE" "$CHANDRA_OCR_SAMPLE_ENV" "$CHANDRA_OCR_HOST" "$CHANDRA_OCR_PORT" "$CHANDRA_OCR_VLLM_API_BASE" "$CHANDRA_OCR_VLLM_API_KEY"; then
  msg_error "Failed to seed ${CHANDRA_OCR_ENV_FILE}; refusing to continue without a mode-0600 runtime env file."
  exit 1
fi
unset CHANDRA_OCR_VLLM_API_KEY

msg_info "Creating Service"
# Deliberately no EnvironmentFile for the var env file: provider keys live
# only in the mode-0600 file, which the launcher sources itself, never in
# the generated systemd unit environment. CHANDRA_VAR and CHANDRA_ENV_FILE
# are pinned here so the var tree and config survive keg updates.
cat <<EOF >/etc/systemd/system/chandra-ocr.service
[Unit]
Description=Chandra OCR web viewer (loopback; external vLLM inference)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=CHANDRA_VAR=${CHANDRA_OCR_VAR_DIR}
Environment=CHANDRA_ENV_FILE=${CHANDRA_OCR_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/chandra_app
WorkingDirectory=${CHANDRA_OCR_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q chandra-ocr
systemctl restart chandra-ocr
msg_ok "Created Service"

msg_info "Waiting for Chandra OCR health probe"
if ! chandra_ocr_wait_for_health; then
  msg_error "Chandra OCR did not pass the /info probe within 120 seconds on loopback port ${CHANDRA_OCR_PORT}. Check: journalctl -u chandra-ocr"
  exit 1
fi
msg_ok "Chandra OCR health probe passed"

msg_info "Note: OCR inference is external and no model or vLLM server is bundled. Set VLLM_API_BASE, VLLM_API_KEY and VLLM_MODEL_NAME in ${CHANDRA_OCR_ENV_FILE} (mode 0600; values are never printed) to a reachable OpenAI-compatible vLLM server serving datalab-to/chandra-ocr-2, then systemctl restart chandra-ocr."
msg_info "Note: the viewer binds loopback ${CHANDRA_OCR_HOST}:${CHANDRA_OCR_PORT} in plain HTTP and has NO authentication. Front public use with your own TLS reverse proxy; only 127.0.0.1/localhost are accepted for CHANDRA_OCR_HOST."
msg_info "Note: honest scope - the base chandra-ocr package (no hf extra) is installed; torch/torchvision/transformers/accelerate are not bundled, and chandra_vllm requires host Docker/Podman plus an NVIDIA GPU and is not usable inside this unprivileged LXC. Licence: code Apache-2.0; model weights AI Pubs OpenRAIL-M; upstream states commercial self-hosting requires a licence."

motd_ssh
customize
cleanup_lxc

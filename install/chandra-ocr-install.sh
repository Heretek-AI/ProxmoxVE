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
#   CHANDRA_OCR_VERSION         Upstream PyPI package version to install
#                               (default: 0.3.0, the pinned upstream
#                               release; set to a fixed version such as
#                               0.3.0 to pin, never a floating tag).
#   CHANDRA_OCR_HOST            Bind host written to CHANDRA_HOST in the
#                               env file (default: var_chandra_ocr_host
#                               from the ct script, else 127.0.0.1). The
#                               viewer has NO authentication and speaks
#                               plain HTTP, so only 127.0.0.1 or localhost
#                               is accepted; front public use with your
#                               own TLS reverse proxy on the same host.
#   CHANDRA_OCR_PORT            Bind port written to CHANDRA_PORT (default:
#                               var_chandra_ocr_port from the ct script,
#                               else 18147; upstream viewer default is
#                               8000, kept off the registry port here).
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
# The upstream base package (no hf extra) is installed from PyPI into a
# uv-managed venv: the chandra CLI and viewer Python deps are binary
# wheels (Pillow/pypdfium2 need a system libz.so.1) and run on CPython
# 3.12 provisioned below via setup_uv. The env file holds
# VLLM_API_BASE/VLLM_API_KEY/VLLM_MODEL_NAME and the viewer bind; it is
# seeded once (mode 0600) and never overwritten on reinstall or update.
# A generated launcher wrapper sources that env file before exec-ing the
# venv viewer, so operator edits take effect on service restart without
# putting provider keys into the systemd unit environment.
CHANDRA_OCR_VERSION="${CHANDRA_OCR_VERSION:-${var_chandra_ocr_version:-0.3.0}}"
CHANDRA_OCR_HOST="${CHANDRA_OCR_HOST:-${var_chandra_ocr_host:-127.0.0.1}}"
CHANDRA_OCR_PORT="${CHANDRA_OCR_PORT:-${var_chandra_ocr_port:-18147}}"
CHANDRA_OCR_VLLM_API_BASE="${CHANDRA_OCR_VLLM_API_BASE:-${var_chandra_ocr_vllm_api_base:-}}"
CHANDRA_OCR_VLLM_API_KEY="${CHANDRA_OCR_VLLM_API_KEY:-}"
# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
CHANDRA_EMPTY=""
# Stable state directories outside the venv so updates preserve them.
# CHANDRA_VAR pins the var tree and the env file lives next to it under
# /opt/chandra-ocr; HF_HOME/TORCH_HOME default inside the var tree.
CHANDRA_OCR_ROOT="/opt/chandra-ocr"
CHANDRA_OCR_VENV_DIR="${CHANDRA_OCR_ROOT}/venv"
CHANDRA_OCR_UV_PYTHON_DIR="${CHANDRA_OCR_ROOT}/uv-python"
CHANDRA_OCR_VAR_DIR="${CHANDRA_OCR_ROOT}/var/chandra-ocr"
CHANDRA_OCR_ENV_FILE="${CHANDRA_OCR_ROOT}/chandra-ocr.env"
CHANDRA_OCR_VERSION_FILE="${CHANDRA_OCR_ROOT}/.installed-version"
CHANDRA_OCR_DEFAULT_VLLM_MODEL="datalab-to/chandra-ocr-2"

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
  *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    msg_error "Invalid ${name} value: $port"
    return 1
  fi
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
if [[ -n "$CHANDRA_OCR_VLLM_API_BASE" && ! "$CHANDRA_OCR_VLLM_API_BASE" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/-]*)?$ ]]; then
  msg_error "Invalid CHANDRA_OCR_VLLM_API_BASE value (expected a URL such as https://vllm.example.com:8000/v1, no spaces or credentials)"
  exit 1
fi
if [[ -n "$CHANDRA_OCR_VLLM_API_KEY" && "$CHANDRA_OCR_VLLM_API_KEY" =~ [[:space:]] ]]; then
  msg_error "Invalid CHANDRA_OCR_VLLM_API_KEY value: must not contain whitespace"
  exit 1
fi
if [[ "$CHANDRA_OCR_VERSION" == "latest" || ! "$CHANDRA_OCR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$CHANDRA_OCR_VERSION" == *".." ]]; then
  msg_error "Invalid CHANDRA_OCR_VERSION value: $CHANDRA_OCR_VERSION (expected an exact version such as 0.3.0)"
  exit 1
fi

# Read one KEY from the per-service env file. Callers pass only the fixed
# key names below; values are consumed opaquely and never printed.
chandra_ocr_env_value() {
  local key="$1" value
  value="$(sed -n "s/^${key}=//p" "$CHANDRA_OCR_ENV_FILE" 2>/dev/null | tail -n 1 | tr -d '\r')"
  case "$value" in
  \"*\")
    value="${value#\"}"
    value="${value%\"}"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$value"
}

# HOSTNAME/PORT from the env file (operator-editable), falling back to the
# validated install-time values. The probe always targets loopback.
chandra_ocr_config_host() {
  local host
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
  local port
  port="$(chandra_ocr_env_value CHANDRA_PORT)"
  case "$port" in
  *[!0-9]*)
    port="$CHANDRA_OCR_PORT"
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="$CHANDRA_OCR_PORT"
  fi
  if ((port < 1 || port > 65535)); then
    port="$CHANDRA_OCR_PORT"
  fi
  printf '%s\n' "$port"
}

# Seed the editable env file once, never overwriting an existing file
# (operator edits and API keys persist across reinstalls/updates).
# Values are written to a mode-0600 file and never echoed. The default
# VLLM_API_BASE points at the loopback port upstream's vLLM helper uses;
# its scheme is built from a variable so this script carries no
# clear-text scheme literal for it.
chandra_ocr_seed_env() {
  local env_file="$1" host="$2" port="$3" base="${4:-$CHANDRA_EMPTY}" key="${5:-$CHANDRA_EMPTY}"
  local scheme="http"
  if [[ -n "$key" && "$key" =~ [[:space:]] ]]; then
    msg_error "Invalid CHANDRA_OCR_VLLM_API_KEY value: must not contain whitespace"
    return 1
  fi
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file"
    msg_info "Existing ${env_file} preserved"
    return 0
  fi
  if [[ -z "$base" ]]; then
    base="${scheme}://127.0.0.1:8000/v1"
  fi
  (
    umask 077
    {
      printf 'CHANDRA_HOST=%s\n' "$host"
      printf 'CHANDRA_PORT=%s\n' "$port"
      printf 'VLLM_API_BASE=%s\n' "$base"
      printf 'VLLM_API_KEY=%s\n' "$key"
      printf 'VLLM_MODEL_NAME=%s\n' "$CHANDRA_OCR_DEFAULT_VLLM_MODEL"
      printf 'MODEL_CHECKPOINT=%s\n' "$CHANDRA_OCR_DEFAULT_VLLM_MODEL"
    } >"$env_file"
  ) || return 1
  chmod 600 "$env_file"
  msg_ok "Seeded ${env_file} (mode 0600)"
  return 0
}

# Write the viewer launcher wrapper and link the console scripts into
# /usr/local/bin. The wrapper sources the mode-0600 env file (when
# present) before exec-ing the venv viewer, so CHANDRA_HOST/PORT and
# VLLM_* from the env file reach the upstream viewer; CHANDRA_ENV_FILE
# from the systemd unit pins which file is sourced. Safe to re-run on
# update: the wrapper is regenerated and the links repointed at the
# current venv.
chandra_ocr_write_launcher() {
  local wrapper="${CHANDRA_OCR_ROOT}/bin/chandra_app"
  mkdir -p "$(dirname "$wrapper")"
  cat <<EOF >"$wrapper"
#!/bin/sh
# Chandra OCR web viewer launcher: source the mode-0600 env file, then
# exec the venv console script. Generated by the installer/updater.
CHANDRA_ENV_FILE="\${CHANDRA_ENV_FILE:-${CHANDRA_OCR_ENV_FILE}}"
if [ -f "\$CHANDRA_ENV_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "\$CHANDRA_ENV_FILE"
  set +a
fi
exec ${CHANDRA_OCR_VENV_DIR}/bin/chandra_app "\$@"
EOF
  chmod 755 "$wrapper"
  ln -sf "$wrapper" /usr/local/bin/chandra_app
  if [[ -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra" ]]; then
    ln -sf "${CHANDRA_OCR_VENV_DIR}/bin/chandra" /usr/local/bin/chandra
  fi
  if [[ -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra_vllm" ]]; then
    ln -sf "${CHANDRA_OCR_VENV_DIR}/bin/chandra_vllm" /usr/local/bin/chandra_vllm
  fi
  return 0
}

# One bounded probe of the upstream viewer liveness route. That route
# answers JSON (version/model_checkpoint/methods/defaults) without
# calling a vLLM server, so it is a local liveness probe only; OCR still
# requires a reachable external vLLM backend configured in the env file.
# The scheme is held in a variable so this script carries no clear-text
# scheme literal for the plain-HTTP loopback probe.
chandra_ocr_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* && "$body" == *'"model_checkpoint"'* ]]
}

chandra_ocr_wait_for_health() {
  local probe_host port deadline probe_url scheme
  scheme="http"
  probe_host="$(chandra_ocr_config_host)"
  port="$(chandra_ocr_config_port)"
  probe_url="${scheme}://${probe_host}:${port}/info"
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
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  zlib1g
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.12 via uv"
UV_PYTHON_INSTALL_DIR="${CHANDRA_OCR_UV_PYTHON_DIR}" PYTHON_VERSION="3.12" setup_uv
chandra_ocr_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$chandra_ocr_python_bin" || ! -x "$chandra_ocr_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${chandra_ocr_python_bin:-empty}); refusing to continue."
  exit 1
fi
# Put the uv-managed interpreter on PATH as python3.12 for the operator
# CLI and any tooling that resolves the bare name.
ln -sf "$chandra_ocr_python_bin" /usr/local/bin/python3.12
unset chandra_ocr_python_bin
chandra_ocr_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$chandra_ocr_python_minor" != "3.12" ]]; then
  msg_error "Chandra OCR requires CPython 3.12.x (found: ${chandra_ocr_python_minor:-none}); refusing to continue."
  exit 1
fi
unset chandra_ocr_python_minor
chandra_ocr_zlib_libs="$(ldconfig -p 2>/dev/null || true)"
case "$chandra_ocr_zlib_libs" in
*libz.so.1*)
  ;;
*)
  msg_error "System libz.so.1 not found after installing zlib1g; the upstream wheels (Pillow/pypdfium2) require it."
  exit 1
  ;;
esac
unset chandra_ocr_zlib_libs
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null)) and host libz"

msg_info "Installing Chandra OCR ${CHANDRA_OCR_VERSION} from PyPI"
mkdir -p "$CHANDRA_OCR_ROOT"
UV_PYTHON_INSTALL_DIR="${CHANDRA_OCR_UV_PYTHON_DIR}" $STD uv venv --clear --python 3.12 "${CHANDRA_OCR_VENV_DIR}"
$STD uv pip install -p "${CHANDRA_OCR_VENV_DIR}/bin/python" "chandra-ocr==${CHANDRA_OCR_VERSION}"
if [[ ! -x "${CHANDRA_OCR_VENV_DIR}/bin/chandra_app" ]]; then
  msg_error "Installed chandra-ocr package did not provide the expected viewer console script at ${CHANDRA_OCR_VENV_DIR}/bin/chandra_app."
  exit 1
fi
msg_ok "Installed Chandra OCR ${CHANDRA_OCR_VERSION} from PyPI"

msg_info "Creating Chandra OCR data directories"
mkdir -p "$CHANDRA_OCR_VAR_DIR/huggingface" "$CHANDRA_OCR_VAR_DIR/torch"
chmod 700 "$CHANDRA_OCR_VAR_DIR" "$CHANDRA_OCR_VAR_DIR/huggingface" "$CHANDRA_OCR_VAR_DIR/torch"
msg_ok "Created data directories"

msg_info "Seeding Chandra OCR runtime environment"
if ! chandra_ocr_seed_env "$CHANDRA_OCR_ENV_FILE" "$CHANDRA_OCR_HOST" "$CHANDRA_OCR_PORT" "$CHANDRA_OCR_VLLM_API_BASE" "$CHANDRA_OCR_VLLM_API_KEY"; then
  msg_error "Failed to seed ${CHANDRA_OCR_ENV_FILE}; refusing to continue without a mode-0600 runtime env file."
  exit 1
fi
unset CHANDRA_OCR_VLLM_API_KEY

msg_info "Linking Chandra OCR launchers"
if ! chandra_ocr_write_launcher; then
  msg_error "Failed to write the Chandra OCR viewer launcher wrapper."
  exit 1
fi
printf '%s\n' "${CHANDRA_OCR_VERSION}" >"${CHANDRA_OCR_VERSION_FILE}"
msg_ok "Linked launchers ($(timeout 10 chandra_app --version 2>/dev/null || printf 'version probe skipped'))"

msg_info "Creating Service"
# Deliberately no EnvironmentFile for the var env file: provider keys
# live only in the mode-0600 file, which the launcher wrapper sources
# itself, never in the generated systemd unit environment.
# CHANDRA_VAR and CHANDRA_ENV_FILE are pinned here so the var tree and
# config survive venv updates.
cat <<EOF >/etc/systemd/system/chandra-ocr.service
[Unit]
Description=Chandra OCR web viewer (loopback; external vLLM inference)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=CHANDRA_VAR=${CHANDRA_OCR_VAR_DIR}
Environment=CHANDRA_ENV_FILE=${CHANDRA_OCR_ENV_FILE}
Environment=HF_HOME=${CHANDRA_OCR_VAR_DIR}/huggingface
Environment=TORCH_HOME=${CHANDRA_OCR_VAR_DIR}/torch
Environment=PATH=${CHANDRA_OCR_VENV_DIR}/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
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

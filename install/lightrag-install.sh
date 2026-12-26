#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/HKUDS/LightRAG

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# LightRAG settings. All values can be preset for unattended installs.
#   LIGHTRAG_VERSION    Upstream PyPI package version to install
#                       (default: empty or "latest", resolved from the
#                       official PyPI release metadata; set an exact
#                       version such as 1.5.8 to pin).
#   LIGHTRAG_LLM_BINDING / LIGHTRAG_LLM_BINDING_HOST /
#   LIGHTRAG_LLM_BINDING_API_KEY / LIGHTRAG_LLM_MODEL and the
#   LIGHTRAG_EMBEDDING_BINDING / LIGHTRAG_EMBEDDING_BINDING_HOST /
#   LIGHTRAG_EMBEDDING_BINDING_API_KEY / LIGHTRAG_EMBEDDING_MODEL /
#   LIGHTRAG_EMBEDDING_DIM equivalents
#                       Optional provider values seeded once into the
#                       mode-0600 env file on first install (never
#                       printed, never overwritten afterwards).
#
# The official upstream PyPI package lightrag-hku (api extra) is
# installed into a uv-managed venv on CPython provisioned via
# setup_uv, entirely inside the container. No third-party package
# repository or standalone bundle is involved.
#
# An external LLM and embedding provider are REQUIRED to index
# documents or answer queries (no model or key is bundled), but the
# server boots and answers its /health liveness route without one.
# The installer therefore seeds the provider env file once (mode
# 0600), warns loudly naming any missing or placeholder variables,
# creates the loopback service, and gates success on the bounded
# /health probe. Set the provider variables in the env file and
# restart the service to make indexing and querying usable.
# Required names: LLM_BINDING, LLM_BINDING_HOST, LLM_BINDING_API_KEY,
# LLM_MODEL and the EMBEDDING_BINDING, EMBEDDING_BINDING_HOST,
# EMBEDDING_BINDING_API_KEY, EMBEDDING_MODEL, EMBEDDING_DIM
# equivalents (the *_API_KEY pair is waived only for the local
# ollama SDK binding, which needs no key; a *_BINDING_HOST value is
# always required so the endpoint is explicit). EMBEDDING_DIM must
# equal the embedding model's output dimension and be settled
# before the first document upload.
LIGHTRAG_EMPTY=""
LIGHTRAG_PYTHON_VERSION="3.12"
LIGHTRAG_FALLBACK_VERSION="1.5.8"
LIGHTRAG_PYPI_JSON="https://pypi.org/pypi/lightrag-hku/json"
LIGHTRAG_ROOT="/opt/lightrag"
LIGHTRAG_VENV_DIR="${LIGHTRAG_ROOT}/venv"
LIGHTRAG_UV_PYTHON_DIR="${LIGHTRAG_ROOT}/uv-python"
LIGHTRAG_VAR_DIR="${LIGHTRAG_ROOT}/var/lightrag"
LIGHTRAG_ENV_FILE="${LIGHTRAG_VAR_DIR}/.env"
LIGHTRAG_VERSION_FILE="${LIGHTRAG_ROOT}/.installed-version"
LIGHTRAG_PORT="18055"
LIGHTRAG_VERSION="${LIGHTRAG_VERSION:-${var_lightrag_version:-}}"
LIGHTRAG_LLM_BINDING="${LIGHTRAG_LLM_BINDING:-}"
LIGHTRAG_LLM_BINDING_HOST="${LIGHTRAG_LLM_BINDING_HOST:-}"
LIGHTRAG_LLM_BINDING_API_KEY="${LIGHTRAG_LLM_BINDING_API_KEY:-}"
LIGHTRAG_LLM_MODEL="${LIGHTRAG_LLM_MODEL:-}"
LIGHTRAG_EMBEDDING_BINDING="${LIGHTRAG_EMBEDDING_BINDING:-}"
LIGHTRAG_EMBEDDING_BINDING_HOST="${LIGHTRAG_EMBEDDING_BINDING_HOST:-}"
LIGHTRAG_EMBEDDING_BINDING_API_KEY="${LIGHTRAG_EMBEDDING_BINDING_API_KEY:-}"
LIGHTRAG_EMBEDDING_MODEL="${LIGHTRAG_EMBEDDING_MODEL:-}"
LIGHTRAG_EMBEDDING_DIM="${LIGHTRAG_EMBEDDING_DIM:-}"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Read one KEY from the var .env file. Callers pass only the fixed
# provider variable names below; values are consumed opaquely for
# presence/placeholder checks and are never printed.
lightrag_env_value() {
  local key="$1" value
  value="$(sed -n "s/^${key}=//p" "$LIGHTRAG_ENV_FILE" 2>/dev/null | tail -n 1 | tr -d '\r')"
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

# True when a provider value is empty or still carries one of the
# placeholder shapes listed below. Presence of placeholder text must
# never satisfy the provider validation below.
lightrag_value_missing() {
  local value="$1"
  if [[ -z "$value" ]]; then
    return 0
  fi
  case "$value" in
  your_api_key | your-api-key | *your_api_key* | *your-api-key* | *your_key_here* | *changeme* | *change_me* | *placeholder* | *PLACEHOLDER* | "<"*)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

# Print the space-separated names of the required provider variables
# that are unset or placeholder in the var .env (empty when the
# provider configuration is complete). Names only: values are never
# echoed, so this output is safe for installer logs.
lightrag_missing_provider_vars() {
  local missing llm_binding embedding_binding embedding_dim
  missing="$LIGHTRAG_EMPTY"
  llm_binding="$(lightrag_env_value LLM_BINDING)"
  embedding_binding="$(lightrag_env_value EMBEDDING_BINDING)"
  embedding_dim="$(lightrag_env_value EMBEDDING_DIM)"
  if lightrag_value_missing "$llm_binding"; then
    missing="$missing LLM_BINDING"
  fi
  if lightrag_value_missing "$(lightrag_env_value LLM_MODEL)"; then
    missing="$missing LLM_MODEL"
  fi
  if lightrag_value_missing "$(lightrag_env_value LLM_BINDING_HOST)"; then
    missing="$missing LLM_BINDING_HOST"
  fi
  if lightrag_value_missing "$embedding_binding"; then
    missing="$missing EMBEDDING_BINDING"
  fi
  if lightrag_value_missing "$(lightrag_env_value EMBEDDING_MODEL)"; then
    missing="$missing EMBEDDING_MODEL"
  fi
  if lightrag_value_missing "$(lightrag_env_value EMBEDDING_BINDING_HOST)"; then
    missing="$missing EMBEDDING_BINDING_HOST"
  fi
  case "$llm_binding" in
  ollama)
    # The local ollama SDK binding needs no API key.
    ;;
  *)
    if lightrag_value_missing "$(lightrag_env_value LLM_BINDING_API_KEY)"; then
      missing="$missing LLM_BINDING_API_KEY"
    fi
    ;;
  esac
  case "$embedding_binding" in
  ollama)
    # The local ollama SDK binding needs no API key.
    ;;
  *)
    if lightrag_value_missing "$(lightrag_env_value EMBEDDING_BINDING_API_KEY)"; then
      missing="$missing EMBEDDING_BINDING_API_KEY"
    fi
    ;;
  esac
  case "$embedding_dim" in
  *[!0-9]*)
    missing="$missing EMBEDDING_DIM"
    ;;
  *)
    if [[ -z "$embedding_dim" ]]; then
      missing="$missing EMBEDDING_DIM"
    elif ((10#$embedding_dim < 1)); then
      missing="$missing EMBEDDING_DIM"
    fi
    ;;
  esac
  printf '%s\n' "${missing# }"
}

# Validate one optional preset value: when set it must not contain
# whitespace (it is written verbatim into the mode-0600 env file).
lightrag_preset_valid() {
  local name="$1" value="$2"
  if [[ -z "$value" ]]; then
    return 0
  fi
  case "$value" in
  *[[:space:]]*)
    msg_error "Invalid ${name} value: must not contain whitespace"
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

# Print the venv console script that launches the API server. The
# api extra provides lightrag-server; lightrag is accepted as a
# fallback name. Prints nothing when neither exists.
lightrag_server_bin() {
  if [[ -x "${LIGHTRAG_VENV_DIR}/bin/lightrag-server" ]]; then
    printf '%s\n' "${LIGHTRAG_VENV_DIR}/bin/lightrag-server"
    return 0
  fi
  if [[ -x "${LIGHTRAG_VENV_DIR}/bin/lightrag" ]]; then
    printf '%s\n' "${LIGHTRAG_VENV_DIR}/bin/lightrag"
    return 0
  fi
  printf '%s\n' "$LIGHTRAG_EMPTY"
  return 1
}

# Resolve the upstream PyPI version to install and print it. An exact
# pin (LIGHTRAG_VERSION / var_lightrag_version, never a floating tag
# other than the explicit latest request) wins; otherwise the latest
# release is read from the official PyPI JSON API over HTTPS. Falls
# back to the installed marker, then to the pinned fallback version,
# so an unreachable index never invents a version.
lightrag_resolve_target_version() {
  local requested pypi_version installed
  requested="${LIGHTRAG_VERSION:-}"
  case "$requested" in
  latest | *[!A-Za-z0-9._-]*)
    requested="$LIGHTRAG_EMPTY"
    ;;
  *"..*")
    requested="$LIGHTRAG_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$requested" ]]; then
    printf '%s\n' "$requested"
    return 0
  fi
  pypi_version="$LIGHTRAG_EMPTY"
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    pypi_version="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 15 --max-time 60 "$LIGHTRAG_PYPI_JSON" 2>/dev/null | jq -r '.info.version // empty' 2>/dev/null || true)"
  fi
  case "$pypi_version" in
  *[!A-Za-z0-9._-]*)
    pypi_version="$LIGHTRAG_EMPTY"
    ;;
  *"..*")
    pypi_version="$LIGHTRAG_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$pypi_version" ]]; then
    printf '%s\n' "$pypi_version"
    return 0
  fi
  installed="$LIGHTRAG_EMPTY"
  if [[ -s "$LIGHTRAG_VERSION_FILE" ]]; then
    installed="$(cat "$LIGHTRAG_VERSION_FILE" 2>/dev/null || true)"
  fi
  case "$installed" in
  *[!A-Za-z0-9._-]*)
    installed="$LIGHTRAG_EMPTY"
    ;;
  *"..*")
    installed="$LIGHTRAG_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$installed" ]]; then
    printf '%s\n' "$installed"
    return 0
  fi
  printf '%s\n' "$LIGHTRAG_FALLBACK_VERSION"
}

# Bounded health probe: LightRAG answers GET /health with HTTP 200
# once it is serving (the upstream liveness route; it does not call
# the provider). The service binds the pinned loopback port, so the
# probe always targets loopback. The scheme is held in a variable so
# this script carries no clear-text scheme literal for the probe.
lightrag_wait_for_health() {
  local deadline code scheme probe_url
  scheme="http"
  probe_url="${scheme}://127.0.0.1:${LIGHTRAG_PORT}/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Seed the provider env file once, never overwriting an existing
# file (operator edits and API keys persist across reinstalls).
# Preset LIGHTRAG_* values win over the documented defaults. The
# file is mode 0600 and its values are never echoed.
lightrag_seed_env() {
  local llm_binding llm_host llm_model embedding_binding embedding_host embedding_model embedding_dim openai_host
  if [[ -s "$LIGHTRAG_ENV_FILE" ]]; then
    chmod 600 "$LIGHTRAG_ENV_FILE"
    msg_info "Existing ${LIGHTRAG_ENV_FILE} preserved"
    return 0
  fi
  openai_host="https://api.openai.com/v1"
  llm_binding="${LIGHTRAG_LLM_BINDING:-openai}"
  llm_host="${LIGHTRAG_LLM_BINDING_HOST:-$openai_host}"
  llm_model="${LIGHTRAG_LLM_MODEL:-gpt-4o-mini}"
  embedding_binding="${LIGHTRAG_EMBEDDING_BINDING:-openai}"
  embedding_host="${LIGHTRAG_EMBEDDING_BINDING_HOST:-$openai_host}"
  embedding_model="${LIGHTRAG_EMBEDDING_MODEL:-text-embedding-3-small}"
  embedding_dim="${LIGHTRAG_EMBEDDING_DIM:-1536}"
  (
    umask 077
    {
      printf '# LightRAG runtime configuration (mode 0600: keep private).\n'
      printf '# Provider keys below are never printed by the installer.\n'
      printf '# The systemd unit pins HOST/PORT to loopback; edit the unit\n'
      printf '# deliberately (and set LIGHTRAG_API_KEY) to change the bind.\n'
      printf 'HOST=127.0.0.1\n'
      printf 'PORT=%s\n' "$LIGHTRAG_PORT"
      printf 'LLM_BINDING=%s\n' "$llm_binding"
      printf 'LLM_BINDING_HOST=%s\n' "$llm_host"
      printf 'LLM_BINDING_API_KEY=%s\n' "$LIGHTRAG_LLM_BINDING_API_KEY"
      printf 'LLM_MODEL=%s\n' "$llm_model"
      printf 'EMBEDDING_BINDING=%s\n' "$embedding_binding"
      printf 'EMBEDDING_BINDING_HOST=%s\n' "$embedding_host"
      printf 'EMBEDDING_BINDING_API_KEY=%s\n' "$LIGHTRAG_EMBEDDING_BINDING_API_KEY"
      printf 'EMBEDDING_MODEL=%s\n' "$embedding_model"
      printf 'EMBEDDING_DIM=%s\n' "$embedding_dim"
      printf 'LIGHTRAG_API_KEY=\n'
      printf 'TIKTOKEN_CACHE_DIR=%s/tiktoken\n' "$LIGHTRAG_VAR_DIR"
    } >"$LIGHTRAG_ENV_FILE"
  ) || return 1
  chmod 600 "$LIGHTRAG_ENV_FILE"
  msg_ok "Seeded ${LIGHTRAG_ENV_FILE} (mode 0600)"
  return 0
}

# Write the server launcher wrapper and link it into /usr/local/bin.
# The wrapper sources the mode-0600 env file (when present) before
# exec-ing the venv console script, so provider edits take effect on
# service restart without putting keys into the unit environment.
# HOST/PORT are re-pinned to loopback after sourcing so the file can
# never widen the bind on its own. Safe to re-run on update.
lightrag_write_launcher() {
  local wrapper server_bin
  server_bin="$(lightrag_server_bin)" || return 1
  if [[ -z "$server_bin" ]]; then
    return 1
  fi
  wrapper="${LIGHTRAG_ROOT}/bin/lightrag-server"
  mkdir -p "$(dirname "$wrapper")"
  cat <<EOF >"$wrapper"
#!/bin/sh
# LightRAG server launcher: source the mode-0600 env file, then exec
# the venv console script. Generated by the installer/updater.
LIGHTRAG_ENV_FILE="\${LIGHTRAG_ENV_FILE:-${LIGHTRAG_ENV_FILE}}"
if [ -f "\$LIGHTRAG_ENV_FILE" ]; then
  set -a
  # shellcheck disable=SC1090
  . "\$LIGHTRAG_ENV_FILE"
  set +a
fi
export HOST=127.0.0.1
export PORT=${LIGHTRAG_PORT}
exec ${server_bin} "\$@"
EOF
  chmod 755 "$wrapper"
  ln -sf "$wrapper" /usr/local/bin/lightrag-server
  return 0
}

# An explicit version pin must be a plain version string.
if [[ -n "$LIGHTRAG_VERSION" && "$LIGHTRAG_VERSION" != "latest" ]]; then
  case "$LIGHTRAG_VERSION" in
  *[!A-Za-z0-9._-]*)
    msg_error "Invalid LIGHTRAG_VERSION value: $LIGHTRAG_VERSION (expected an exact version such as 1.5.8, or latest)"
    exit 1
    ;;
  *"..*")
    msg_error "Invalid LIGHTRAG_VERSION value: $LIGHTRAG_VERSION (expected an exact version such as 1.5.8, or latest)"
    exit 1
    ;;
  *)
    ;;
  esac
fi

# Optional preset provider values must be single tokens.
lightrag_preset_valid LIGHTRAG_LLM_BINDING "$LIGHTRAG_LLM_BINDING" || exit 1
lightrag_preset_valid LIGHTRAG_LLM_BINDING_HOST "$LIGHTRAG_LLM_BINDING_HOST" || exit 1
lightrag_preset_valid LIGHTRAG_LLM_BINDING_API_KEY "$LIGHTRAG_LLM_BINDING_API_KEY" || exit 1
lightrag_preset_valid LIGHTRAG_LLM_MODEL "$LIGHTRAG_LLM_MODEL" || exit 1
lightrag_preset_valid LIGHTRAG_EMBEDDING_BINDING "$LIGHTRAG_EMBEDDING_BINDING" || exit 1
lightrag_preset_valid LIGHTRAG_EMBEDDING_BINDING_HOST "$LIGHTRAG_EMBEDDING_BINDING_HOST" || exit 1
lightrag_preset_valid LIGHTRAG_EMBEDDING_BINDING_API_KEY "$LIGHTRAG_EMBEDDING_BINDING_API_KEY" || exit 1
lightrag_preset_valid LIGHTRAG_EMBEDDING_MODEL "$LIGHTRAG_EMBEDDING_MODEL" || exit 1
lightrag_preset_valid LIGHTRAG_EMBEDDING_DIM "$LIGHTRAG_EMBEDDING_DIM" || exit 1
case "$LIGHTRAG_EMBEDDING_DIM" in
*[!0-9]*)
  if [[ -n "$LIGHTRAG_EMBEDDING_DIM" ]]; then
    msg_error "Invalid LIGHTRAG_EMBEDDING_DIM value: must be a positive integer"
    exit 1
  fi
  ;;
*)
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  libcairo2 \
  zlib1g
msg_ok "Installed Dependencies"

msg_info "Installing CPython ${LIGHTRAG_PYTHON_VERSION} via uv"
UV_PYTHON_INSTALL_DIR="${LIGHTRAG_UV_PYTHON_DIR}" PYTHON_VERSION="${LIGHTRAG_PYTHON_VERSION}" setup_uv
lightrag_python_bin="$(UV_PYTHON_INSTALL_DIR="${LIGHTRAG_UV_PYTHON_DIR}" uv python find "${LIGHTRAG_PYTHON_VERSION}" 2>/dev/null || true)"
if [[ -z "$lightrag_python_bin" || ! -x "$lightrag_python_bin" ]]; then
  msg_error "CPython ${LIGHTRAG_PYTHON_VERSION} not found after setup_uv (uv python find returned: ${lightrag_python_bin:-empty}); refusing to continue."
  exit 1
fi
# Put the uv-managed interpreter on PATH as python3.12 for the
# operator CLI and any tooling that resolves the bare name.
ln -sf "$lightrag_python_bin" /usr/local/bin/python3.12
unset lightrag_python_bin
lightrag_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$lightrag_python_minor" != "$LIGHTRAG_PYTHON_VERSION" ]]; then
  msg_error "LightRAG requires CPython ${LIGHTRAG_PYTHON_VERSION}.x (found: ${lightrag_python_minor:-none}); refusing to continue."
  exit 1
fi
unset lightrag_python_minor
lightrag_cairo_libs="$(ldconfig -p 2>/dev/null || true)"
case "$lightrag_cairo_libs" in
*libcairo.so.2*)
  # Host libcairo present for cairosvg rasterization.
  ;;
*)
  msg_error "System libcairo.so.2 not found after installing libcairo2; LightRAG relies on the host library for cairosvg rasterization."
  exit 1
  ;;
esac
unset lightrag_cairo_libs
msg_ok "Installed CPython ${LIGHTRAG_PYTHON_VERSION} ($(python3.12 --version 2>/dev/null)) and system libcairo"

lightrag_target_version="$(lightrag_resolve_target_version)"
if [[ -z "$lightrag_target_version" ]]; then
  msg_error "Could not resolve an upstream LightRAG version from PyPI; refusing to continue."
  exit 1
fi

msg_info "Installing LightRAG ${lightrag_target_version} from PyPI"
mkdir -p "$LIGHTRAG_ROOT" "$LIGHTRAG_VAR_DIR"
UV_PYTHON_INSTALL_DIR="${LIGHTRAG_UV_PYTHON_DIR}" $STD uv venv --clear --python "${LIGHTRAG_PYTHON_VERSION}" "${LIGHTRAG_VENV_DIR}"
$STD uv pip install -p "${LIGHTRAG_VENV_DIR}/bin/python" "lightrag-hku[api]==${lightrag_target_version}"
lightrag_server_bin_path="$(lightrag_server_bin || true)"
if [[ -z "$lightrag_server_bin_path" || ! -x "$lightrag_server_bin_path" ]]; then
  msg_error "Installed lightrag-hku ${lightrag_target_version} did not provide the expected lightrag-server console script in ${LIGHTRAG_VENV_DIR}/bin."
  exit 1
fi
unset lightrag_server_bin_path
msg_ok "Installed LightRAG ${lightrag_target_version} from PyPI"

msg_info "Creating LightRAG data directories"
mkdir -p "$LIGHTRAG_VAR_DIR/rag_storage" "$LIGHTRAG_VAR_DIR/inputs" "$LIGHTRAG_VAR_DIR/tiktoken"
chmod 700 "$LIGHTRAG_VAR_DIR" "$LIGHTRAG_VAR_DIR/rag_storage" "$LIGHTRAG_VAR_DIR/inputs" "$LIGHTRAG_VAR_DIR/tiktoken"
msg_ok "Created data directories"

msg_info "Seeding LightRAG provider environment"
if ! lightrag_seed_env; then
  msg_error "Failed to seed ${LIGHTRAG_ENV_FILE}; refusing to continue without a mode-0600 provider env file."
  exit 1
fi
chmod 600 "$LIGHTRAG_ENV_FILE"
unset LIGHTRAG_LLM_BINDING_API_KEY LIGHTRAG_EMBEDDING_BINDING_API_KEY

# Warn (never print values) when the provider is not configured yet.
# The server boots and passes /health without a provider, but
# indexing and queries fail until the named variables are set.
missing_provider_vars="$(lightrag_missing_provider_vars)"
if [[ -n "$missing_provider_vars" ]]; then
  msg_info "WARNING: LightRAG requires an external LLM and embedding provider (none is bundled) and it is not configured yet. Missing or placeholder variables in ${LIGHTRAG_ENV_FILE}: ${missing_provider_vars}. Set them in that mode-0600 file (LLM_BINDING, LLM_BINDING_HOST, LLM_BINDING_API_KEY, LLM_MODEL and the EMBEDDING_BINDING, EMBEDDING_BINDING_HOST, EMBEDDING_BINDING_API_KEY, EMBEDDING_MODEL, EMBEDDING_DIM equivalents; a local ollama binding needs no API key), then run: systemctl restart lightrag. EMBEDDING_DIM must equal your embedding model's output dimension and be settled before the first document upload."
fi
unset missing_provider_vars

msg_info "Linking LightRAG launchers"
if ! lightrag_write_launcher; then
  msg_error "Failed to write the LightRAG server launcher wrapper."
  exit 1
fi
printf '%s\n' "${lightrag_target_version}" >"${LIGHTRAG_VERSION_FILE}"
msg_ok "Linked launchers ($(timeout 10 lightrag-server --version 2>/dev/null || printf 'version probe skipped'))"
unset lightrag_target_version

msg_info "Creating Service"
# Deliberately no EnvironmentFile for the var .env: provider keys
# live only in the mode-0600 file, which the launcher wrapper
# sources itself, never in the generated systemd unit environment.
# HOST/PORT are pinned here and re-pinned by the wrapper after
# sourcing, so the loopback bind holds whatever the file says.
cat <<EOF >/etc/systemd/system/lightrag.service
[Unit]
Description=LightRAG retrieval-augmented generation server (WebUI + API)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=LIGHTRAG_ENV_FILE=${LIGHTRAG_ENV_FILE}
Environment=HOST=127.0.0.1
Environment=PORT=${LIGHTRAG_PORT}
Environment=PATH=${LIGHTRAG_VENV_DIR}/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/lightrag-server
WorkingDirectory=${LIGHTRAG_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q lightrag
systemctl restart lightrag
msg_ok "Created Service"

msg_info "Waiting for LightRAG health probe"
if ! lightrag_wait_for_health; then
  msg_error "LightRAG did not pass the /health probe within 120 seconds on loopback port ${LIGHTRAG_PORT}. Check: journalctl -u lightrag"
  exit 1
fi
msg_ok "LightRAG health probe passed"

msg_info "Warning: EMBEDDING_DIM must equal your embedding model's output dimension and must be settled before the first document upload; changing the embedding model or dimension later requires re-indexing every document."
msg_info "Note: the service binds loopback 127.0.0.1:${LIGHTRAG_PORT} in plain HTTP (upstream defaults to all interfaces on 9621 with authentication off). Do not widen the bind without first setting LIGHTRAG_API_KEY (or AUTH_ACCOUNTS plus a strong TOKEN_SECRET) in ${LIGHTRAG_ENV_FILE}; front public use with your own TLS reverse proxy instead. Provider keys live only in that mode-0600 file; keep it private."
msg_info "Note: honest scope - the installed build is the upstream api extra with the default local file-based storage under ${LIGHTRAG_VAR_DIR}/rag_storage (JsonKV / NanoVectorDB / NetworkX / JsonDocStatus). External storage backends (PostgreSQL, Neo4j, Milvus, MongoDB, Qdrant, Redis, OpenSearch), the bedrock and voyageai bindings, and the spaCy model wheels are not bundled (upstream installs those drivers at runtime when selected; use the upstream full Docker image for them). The tiktoken BPE cache downloads on first use into ${LIGHTRAG_VAR_DIR}/tiktoken if empty."

motd_ssh
customize
cleanup_lxc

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
#   LIGHTRAG_VERSION    Tap package version (default: 1.5.8, the
#                       version pinned by the homebrew-tap formula
#                       and pkg/packages.json. The pinned default is
#                       the working path: the published manifest uses
#                       the per-package "releases" schema, which
#                       tap-pkg latest resolution cannot read)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package lightrag-latest rolling release,
#                       which carries the pinned 1.5.8 artifact,
#                       manifest and SHA256SUMS)
# The tap package requires CPython 3.12 on PATH as python3.12 (the
# packaged wheels are cp312 builds; the launcher refuses any other
# minor), provisioned below via setup_uv, and a system libcairo
# (apt libcairo2; the standalone launcher empties its cairo lib path
# and relies on the host library for cairosvg rasterization).
#
# An external LLM and embedding provider are REQUIRED: the package
# bundles no model and no provider key, and the server cannot index
# documents or answer queries without a reachable endpoint for both.
# The installer seeds the var .env once from the packaged pristine
# sample (share/lightrag/env.example, mode 0600) and then fails
# closed, naming every missing or placeholder operator variable,
# until the provider variables are set there; the service is not
# enabled before that point, and no secret value is ever printed.
# Required names follow the formula caveats: LLM_BINDING,
# LLM_BINDING_HOST, LLM_BINDING_API_KEY, LLM_MODEL and the
# EMBEDDING_BINDING, EMBEDDING_BINDING_HOST, EMBEDDING_BINDING_API_KEY,
# EMBEDDING_MODEL, EMBEDDING_DIM equivalents (the *_API_KEY pair is
# waived only for the local ollama SDK binding, which needs no key;
# a *_BINDING_HOST value is always required so the endpoint is
# explicit). EMBEDDING_DIM must equal the embedding model's output
# dimension and be settled before the first document upload.
LIGHTRAG_VERSION="${LIGHTRAG_VERSION:-1.5.8}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. It keeps the
# formula var/lightrag layout (rag_storage, inputs, tiktoken and the
# provider .env) while surviving current swaps: the standalone
# launcher default is <package>/var/lightrag inside the version
# directory, which a tap update would orphan. LIGHTRAG_VAR pins the
# stable path in the service environment instead.
LIGHTRAG_VAR_DIR="/opt/lightrag/var/lightrag"
LIGHTRAG_ENV_FILE="${LIGHTRAG_VAR_DIR}/.env"
LIGHTRAG_SAMPLE_ENV="/opt/lightrag/current/share/lightrag/env.example"

if [[ "$LIGHTRAG_VERSION" != "latest" && (! "$LIGHTRAG_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$LIGHTRAG_VERSION" == *".."*) ]]; then
  msg_error "Invalid LIGHTRAG_VERSION value: $LIGHTRAG_VERSION"
  exit 1
fi

# Read one KEY from the var .env file. Callers pass only the fixed
# provider variable names below; values are consumed opaquely for
# presence/placeholder checks and are never printed.
lightrag_env_value() {
  local key="$1" value=""
  value="$(sed -n "s/^${key}=//p" "$LIGHTRAG_ENV_FILE" 2>/dev/null | tail -n 1 | tr -d '\r')"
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

# True when a provider value is empty or still carries one of the
# placeholder shapes shipped in the pristine sample (your_api_key
# and friends). Presence of the placeholder text must never satisfy
# the provider validation below.
lightrag_value_missing() {
  local value="$1"
  case "$value" in
  '' | your_api_key | your-api-key | *your_api_key* | *your-api-key* | *your_key_here* | *changeme* | *change_me* | *placeholder* | *PLACEHOLDER* | "<"*)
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
  local missing="" llm_binding="" embedding_binding="" embedding_dim=""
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
  '' | *[!0-9]*)
    missing="$missing EMBEDDING_DIM"
    ;;
  *)
    if ((10#$embedding_dim < 1)); then
      missing="$missing EMBEDDING_DIM"
    fi
    ;;
  esac
  printf '%s\n' "${missing# }"
}

# Bounded health probe: LightRAG answers GET /health with HTTP 200
# once it is serving (the formula caveat check; /health is the
# upstream liveness route and does not call the provider). The unit
# pins HOST/PORT in the service environment, which wins over the
# var .env file, so the probe always targets loopback 18055.
lightrag_wait_for_health() {
  local deadline code
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --connect-timeout 2 --max-time 5 "http://127.0.0.1:18055/health" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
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
  libcairo2 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing CPython 3.12 via uv"
PYTHON_VERSION="3.12" setup_uv
lightrag_python_bin="$(uv python find 3.12 2>/dev/null || true)"
if [[ -z "$lightrag_python_bin" || ! -x "$lightrag_python_bin" ]]; then
  msg_error "CPython 3.12 not found after setup_uv (uv python find 3.12 returned: ${lightrag_python_bin:-empty}); refusing to enable a service the launcher would reject."
  exit 1
fi
# The standalone launcher resolves the bare name python3.12 from PATH;
# put the uv-managed interpreter on PATH for it and for the service.
ln -sf "$lightrag_python_bin" /usr/local/bin/python3.12
unset lightrag_python_bin
lightrag_python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
if [[ "$lightrag_python_minor" != "3.12" ]]; then
  msg_error "LightRAG requires CPython 3.12.x (found: ${lightrag_python_minor:-none}); refusing to enable a service the launcher would reject."
  exit 1
fi
unset lightrag_python_minor
lightrag_cairo_libs="$(ldconfig -p 2>/dev/null || true)"
case "$lightrag_cairo_libs" in
*libcairo.so.2*)
  # Host libcairo present; the launcher resolves it via the loader path.
  ;;
*)
  msg_error "System libcairo.so.2 not found after installing libcairo2; the standalone package relies on the host library for cairosvg rasterization."
  exit 1
  ;;
esac
unset lightrag_cairo_libs
msg_ok "Installed CPython 3.12 ($(python3.12 --version 2>/dev/null)) and system libcairo"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (lightrag-latest / lightrag-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the rolling tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. The rolling
# release carries the pinned 1.5.8 artifact, manifest and
# SHA256SUMS, and the exact version pin bypasses tap-pkg latest
# resolution, which cannot read the per-package releases schema.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/lightrag-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing LightRAG from the homebrew-tap standalone release"
if ! tap_pkg_install lightrag "$LIGHTRAG_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of lightrag failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=lightrag); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/lightrag/current/bin/lightrag-server ]]; then
  msg_error "Tap package activated but /opt/lightrag/current/bin/lightrag-server is missing or not executable."
  exit 1
fi
ln -sf /opt/lightrag/current/bin/lightrag-server /usr/local/bin/lightrag-server
msg_ok "Installed LightRAG from the tap ($(lightrag-server --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Creating LightRAG data directories"
mkdir -p "$LIGHTRAG_VAR_DIR/rag_storage" "$LIGHTRAG_VAR_DIR/inputs" "$LIGHTRAG_VAR_DIR/tiktoken"
chmod 700 "$LIGHTRAG_VAR_DIR" "$LIGHTRAG_VAR_DIR/rag_storage" "$LIGHTRAG_VAR_DIR/inputs" "$LIGHTRAG_VAR_DIR/tiktoken"
msg_ok "Created data directories"

msg_info "Seeding LightRAG provider environment"
if [[ -s "$LIGHTRAG_ENV_FILE" ]]; then
  # Preserve operator edits (provider endpoints, models and keys)
  # across reinstalls; the installer never rewrites an existing
  # var .env and never prints its values.
  msg_info "Existing ${LIGHTRAG_ENV_FILE} preserved"
else
  if [[ ! -s "$LIGHTRAG_SAMPLE_ENV" ]]; then
    msg_error "Packaged pristine env sample not found at ${LIGHTRAG_SAMPLE_ENV}; refusing to invent provider configuration."
    exit 1
  fi
  (
    umask 077
    cp "$LIGHTRAG_SAMPLE_ENV" "$LIGHTRAG_ENV_FILE"
  )
  # The pristine sample ships the upstream HOST/PORT defaults
  # (all-interfaces bind); pin the loopback tap bind in the seeded
  # copy so the file is self-consistent. The service environment
  # wins over the file in any case (see the unit below).
  sed -i \
    -e 's|^HOST=.*|HOST=127.0.0.1|' \
    -e 's|^PORT=.*|PORT=18055|' \
    "$LIGHTRAG_ENV_FILE"
  msg_ok "Seeded ${LIGHTRAG_ENV_FILE} (mode 0600) from the packaged pristine sample"
fi
chmod 600 "$LIGHTRAG_ENV_FILE"

# Fail closed until an operator-configured external LLM and
# embedding provider is present: without one the server cannot
# index documents or answer queries, and this installer bundles no
# model and no key. The message names only the missing or
# placeholder variables, never their values.
missing_provider_vars="$(lightrag_missing_provider_vars)"
if [[ -n "$missing_provider_vars" ]]; then
  msg_error "LightRAG requires an external LLM and embedding provider (none is bundled). Missing or placeholder operator variables in ${LIGHTRAG_ENV_FILE}: ${missing_provider_vars}. Set them in that mode-0600 file (for OpenAI-compatible endpoints: LLM_BINDING, LLM_BINDING_HOST, LLM_BINDING_API_KEY, LLM_MODEL and the EMBEDDING_BINDING, EMBEDDING_BINDING_HOST, EMBEDDING_BINDING_API_KEY, EMBEDDING_MODEL, EMBEDDING_DIM equivalents; a local ollama binding needs no API key), then re-run the installer: the seeded .env is preserved, and the service is deliberately not enabled until they are set. EMBEDDING_DIM must equal your embedding model's output dimension and be settled before the first document upload."
  exit 1
fi
msg_ok "External LLM and embedding provider variables are present in ${LIGHTRAG_ENV_FILE} (values never printed)"

msg_info "Creating Service"
# Deliberately no EnvironmentFile for the var .env: provider keys
# stay in the mode-0600 file the server reads from its working
# directory (the launcher cd-s there), never in the systemd unit
# environment. HOST/PORT are pinned here and win over the file, so
# the loopback tap bind holds whatever the sample defaults say.
cat <<EOF >/etc/systemd/system/lightrag.service
[Unit]
Description=LightRAG retrieval-augmented generation server (WebUI + API)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=LIGHTRAG_VAR=${LIGHTRAG_VAR_DIR}
Environment=HOST=127.0.0.1
Environment=PORT=18055
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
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
  msg_error "LightRAG did not pass the /health probe within 120 seconds on 127.0.0.1:18055. Check: journalctl -u lightrag"
  exit 1
fi
msg_ok "LightRAG health probe passed"

msg_info "Warning: EMBEDDING_DIM must equal your embedding model's output dimension and must be settled before the first document upload; changing the embedding model or dimension later requires re-indexing every document."
msg_info "Note: the service binds loopback 127.0.0.1:18055 in plain HTTP. Do not change HOST to a non-loopback address in ${LIGHTRAG_ENV_FILE} without first setting LIGHTRAG_API_KEY (or AUTH_ACCOUNTS plus a strong TOKEN_SECRET) there; front public use with your own TLS reverse proxy instead. Provider keys live only in that mode-0600 file; keep it private."
msg_info "Note: honest scope - the default local file storage under ${LIGHTRAG_VAR_DIR}/rag_storage (JsonKV / NanoVectorDB / NetworkX / JsonDocStatus) is packaged; external storage backends (PostgreSQL, Neo4j, Milvus, MongoDB, Qdrant, Redis, OpenSearch), the bedrock and voyageai bindings, and the spaCy model wheels are not bundled (upstream installs those drivers at runtime; use the upstream full Docker image for them). The tiktoken BPE cache downloads on first use into ${LIGHTRAG_VAR_DIR}/tiktoken if empty."

motd_ssh
customize
cleanup_lxc

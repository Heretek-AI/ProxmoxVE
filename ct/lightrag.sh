#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/HKUDS/LightRAG

APP="LightRAG"
var_tags="${var_tags:-ai;rag;llm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/lightrag-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="lightrag"
var_install="${NSAPP}-install"
color
catch_errors

# Bounded health probe: LightRAG answers GET /health with HTTP 200
# once it is serving (the formula caveat check; /health is the
# upstream liveness route and does not call the provider). The unit
# pins HOST/PORT in the service environment, which wins over the
# var .env file, so the probe always targets loopback 18055. Any
# other result keeps the loop going until the deadline.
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

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/lightrag/current && ! -x /opt/lightrag/current/bin/lightrag-server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.12 builds (upstream's pin); the
  # launcher refuses any other minor, and the standalone launcher
  # resolves python3.12 from PATH. Fail before touching the tap
  # package when the runtime no longer matches; reinstalling the LXC
  # re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (lightrag-latest / lightrag-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. The version is
  # pinned (1.5.8, from homebrew-tap pkg/packages.json) rather than
  # "latest": the published manifest uses the per-package "releases"
  # schema (schema_version/package/latest/releases), which tap-pkg
  # latest resolution (packages//artifacts[]) cannot resolve, so a
  # "latest" update would fail closed. Bump the pin here when the
  # tap publishes a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/lightrag-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/lightrag/current 2>/dev/null || true)
  if ! tap_pkg_update lightrag 1.5.8 "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/lightrag/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback lightrag || msg_error "Rollback failed"
      ln -sf /opt/lightrag/current/bin/lightrag-server /usr/local/bin/lightrag-server 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/lightrag/current/bin/lightrag-server /usr/local/bin/lightrag-server
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart lightrag; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback lightrag; then
      ln -sf /opt/lightrag/current/bin/lightrag-server /usr/local/bin/lightrag-server
      systemctl restart lightrag || true
    else
      msg_error "Rollback failed; check journalctl -u lightrag"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example the CPython minor no longer matching the
  # packaged wheels). Probe /health before reporting success; on
  # failure roll back, restart the previous version, and probe that
  # too. The seeded var tree (provider .env, rag_storage, inputs,
  # tiktoken cache under /opt/lightrag/var/lightrag) is never touched
  # by an update or a rollback: only the versioned tap keg current
  # symlink moves.
  if lightrag_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /health probe on the updated package; rolling back"
  if tap_pkg_rollback lightrag; then
    ln -sf /opt/lightrag/current/bin/lightrag-server /usr/local/bin/lightrag-server
    systemctl restart lightrag || true
    if lightrag_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /health probe; check journalctl -u lightrag"
    fi
  else
    msg_error "Rollback failed; check journalctl -u lightrag"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} LightRAG WebUI and API (plain HTTP on the container address; the packaged service has no TLS listener):${CL}"
# Scheme-less on purpose: the service binds loopback 127.0.0.1:18055
# in this install behind your own TLS reverse proxy, and a bare host
# keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18055/webui/${CL}"
echo -e "${INFO}${YW} An external LLM and embedding provider are REQUIRED (no model or key is bundled): set LLM_BINDING, LLM_BINDING_HOST, LLM_BINDING_API_KEY, LLM_MODEL and the EMBEDDING_BINDING_* / EMBEDDING_MODEL / EMBEDDING_DIM equivalents in /opt/lightrag/var/lightrag/.env (mode 0600, never printed by the installer); apply later edits with: systemctl restart lightrag.${CL}"
echo -e "${INFO}${YW} Warning: EMBEDDING_DIM must equal your embedding model's output dimension and must be settled BEFORE the first document upload; changing the embedding model or dimension later requires re-indexing every document.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18055 (the tap launcher default; upstream's own default is all interfaces on 9621 with authentication off). Do not change HOST to a non-loopback address without first setting LIGHTRAG_API_KEY (or AUTH_ACCOUNTS plus a strong TOKEN_SECRET) in the var .env; front public use with your own TLS reverse proxy instead.${CL}"
echo -e "${INFO}${YW} Data: /opt/lightrag/var/lightrag/rag_storage, /opt/lightrag/var/lightrag/inputs and /opt/lightrag/var/lightrag/tiktoken plus the provider .env; back the tree up as one unit. Updates never overwrite it.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback lightrag && systemctl restart lightrag${CL}"

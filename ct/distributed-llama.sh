#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/b4rtaz/distributed-llama

APP="Distributed Llama"
var_tags="${var_tags:-ai;llm;inference;distributed}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18135 (plain HTTP).
export var_distributed_llama_host="${var_distributed_llama_host:-}"
export var_distributed_llama_port="${var_distributed_llama_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/distributed-llama-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Distributed Llama"
# would strip the space to distributedllama and miss the hyphenated slug).
NSAPP="distributed-llama"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (the standalone
# analogue of the formula service env). It holds host/port/model settings and
# is mode 0600 even though the app needs no generated secrets.
DLLAMA_ENV_FILE="/opt/distributed-llama/distributed-llama.env"

# Read one KEY from the per-service env file without printing values.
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

# Relink the launcher and both upstream binaries from the active keg.
dllama_link_commands() {
  ln -sf /opt/distributed-llama/current/bin/distributed-llama /usr/local/bin/distributed-llama
  ln -sf /opt/distributed-llama/current/bin/dllama /usr/local/bin/dllama
  ln -sf /opt/distributed-llama/current/bin/dllama-api /usr/local/bin/dllama-api
}

# Roll the tap package back, relink commands, restart the previous version,
# and probe it. Used when an update fails after the current swap.
dllama_rollback_and_probe() {
  if tap_pkg_rollback distributed-llama; then
    dllama_link_commands
    systemctl restart distributed-llama || true
    if dllama_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /v1/models probe; check journalctl -u distributed-llama"
    fi
  else
    msg_error "Rollback failed; check journalctl -u distributed-llama"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/distributed-llama/current && ! -x /opt/distributed-llama/current/bin/distributed-llama ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$DLLAMA_ENV_FILE" ]]; then
    msg_error "Distributed Llama env file ${DLLAMA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (distributed-llama-latest / distributed-llama-<version>, never
  # the repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/distributed-llama-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts array,
  # but the per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.17.1":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; bump both when a newer tap build lands.
  local version="0.17.1"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink /opt/distributed-llama/current 2>/dev/null || true)
  if ! tap_pkg_update distributed-llama "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/distributed-llama/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      dllama_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  dllama_link_commands
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart distributed-llama; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    dllama_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example a missing AVX2 CPU or a model path typo). Probe
  # /v1/models before reporting success; on failure roll back, restart the
  # previous version, and probe that too.
  if dllama_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /v1/models probe on the updated package; rolling back"
  dllama_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API (plain HTTP on the container address; no TLS listener is configured):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18135/v1${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18135 by default (the tap formula service bind; DLLAMA_HOST/DLLAMA_PORT are operator-editable in /opt/distributed-llama/distributed-llama.env). For multi-node clusters set DLLAMA_WORKERS on the root and DLLAMA_MODE=worker on the other nodes; the cluster sockets are not encrypted or authenticated. Front any non-loopback bind with your own TLS reverse proxy; do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Model weights and tokenizer are NOT bundled with the binary: the installer downloads the small default qwen3_0.6b_q40 Q40 model and tokenizer into /opt/distributed-llama/var/distributed-llama/models/qwen3_0.6b_q40/ from the pinned b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama repository; replace DLLAMA_MODEL/DLLAMA_TOKENIZER in the env file to use another model or copies you verified yourself. Upstream publishes no checksums for its models.${CL}"
echo -e "${INFO}${YW} Configuration and settings: /opt/distributed-llama/distributed-llama.env (mode 0600); apply edits with: systemctl restart distributed-llama. No application secrets are required for this API, which has no built-in authentication.${CL}"
echo -e "${INFO}${YW} Licence: MIT (upstream b4rtaz/distributed-llama). Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback distributed-llama && systemctl restart distributed-llama${CL}"

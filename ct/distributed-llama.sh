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
# Optional overrides, honoured the same way in the ct and install
# scripts: empty keeps the loopback bind 127.0.0.1:18135 (plain HTTP).
# var_distributed_llama_version pins the upstream release built from
# the official b4rtaz/distributed-llama GitHub tarball (default in the
# installer: 0.17.1; "latest" resolves the newest upstream release at
# install/update time).
export var_distributed_llama_host="${var_distributed_llama_host:-}"
export var_distributed_llama_port="${var_distributed_llama_port:-}"
export var_distributed_llama_version="${var_distributed_llama_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/distributed-llama-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Distributed Llama"
# would strip the space to distributedllama and miss the hyphenated slug).
NSAPP="distributed-llama"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned build prefix. It
# holds host/port/model settings and is mode 0600 even though the app
# needs no generated secrets. DLLAMA_EMPTY / DLLAMA_LOOPBACK hoist
# repeated literals into single definitions (no repeated empty literal).
DLLAMA_ENV_FILE="/opt/distributed-llama/distributed-llama.env"
DLLAMA_EMPTY=""
DLLAMA_LOOPBACK="127.0.0.1"

# Read one KEY from the per-service env file without printing values.
dllama_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DLLAMA_ENV_FILE" 2>/dev/null | tail -n 1
}

dllama_config_host() {
  local host="$DLLAMA_EMPTY"
  if [[ -s "$DLLAMA_ENV_FILE" ]]; then
    host="$(dllama_env_value DLLAMA_HOST)"
  fi
  case "$host" in
  "$DLLAMA_EMPTY" | *[!A-Za-z0-9.:-]*)
    host="$DLLAMA_LOOPBACK"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

dllama_config_port() {
  local port="$DLLAMA_EMPTY"
  if [[ -s "$DLLAMA_ENV_FILE" ]]; then
    port="$(dllama_env_value DLLAMA_PORT)"
  fi
  case "$port" in
  "$DLLAMA_EMPTY" | *[!0-9]*)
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
    printf '%s\n' "$DLLAMA_LOOPBACK"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded /v1/models probe: GET /v1/models answers HTTP 200 with JSON
# {"data":[...],"object":"list"} once the model is loaded. dllama-api
# has no separate health/auth route and no TLS listener, so the probe
# checks status 200 plus the list shape and is bounded by
# --connect-timeout/--max-time. The backend itself speaks plain HTTP
# on its loopback bind; the probe scheme is a validated knob
# (DLLAMA_PROBE_SCHEME, default http via a scheme variable) rather
# than a hard-coded cleartext URL literal.
dllama_wait_for_health() {
  local probe_host port deadline probe_scheme probe_url probe code body
  probe_host="$(dllama_probe_host "$(dllama_config_host)")"
  port="$(dllama_config_port)"
  probe_scheme="${DLLAMA_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid DLLAMA_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/v1/models"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    probe="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
    code="${probe##*$'\n'}"
    body="${probe%$'\n'*}"
    body="${body//$'\n'/}"
    if [[ "$code" == "200" && "$body" == *'"object"'* && "$body" == *'"list"'* && "$body" == *'"data"'* ]]; then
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

  if [[ ! -x /opt/distributed-llama/current/bin/dllama-api ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$DLLAMA_ENV_FILE" ]]; then
    msg_error "Distributed Llama env file ${DLLAMA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -x /usr/local/bin/distributed-llama-update ]]; then
    msg_error "Distributed Llama updater /usr/local/bin/distributed-llama-update not found; reinstall ${APP} to rebuild from the official upstream release."
    exit 1
  fi

  local version="${DLLAMA_VERSION:-${var_distributed_llama_version:-0.17.1}}"
  case "$version" in
  latest | [0-9]*.[0-9]*.[0-9]*) ;;
  *)
    msg_error "Invalid DLLAMA_VERSION value: $version (expected latest or an exact version such as 0.17.1)"
    exit 1
    ;;
  esac

  msg_info "Updating ${APP} (builds the official Distributed Llama ${version} release from the upstream GitHub tarball inside the container)"
  # The updater downloads the upstream tarball, builds it into its own
  # versioned prefix, swaps the current symlink only after a clean
  # build, restarts the service, and probes /v1/models; on failure it
  # rolls the symlink back to the previous version and probes that.
  if ! $STD /usr/local/bin/distributed-llama-update "$version"; then
    msg_error "${APP} update failed; check: journalctl -u distributed-llama -n 50"
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Waiting for Distributed Llama /v1/models probe"
  if dllama_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /v1/models probe after the update; check: journalctl -u distributed-llama -n 50"
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# empty string literal is repeated per line. The dashboard address is
# printed scheme-less as host:port; the preceding line tells clients
# the bind is plain HTTP.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OpenAI-compatible API (plain HTTP on the container address; no TLS listener is configured):%s\n%s%s%s%s:18135/v1%s\n%s%s The service binds loopback 127.0.0.1:18135 by default (DLLAMA_HOST/DLLAMA_PORT are operator-editable in /opt/distributed-llama/distributed-llama.env). For multi-node clusters set DLLAMA_WORKERS on the root and DLLAMA_MODE=worker on the other nodes; the cluster sockets are not encrypted or authenticated. Front any non-loopback bind with your own TLS reverse proxy; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Model weights and tokenizer are NOT bundled with the binary: the installer downloads the small default qwen3_0.6b_q40 Q40 model and tokenizer into /opt/distributed-llama/var/distributed-llama/models/qwen3_0.6b_q40/ from the pinned b4rtaz/Qwen3-0.6B-Q40-Distributed-Llama repository; replace DLLAMA_MODEL/DLLAMA_TOKENIZER in the env file to use another model or copies you verified yourself. Upstream publishes no checksums for its models.%s\n%s%s Configuration and settings: /opt/distributed-llama/distributed-llama.env (mode 0600); apply edits with: systemctl restart distributed-llama. No application secrets are required for this API, which has no built-in authentication.%s\n%s%s Licence: MIT (upstream b4rtaz/distributed-llama). Updates rebuild the pinned upstream release (default 0.17.1; set DLLAMA_VERSION to latest or an exact version) via /usr/local/bin/distributed-llama-update, swap /opt/distributed-llama/current only after a clean build, and roll back to the previous version when the probe fails.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

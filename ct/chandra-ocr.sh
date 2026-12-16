#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_DIR:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/datalab-to/chandra

APP="Chandra OCR"
var_tags="${var_tags:-ai;ocr;documents}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional loopback bind overrides; the viewer has no authentication, so
# only loopback hosts are accepted (front it with a TLS reverse proxy).
export var_chandra_ocr_host="${var_chandra_ocr_host:-}"
export var_chandra_ocr_port="${var_chandra_ocr_port:-}"
# Optional external OpenAI-compatible vLLM endpoint URL seeded into the
# mode-0600 env file once (example: https://vllm.example.com:8000/v1).
export var_chandra_ocr_vllm_api_base="${var_chandra_ocr_vllm_api_base:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/chandra-ocr-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Chandra OCR" would
# strip the space to chandraocr and miss the hyphenated slug).
NSAPP="chandra-ocr"
var_install="${NSAPP}-install"
color
catch_errors

CHANDRA_OCR_ENV_FILE="/opt/chandra-ocr/chandra-ocr.env"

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
# loopback tap defaults when unset or malformed. The viewer has no
# authentication, so a non-loopback HOST falls back to loopback for probes.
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
    port="18147"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18147"
  fi
  printf '%s\n' "$port"
}

# One bounded probe of the upstream viewer GET /info route. That route
# answers JSON (version/model_checkpoint/methods/defaults) without calling a
# vLLM server, so it is a local liveness probe only; OCR still requires a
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

# Roll the tap package back, relink the launchers, restart the previous
# version, and probe it. Used when an update fails after activation or when
# the updated service cannot restart/pass /info.
chandra_ocr_rollback_and_probe() {
  if tap_pkg_rollback chandra-ocr; then
    ln -sf /opt/chandra-ocr/current/bin/chandra /usr/local/bin/chandra
    ln -sf /opt/chandra-ocr/current/bin/chandra_app /usr/local/bin/chandra_app
    ln -sf /opt/chandra-ocr/current/bin/chandra_vllm /usr/local/bin/chandra_vllm
    systemctl restart chandra-ocr || true
    if chandra_ocr_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /info probe; check journalctl -u chandra-ocr"
    fi
  else
    msg_error "Rollback failed; check journalctl -u chandra-ocr"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/chandra-ocr/current && ! -x /opt/chandra-ocr/current/bin/chandra_app ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$CHANDRA_OCR_ENV_FILE" ]]; then
    msg_error "Chandra OCR env file ${CHANDRA_OCR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.12 builds; the launcher refuses any
  # other minor and resolves python3.12 from PATH. Fail before touching the
  # tap package when the runtime no longer matches; reinstall to reprovision.
  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (chandra-ocr-latest / chandra-ocr-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless the
  # operator preset TAP_RELEASE_BASE. The version is pinned (0.3.0, from
  # homebrew-tap pkg/packages.json) rather than "latest": the published
  # manifest uses the per-package "releases" schema (schema_version/package/
  # latest/releases), which tap-pkg latest resolution (packages//artifacts[])
  # cannot resolve, so a "latest" update would fail closed. Bump the pin
  # here when the tap publishes a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/chandra-ocr-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before=""
  current_before=$(readlink /opt/chandra-ocr/current 2>/dev/null || true)
  if ! tap_pkg_update chandra-ocr 0.3.0 "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/chandra-ocr/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      chandra_ocr_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/chandra-ocr/current/bin/chandra /usr/local/bin/chandra
  ln -sf /opt/chandra-ocr/current/bin/chandra_app /usr/local/bin/chandra_app
  ln -sf /opt/chandra-ocr/current/bin/chandra_vllm /usr/local/bin/chandra_vllm
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart chandra-ocr; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    chandra_ocr_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example a launcher regression or missing CPython). Probe GET /info
  # on loopback before reporting success; on failure roll back, restart the
  # previous version, and probe that too. The env file and var tree live
  # outside the versioned tap keg and are never touched by updates or
  # rollbacks: only the current symlink moves.
  if chandra_ocr_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /info probe on the updated package; rolling back"
  chandra_ocr_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Chandra OCR viewer (plain HTTP on the container loopback; the packaged viewer has NO authentication and no TLS listener): open port 18147 via your own TLS reverse proxy or SSH port forward.${CL}"
echo -e "${INFO}${YW} Inference is external: the default vllm method requires a reachable OpenAI-compatible vLLM server serving datalab-to/chandra-ocr-2. Configure VLLM_API_BASE, VLLM_API_KEY and VLLM_MODEL_NAME in /opt/chandra-ocr/chandra-ocr.env (mode 0600, never printed), then systemctl restart chandra-ocr. GET /info answers local liveness probes without a backend, but OCR uploads fail until a server is configured.${CL}"
echo -e "${INFO}${YW} Warning: the service binds loopback 127.0.0.1:18147 by default (CHANDRA_HOST/CHANDRA_PORT in the mode-0600 env file; the viewer has no auth). Do not expose the plain-HTTP bind raw; front public use with your TLS reverse proxy on the same host.${CL}"
echo -e "${INFO}${YW} Honest scope: the upstream hf extra (torch/torchvision/transformers/accelerate) is not bundled; chandra_vllm needs host Docker/Podman and an NVIDIA GPU and is not usable inside this unprivileged LXC. Licence: code Apache-2.0, model weights AI Pubs OpenRAIL-M, upstream states commercial self-hosting requires a licence.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback chandra-ocr && systemctl restart chandra-ocr${CL}"

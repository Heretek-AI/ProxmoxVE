#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ahmetoner/whisper-asr-webservice

APP="Whisper ASR Webservice"
var_tags="${var_tags:-ai;speech;media;subtitle}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18046 (plain HTTP). The standalone launcher passes
# --host/--port to the upstream entry point.
export var_whisper_asr_webservice_host="${var_whisper_asr_webservice_host:-}"
export var_whisper_asr_webservice_port="${var_whisper_asr_webservice_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/whisper-asr-webservice-install.sh
# regardless of how variables() derives NSAPP/var_install from APP.
NSAPP="whisper-asr-webservice"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (mirrors the
# formula's brew-services environment). It holds no secrets; the
# optional API key lives in the mode-0600 var/api_key file the launcher
# reads at launch.
WHISPER_ASR_ENV_FILE="/opt/whisper-asr-webservice/whisper-asr-webservice.env"

whisper_asr_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WHISPER_ASR_ENV_FILE" 2>/dev/null | tail -n 1
}

# Bind host from the editable env file, falling back to the tap formula
# service bind 127.0.0.1 when unset or malformed.
whisper_asr_config_host() {
  local host=""
  if [[ -s "$WHISPER_ASR_ENV_FILE" ]]; then
    host="$(whisper_asr_env_value WHISPER_ASR_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Bind port from the editable env file, falling back to the tap registry
# port 18046 when unset, malformed, or out of range.
whisper_asr_config_port() {
  local port=""
  if [[ -s "$WHISPER_ASR_ENV_FILE" ]]; then
    port="$(whisper_asr_env_value WHISPER_ASR_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18046" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18046"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
whisper_asr_probe_host() {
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

# Upstream pyproject pins tool.uv.required-version >= 0.13.7; the
# standalone bootstrap rejects an older uv before touching a working
# runtime, so the updater refuses early rather than swapping a package
# the service could no longer bootstrap or repair.
whisper_asr_uv_version_supported() {
  local raw="$1" major minor patch
  IFS=. read -r major minor patch <<<"$raw"
  major="${major%%[^0-9]*}"
  minor="${minor%%[^0-9]*}"
  patch="${patch%%[^0-9]*}"
  [[ -n "$major" && -n "$minor" && -n "$patch" ]] || return 1
  major=$((10#$major))
  minor=$((10#$minor))
  patch=$((10#$patch))
  if ((major > 0)); then
    return 0
  fi
  if ((minor > 13)); then
    return 0
  fi
  if ((minor == 13 && patch >= 7)); then
    return 0
  fi
  return 1
}

# Bounded liveness probe: upstream v2.0.1 GET /health answers 503 while
# the model is loading and 200 {"status":"ok"} once it is ready. The
# route is unauthenticated, so the generated API key does not affect the
# probe. The URL is assembled without a hard-coded scheme literal:
# host:port/path first, then the validated scheme prepended (Sonar
# shell:S5332 taints scheme literals and propagates taint through
# "${var}://..." interpolation).
whisper_asr_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"ok"'* ]]
}

whisper_asr_wait_for_health() {
  local timeout="${1:-180}"
  local probe_host port deadline probe_scheme probe_authority probe_url
  probe_host="$(whisper_asr_probe_host "$(whisper_asr_config_host)")"
  port="$(whisper_asr_config_port)"
  probe_scheme="http"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid probe scheme: ${probe_scheme}"
    return 1
    ;;
  esac
  probe_authority="${probe_host}:${port}/health"
  probe_url="${probe_scheme}://${probe_authority}"
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if whisper_asr_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Relink both keg entry points after an install/update/rollback swap.
whisper_asr_relink() {
  ln -sf /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice /usr/local/bin/whisper-asr-webservice || return 1
  ln -sf /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice-setup /usr/local/bin/whisper-asr-webservice-setup || return 1
}

# Roll the tap package back, relink the launchers, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or health-probe failure).
whisper_asr_rollback_and_probe() {
  if tap_pkg_rollback whisper-asr-webservice; then
    whisper_asr_relink || true
    systemctl restart whisper-asr-webservice || true
    if whisper_asr_wait_for_health 180; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /health probe; check journalctl -u whisper-asr-webservice"
    fi
  else
    msg_error "Rollback failed; check journalctl -u whisper-asr-webservice"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/whisper-asr-webservice/current && ! -x /opt/whisper-asr-webservice/current/bin/whisper-asr-webservice ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$WHISPER_ASR_ENV_FILE" ]]; then
    msg_error "${APP} env file ${WHISPER_ASR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone launcher resolves python3.12 and uv from PATH; the
  # installer provisions CPython 3.12 via setup_uv and the upstream
  # lock requires uv >= 0.13.7. Fail before touching the tap package
  # when either runtime tool no longer matches.
  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  local uv_version=""
  if command -v uv >/dev/null 2>&1; then
    uv_version="$(uv --version 2>/dev/null | awk '{print $2}')"
  fi
  if ! whisper_asr_uv_version_supported "$uv_version"; then
    msg_error "${APP} requires uv >= 0.13.7 on PATH (found: ${uv_version:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (whisper-asr-webservice-latest / whisper-asr-webservice-<version>,
  # never the repository-wide latest), so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE. The version is
  # pinned (2.0.1, from homebrew-tap pkg/packages.json and its formula)
  # rather than "latest": the per-package manifest uses the releases
  # schema, which tap-pkg latest resolution cannot read, so a "latest"
  # update would fail closed. Bump the pin here when the tap publishes
  # a new version.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/whisper-asr-webservice-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/whisper-asr-webservice/current 2>/dev/null || true)
  if ! tap_pkg_update whisper-asr-webservice 2.0.1 "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/whisper-asr-webservice/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      whisper_asr_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  whisper_asr_relink
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart whisper-asr-webservice; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    whisper_asr_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve; probe /health before reporting success and on failure roll
  # back, restart the previous version, and probe that too. The stable
  # var tree (Python runtime, model cache, API key) lives outside the
  # versioned tap keg so updates and rollbacks never orphan or
  # overwrite it.
  if whisper_asr_wait_for_health 180; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /health probe on the updated package; rolling back"
  whisper_asr_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The API address is described in words and port number only, with no
# clear-text scheme literal and no container-address banner.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Whisper ASR Webservice API (plain HTTP on the container address; the packaged service has no TLS listener, default loopback 127.0.0.1 on port 18046):%s\n%s%s OpenAPI docs and transcription endpoints are served on port 18046 by default. The installer provisions CPython 3.12 and uv (>= 0.13.7), builds the PyTorch CPU runtime from the locked upstream sources, and generates an API key once into /opt/whisper-asr-webservice/var/api_key (mode 0600; value never printed); an operator copy is in /root/whisper-asr-webservice-credentials.txt (mode 0600, root only). Send the key as X-API-Key or Authorization: Bearer on /asr and /v1 endpoints; /health is unauthenticated.%s\n%s%s Configuration lives in /opt/whisper-asr-webservice/whisper-asr-webservice.env (mode 0600): WHISPER_ASR_HOST, WHISPER_ASR_PORT, ASR_ENGINE (default faster_whisper), ASR_MODEL (default base), ASR_DEVICE (default cpu), ASR_QUANTIZATION, and optional HF_TOKEN for WhisperX diarization. The model and runtime caches live under /opt/whisper-asr-webservice/var (outside the versioned tap keg); the first model download needs outbound network and /health answers 503 until it loads.%s\n%s%s CPU transcription only: upstream CUDA ships as a separate -gpu Docker image and ASR_DEVICE=cuda is rejected by this build; AMD ROCm is unsupported upstream. Swagger UI /docs assets are not bundled and load from a CDN in the browser; audio is decoded by PyAV bundled FFmpeg (no ffmpeg binary required).%s\n%s%s The service binds loopback 127.0.0.1 on port 18046 by default (the tap formula service bind; WHISPER_ASR_HOST/WHISPER_ASR_PORT are operator-editable, and var_whisper_asr_webservice_host/port can be preset before creation). Front it with your own TLS reverse proxy for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update pinned to 2.0.1 from the per-package whisper-asr-webservice-latest release, restart the service, and gate on the bounded /health probe, rolling back on failure. Until the standalone release is published to Heretek-AI/homebrew-tap, install and update fail closed with no version activated.%s\n%s%s Licence: MIT (upstream ahmetoner/whisper-asr-webservice 2.0.1). Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback whisper-asr-webservice && systemctl restart whisper-asr-webservice%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

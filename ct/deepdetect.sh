#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jolibrain/deepdetect

APP="DeepDetect"
var_tags="${var_tags:-ai;inference;machine-learning}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_deepdetect_host / var_deepdetect_port before creating the
# container to change the bind; empty keeps the tap formula service bind
# loopback 127.0.0.1:18144 (plain HTTP reverse-proxy backend).
export var_deepdetect_host="${var_deepdetect_host:-}"
export var_deepdetect_port="${var_deepdetect_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/deepdetect-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="deepdetect"
var_install="${NSAPP}-install"
color
catch_errors

# DEEPDETECT_HOST/DEEPDETECT_PORT/DEEPDETECT_VAR live in the
# operator-editable service env file under /opt/deepdetect (outside the
# versioned tap keg), falling back to the tap formula bind
# 127.0.0.1:18144 when unset or malformed.
DEEPDETECT_ENV_FILE="/opt/deepdetect/deepdetect.env"

deepdetect_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$DEEPDETECT_ENV_FILE" 2>/dev/null | tail -n 1
}

deepdetect_config_host() {
  local host=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    host="$(deepdetect_env_value DEEPDETECT_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.-]*)
    host="127.0.0.1"
    ;;
  *)
    # Hostname / IPv4-literal characters pass through; the installer
    # validates the full dotted-quad shape.
    ;;
  esac
  printf '%s\n' "$host"
}

deepdetect_config_port() {
  local port=""
  if [[ -s "$DEEPDETECT_ENV_FILE" ]]; then
    port="$(deepdetect_env_value DEEPDETECT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18144"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18144"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
deepdetect_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded probe of the DeepDetect facade /info route. The Python
# facade answers HTTP 200 with {"status":{"code":200,...},"head":
# {"method":"/info",...}}; upstream dede's /info also carries
# head.method "/info". Check the 200 status and the method/code tokens.
deepdetect_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"code":200'* && "$body" == *'"method":"/info"'* ]]
}

deepdetect_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(deepdetect_probe_host "$(deepdetect_config_host)")"
  port="$(deepdetect_config_port)"
  probe_url="http://${probe_host}:${port}/info"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if deepdetect_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Re-link the three launchers from the active tap keg after activation or
# rollback, restart the service, and probe the restored version.
deepdetect_rollback_and_probe() {
  if tap_pkg_rollback deepdetect; then
    ln -sf /opt/deepdetect/current/bin/deepdetect /usr/local/bin/deepdetect
    ln -sf /opt/deepdetect/current/bin/deepdetect-serve /usr/local/bin/deepdetect-serve
    ln -sf /opt/deepdetect/current/bin/deepdetect-setup /usr/local/bin/deepdetect-setup
    systemctl restart deepdetect || true
    if deepdetect_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /info probe; check journalctl -u deepdetect"
    fi
  else
    msg_error "Rollback failed; check journalctl -u deepdetect"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/deepdetect/current && ! -x /opt/deepdetect/current/bin/deepdetect-serve ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$DEEPDETECT_ENV_FILE" ]]; then
    msg_error "DeepDetect env file ${DEEPDETECT_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The relocated standalone launcher resolves bare python3.12 and uv
  # from PATH. Fail before touching the tap package when either runtime
  # tool is missing; reinstalling the LXC re-provisions them.
  if ! command -v python3.12 >/dev/null 2>&1; then
    msg_error "${APP} requires python3.12 on PATH (the first-run wheel is cp312); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1; then
    msg_error "${APP} requires uv on PATH (first-run Python venv bootstrap); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (deepdetect-latest / deepdetect-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/deepdetect-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.30.2":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json.
  local version="0.30.2"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/deepdetect/current 2>/dev/null || true)
  if ! tap_pkg_update deepdetect "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/deepdetect/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      deepdetect_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/deepdetect/current/bin/deepdetect /usr/local/bin/deepdetect
  ln -sf /opt/deepdetect/current/bin/deepdetect-serve /usr/local/bin/deepdetect-serve
  ln -sf /opt/deepdetect/current/bin/deepdetect-setup /usr/local/bin/deepdetect-setup
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart deepdetect; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    deepdetect_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a launcher/runtime mismatch). Probe /info before
  # reporting success; on failure roll back, restart and probe.
  if deepdetect_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /info probe on the updated package; rolling back"
  deepdetect_rollback_and_probe
  exit 1
}

start
build_container
description

# Scheme-less dashboard line on purpose (the packaged service binds
# loopback plain HTTP; the line above says so). Colour vars as %s args,
# reset hoisted once, single printf -v (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s DeepDetect HTTP facade (plain HTTP on the container address; the packaged service has no TLS listener):%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s%s%s:%s%s\n' \
  "${_cs_footer}" "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "18144" "${CL_RESET}"
printf -v _cs_footer '%s%s%s The service binds loopback 127.0.0.1:18144 by default (DEEPDETECT_HOST/DEEPDETECT_PORT in /opt/deepdetect/deepdetect.env, mode 0600). Front the port with your own TLS reverse proxy for LAN or public use; the API has no authentication. Do not expose the plain-HTTP bind raw to the internet.%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s The runtime is the official deepdetect-cpu 0.30.2 Python wheel + PyTorch CPU in a Python 3.12 venv under /opt/deepdetect/var/deepdetect (deepdetect CLI, deepdetect-setup, and a loopback HTTP facade over the embedded runtime). Upstream C++ dede remains Docker-only. Models and datasets are operator-supplied on local disk (convenience directory /opt/deepdetect/models); nothing is bundled and there is no database.%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
printf -v _cs_footer '%s%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback deepdetect && systemctl restart deepdetect%s\n' \
  "${_cs_footer}" "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

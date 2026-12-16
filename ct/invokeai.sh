#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/invoke-ai/InvokeAI

APP="InvokeAI"
var_tags="${var_tags:-ai;image-generation;video-generation}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18122 (plain HTTP; put a TLS reverse proxy in front).
export var_invokeai_host="${var_invokeai_host:-}"
export var_invokeai_port="${var_invokeai_port:-}"
# Optional torch backend override (default cpu; cu130, xpu and rocm7.2
# require operator-supplied host drivers and device passthrough).
export var_invokeai_torch_backend="${var_invokeai_torch_backend:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/invokeai-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="invokeai"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service environment file (operator-editable, mode 0600), holding
# the bind/backend and the stable INVOKEAI_VAR runtime root. The health
# probe port is read back from it with 18122 as the fallback when unset
# or malformed.
INVOKEAI_ENV_FILE="/opt/invokeai/invokeai.env"

invokeai_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$INVOKEAI_ENV_FILE" 2>/dev/null | tail -n 1
}

invokeai_config_host() {
  local host=""
  if [[ -s "$INVOKEAI_ENV_FILE" ]]; then
    host="$(invokeai_env_value INVOKEAI_HOST)"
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

invokeai_config_port() {
  local port=""
  if [[ -s "$INVOKEAI_ENV_FILE" ]]; then
    port="$(invokeai_env_value INVOKEAI_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18122"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18122"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
invokeai_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream public app-version route
# (invokeai/app/api/routers/app_info.py, mounted at /api, prefix
# /v1/app: GET /api/v1/app/version returns HTTP 200 JSON
# {"version":"<version>"} without authentication). The probe checks
# both the 200 status and the version token in the body.
invokeai_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"version"'* ]]
}

invokeai_wait_for_health() {
  local probe_host host port deadline probe_url
  host="$(invokeai_config_host)"
  port="$(invokeai_config_port)"
  probe_host="$(invokeai_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" || "$probe_host" == "localhost" ]]; then
    probe_url="http://127.0.0.1:${port}/api/v1/app/version"
  else
    # Scheme-less for a specific LAN bind: curl defaults to plain HTTP
    # and avoids an http:// literal with a variable remote host.
    probe_url="${probe_host}:${port}/api/v1/app/version"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if invokeai_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the tap launcher's first-run runtime setup under the service env
# file (INVOKEAI_VAR/INVOKEAI_TORCH_BACKEND). The setup log lives at
# $INVOKEAI_VAR/<backend>/setup.log; never prints any env values.
invokeai_run_setup() {
  if [[ ! -s "$INVOKEAI_ENV_FILE" ]]; then
    msg_error "InvokeAI env file ${INVOKEAI_ENV_FILE} not found; reinstall ${APP}."
    return 1
  fi
  (
    set -a
    # shellcheck source=/dev/null
    source "$INVOKEAI_ENV_FILE"
    set +a
    /usr/local/bin/invokeai-setup --quiet
  )
}

# Roll the tap package back, relink the launchers, re-provision the
# rolled-back runtime (a failed update may have replaced its venv/state),
# restart the previous version and probe it.
invokeai_rollback_and_probe() {
  if tap_pkg_rollback invokeai; then
    ln -sf /opt/invokeai/current/bin/invokeai /usr/local/bin/invokeai 2>/dev/null || true
    ln -sf /opt/invokeai/current/bin/invokeai-web /usr/local/bin/invokeai-web 2>/dev/null || true
    ln -sf /opt/invokeai/current/bin/invokeai-setup /usr/local/bin/invokeai-setup 2>/dev/null || true
    if ! invokeai_run_setup; then
      msg_error "Runtime setup for the rolled-back ${APP} version failed; the service may not start"
    fi
    systemctl restart invokeai || true
    if invokeai_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/v1/app/version probe; check journalctl -u invokeai"
    fi
  else
    msg_error "Rollback failed; check journalctl -u invokeai"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/invokeai/current && ! -x /opt/invokeai/current/bin/invokeai-web ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$INVOKEAI_ENV_FILE" ]]; then
    msg_error "InvokeAI env file ${INVOKEAI_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone launcher resolves python3.12 and uv from PATH; fail
  # before touching the tap package when either is missing so the update
  # cannot activate a package that cannot bootstrap its runtime.
  local python_minor="" py_ok=0 uv_ok=0
  if command -v python3.12 >/dev/null 2>&1; then
    py_ok=1
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$py_ok" -ne 1 || "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if command -v uv >/dev/null 2>&1; then
    uv_ok=1
  fi
  if [[ "$uv_ok" -ne 1 ]]; then
    msg_error "${APP} requires uv on PATH (missing); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (invokeai-latest / invokeai-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/invokeai-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # Exact pinned version: the per-package release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"releases":{...}}), which
  # tap-pkg's latest resolution (packages//artifacts[]) cannot read and
  # would fail closed. Keep the pin in step with homebrew-tap
  # pkg/packages.json when bumping.
  local version="7.0.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/invokeai/current 2>/dev/null || true)
  if ! tap_pkg_update invokeai "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/invokeai/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      invokeai_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/invokeai/current/bin/invokeai /usr/local/bin/invokeai
  ln -sf /opt/invokeai/current/bin/invokeai-web /usr/local/bin/invokeai-web
  ln -sf /opt/invokeai/current/bin/invokeai-setup /usr/local/bin/invokeai-setup
  msg_ok "Updated ${APP} package"

  msg_info "Re-provisioning the InvokeAI runtime for the updated package"
  systemctl stop invokeai || true
  if ! invokeai_run_setup; then
    msg_error "Runtime setup failed on the updated package; rolling back"
    invokeai_rollback_and_probe
    exit 1
  fi
  msg_ok "InvokeAI runtime ready"

  msg_info "Restarting Service"
  if ! systemctl restart invokeai; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    invokeai_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a torch backend mismatch or a missing host library).
  # Probe the app-version route before reporting success; on failure roll
  # back, relink, restart and probe the previous version too.
  if invokeai_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/v1/app/version probe on the updated package; rolling back"
  invokeai_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s InvokeAI web UI (plain HTTP on the container address; uvicorn has no TLS listener configured by default):%s\n%s%s%s%s:18122%s\n%s%s Service environment and settings: /opt/invokeai/invokeai.env (mode 0600); model/data root: /opt/invokeai/var/invokeai/data (INVOKEAI_ROOT, outside the versioned tap keg).%s\n%s%s No default application credentials: open the UI on first run and complete "Set up Invoke" to create the administrator account (multiuser auth is enabled by default). Create that account before changing the bind away from loopback.%s\n%s%s The service binds loopback 127.0.0.1:18122 by default (the tap formula service bind; INVOKEAI_HOST/INVOKEAI_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Torch backend defaults to cpu. PRESET var_invokeai_torch_backend (or INVOKEAI_TORCH_BACKEND) before creating the container only if you need cu130, xpu or rocm7.2 and have supplied the matching host driver and device passthrough yourself; this LXC does not configure GPU passthrough, and upstream ROCm 10 target-specific kernel builds are not automated.%s\n%s%s Models are not bundled: download/install them into /opt/invokeai/var/invokeai/data/models from the UI or CLI. The default database is SQLite under that data tree (no external database runs in this container); optional external MySQL requires the upstream mysql extra, which is not installed. Back up /opt/invokeai/var/invokeai together with /opt/invokeai/invokeai.env.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 7.0.0 (the per-package invokeai-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; the pin is kept in step with homebrew-tap pkg/packages.json), re-run the first-run runtime setup for the swapped keg, restart the service, and gate on the bounded /api/v1/app/version probe, rolling back to the previous version when setup, restart, or probe fails.%s\n%s%s Licence: Apache-2.0 (application code); packaged LICENSE-* model-component terms and any downloaded model weights keep their own upstream licences.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback invokeai && invokeai-setup --quiet && systemctl restart invokeai%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

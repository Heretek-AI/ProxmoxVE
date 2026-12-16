#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pluja/anysub

APP="Whishper"
var_tags="${var_tags:-media;ai;transcription}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps the tap formula service bind loopback 127.0.0.1:18016
# (plain HTTP). Set var_whishper_host / var_whishper_port before
# creating the container to override it (put a TLS reverse proxy in
# front first: the packaged SvelteKit server has no TLS listener).
export var_whishper_host="${var_whishper_host:-}"
export var_whishper_port="${var_whishper_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/whishper-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="whishper"
var_install="${NSAPP}-install"
color
catch_errors

# Stable runtime settings outside the versioned tap keg: the env file
# (mode 0600), runtime/data tree and service user are shared with the
# installer and survive current symlink swaps.
WHISHPER_USER="whishper"
WHISHPER_VAR_DIR="/opt/whishper/var/whishper"
WHISHPER_ENV_FILE="/opt/whishper/whishper.env"

# Read one KEY from the per-service env file without printing values
# to the terminal.
whishper_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WHISHPER_ENV_FILE" 2>/dev/null | tail -n 1
}

# WHISHPER_HOST/PORT from the env file (operator-editable after
# install), falling back to the tap formula loopback bind
# 127.0.0.1:18016 when unset or malformed.
whishper_env_host() {
  local host=""
  if [[ -s "$WHISHPER_ENV_FILE" ]]; then
    host="$(whishper_env_value WHISHPER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

whishper_env_port() {
  local port=""
  if [[ -s "$WHISHPER_ENV_FILE" ]]; then
    port="$(whishper_env_value WHISHPER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18016" ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18016"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
whishper_probe_host() {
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

# One bounded probe of the upstream health route. In upstream 4.4.0
# (apps/web/src/routes/api/health/+server.ts) GET /api/health runs
# select 1 against the SQLite database and answers HTTP 200 with
# JSON {"status":"ok"}, or HTTP 503 {"status":"unavailable"} when the
# database query fails. The probe checks both the 200 status and the
# status/ok tokens in the body.
whishper_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

whishper_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(whishper_probe_host "$(whishper_env_host)")"
  port="$(whishper_env_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if whishper_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Relink every packaged launcher outside the versioned keg.
whishper_link_bins() {
  local name
  for name in whishper whishper-serve whishper-worker whishper-setup; do
    ln -sf "/opt/whishper/current/bin/${name}" "/usr/local/bin/${name}"
  done
}

# Run the packaged first-run runtime setup as the unprivileged service
# user (never as root: the formula's root refusal is relaxed only for
# standalone kegs, and the runtime tree belongs to the whishper user).
# WHISHPER_VAR is pinned to the stable tree outside the versioned keg;
# WHISHPER_HOST/PORT mirror the editable env file.
whishper_run_setup() {
  local host port
  host="$(whishper_env_host)"
  port="$(whishper_env_port)"
  runuser -u "$WHISHPER_USER" -- env \
    HOME=/opt/whishper/var/whishper \
    PATH="/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin" \
    WHISHPER_VAR=/opt/whishper/var/whishper \
    WHISHPER_HOST="$host" \
    WHISHPER_PORT="$port" \
    ANYSUB_DEVICE=cpu \
    /opt/whishper/current/bin/whishper-setup
}

# Stop the service (releasing its shared runtime lock), roll the tap
# package back, re-assert the previous version's runtime metadata
# (var/cpu/state.json is shared across versions and may name the failed
# update's runtime id), restart and probe. Used whenever an update
# fails after the current swap.
whishper_rollback_and_probe() {
  systemctl stop whishper || true
  if tap_pkg_rollback whishper; then
    whishper_link_bins
    if ! whishper_run_setup; then
      msg_error "Rollback runtime setup failed; check ${WHISHPER_VAR_DIR}/cpu/setup.log"
    fi
    systemctl restart whishper || true
    if whishper_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u whishper"
    fi
  else
    msg_error "Rollback failed; check journalctl -u whishper"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/whishper/current && ! -x /opt/whishper/current/bin/whishper ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$WHISHPER_ENV_FILE" ]]; then
    msg_error "Whishper env file ${WHISHPER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! id -u "$WHISHPER_USER" >/dev/null 2>&1; then
    msg_error "Whishper service user ${WHISHPER_USER} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged SvelteKit/better-sqlite3 build runs on Node 24 and the
  # worker venv on CPython 3.12; the standalone launcher resolves node,
  # python3.12, uv and ffmpeg from PATH. Fail before touching the tap
  # package when a runtime no longer matches; reinstalling the LXC
  # re-provisions it.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  local python_minor=""
  if command -v python3.12 >/dev/null 2>&1; then
    python_minor="$(python3.12 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.12" ]]; then
    msg_error "${APP} requires CPython 3.12 on PATH as python3.12 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi
  if ! command -v uv >/dev/null 2>&1; then
    msg_error "uv not found on PATH; the standalone first-run runtime setup needs it. Reinstall ${APP}."
    exit 1
  fi
  if ! command -v ffmpeg >/dev/null 2>&1; then
    msg_error "ffmpeg not found on PATH; the standalone worker needs it for media decoding. Reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (whishper-latest / whishper-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/whishper-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"4.4.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="4.4.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/whishper/current 2>/dev/null || true)
  if ! tap_pkg_update whishper "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/whishper/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      whishper_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  whishper_link_bins
  msg_ok "Updated ${APP} package"

  # The shared var/cpu runtime metadata is keyed to the package
  # version, so a new tap version re-runs the uv PyTorch setup (about
  # 2 GiB; outbound HTTPS required once, or cached under
  # var/cpu/cache/uv). Stop the service first: a running whishper holds
  # the shared runtime lock for its lifetime. The var tree itself
  # (database, media data, models, uv cache) is never touched.
  msg_info "Stopping Service"
  if ! systemctl stop whishper; then
    msg_error "Failed to stop ${APP} before runtime setup; rolling back"
    whishper_rollback_and_probe
    exit 1
  fi
  msg_ok "Stopped Service"

  msg_info "Refreshing ${APP} Python/PyTorch runtime as ${WHISHPER_USER} (outbound network required once if the runtime version changed)"
  if ! whishper_run_setup; then
    msg_error "Runtime setup failed on the updated package; rolling back"
    whishper_rollback_and_probe
    exit 1
  fi
  msg_ok "Whishper runtime ready"

  msg_info "Restarting Service"
  if ! systemctl restart whishper; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    whishper_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing Node/Python dependency). Probe the
  # database-backed /api/health route before reporting success; on
  # failure roll back, restart the previous version, and probe that too.
  if whishper_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  whishper_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Whishper web UI and local transcription worker (plain HTTP on the container address; the packaged SvelteKit server has no TLS listener):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18016${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18016 by default (the tap registry port; the tap formula service bind). For LAN or public use set WHISHPER_HOST/WHISHPER_PORT in /opt/whishper/whishper.env (mode 0600), put your own TLS reverse proxy in front, and restart: systemctl restart whishper.${CL}"
echo -e "${INFO}${YW} No default credentials are seeded: open /setup in the browser and enter the one-time setup code from journalctl -u whishper to create the owner account.${CL}"
echo -e "${INFO}${YW} The install script created the Python 3.12/WhisperX CPU runtime (PyTorch CPU wheels, about 2 GiB, outbound network once) under /opt/whishper/var/whishper/cpu, owned by the non-root whishper user. Transcription models (tiny..large-v3-turbo) download on first transcription via Administration > Transcription. CPU only: ANYSUB_DEVICE=cuda is rejected (upstream CUDA is a separate container image). Runtime data and the SQLite database live under /opt/whishper/var/whishper/app and survive updates.${CL}"
echo -e "${INFO}${YW} Licence: AGPL-3.0-only (upstream pluja/anysub). Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback whishper && systemctl restart whishper (the whishper service user re-runs the runtime setup if the version changed).${CL}"

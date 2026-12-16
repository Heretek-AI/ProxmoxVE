#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mscodemonkey/artwork-uploader-plex

APP="Artwork Uploader for Plex"
var_tags="${var_tags:-media;plex;artwork;automation}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_artwork_uploader_host / var_artwork_uploader_port before
# creating the container to change the bind; empty keeps the tap formula
# bind (loopback 127.0.0.1:18151, plain HTTP).
export var_artwork_uploader_host="${var_artwork_uploader_host:-}"
export var_artwork_uploader_port="${var_artwork_uploader_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/artwork-uploader-for-plex-install.sh
# regardless of how variables() derives NSAPP/var_install from APP
# ("Artwork Uploader for Plex" would strip spaces to artworkuploaderforplex).
NSAPP="artwork-uploader-for-plex"
var_install="${NSAPP}-install"
color
catch_errors

readonly AU_SLUG="artwork-uploader-for-plex"
readonly AU_DIR="/opt/artwork-uploader-for-plex"
readonly AU_VAR_DIR="${AU_DIR}/var/artwork-uploader-for-plex"
readonly AU_ENV_FILE="${AU_DIR}/artwork-uploader-for-plex.env"
readonly AU_BIN="/usr/local/bin/artwork-uploader-for-plex"
readonly AU_DEFAULT_HOST="127.0.0.1"
readonly AU_DEFAULT_PORT="18151"

au_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$AU_ENV_FILE" 2>/dev/null | tail -n 1
}

# ARTWORK_UPLOADER_HOST/PORT from the per-service env file
# (operator-editable), falling back to the tap formula bind
# loopback 127.0.0.1:18151 when unset or malformed.
au_config_host() {
  local host=""
  if [[ -s "$AU_ENV_FILE" ]]; then
    host="$(au_env_value ARTWORK_UPLOADER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9_.:-]*)
    host="$AU_DEFAULT_HOST"
    ;;
  *)
    # Valid bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

au_config_port() {
  local port=""
  if [[ -s "$AU_ENV_FILE" ]]; then
    port="$(au_env_value ARTWORK_UPLOADER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$AU_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$AU_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
au_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$AU_DEFAULT_HOST"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream health route. Upstream v1.7.0
# (web_routes.py health_report) answers GET /api/health publicly with
# HTTP 200 and JSON {"status":"healthy","timestamp":...,"version":"1.7.0"}
# even before Plex is configured. The probe checks both the 200 status
# and the status/healthy tokens in the body.
au_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"healthy"'* ]]
}

au_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(au_probe_host "$(au_config_host)")"
  port="$(au_config_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if au_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
au_rollback_and_probe() {
  if tap_pkg_rollback "$AU_SLUG"; then
    ln -sf "${AU_DIR}/current/bin/${AU_SLUG}" "$AU_BIN"
    systemctl restart "$AU_SLUG" || true
    if au_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u ${AU_SLUG}"
    fi
  else
    msg_error "Rollback failed; check journalctl -u ${AU_SLUG}"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "${AU_DIR}/current" && ! -x "${AU_DIR}/current/bin/${AU_SLUG}" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$AU_ENV_FILE" ]]; then
    msg_error "Artwork Uploader env file ${AU_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.14 builds (upstream Dockerfile
  # base); the launcher refuses any other minor and resolves python3.14
  # from PATH. Fail before touching the tap package when the runtime no
  # longer matches; reinstalling the LXC re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.14 >/dev/null 2>&1; then
    python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.14" ]]; then
    msg_error "${APP} requires CPython 3.14 on PATH as python3.14 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (artwork-uploader-for-plex-latest / -<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/artwork-uploader-for-plex-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.7.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="1.7.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink "${AU_DIR}/current" 2>/dev/null || true)
  if ! tap_pkg_update "$AU_SLUG" "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink "${AU_DIR}/current" 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      au_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf "${AU_DIR}/current/bin/${AU_SLUG}" "$AU_BIN"
  msg_ok "Updated ${APP} package"

  # Re-assert the persistent state tree outside the versioned keg; the
  # env file and config/config.json are preserved, never regenerated.
  mkdir -p "${AU_VAR_DIR}/config" "${AU_VAR_DIR}/bulk_imports" "${AU_VAR_DIR}/logs"
  chmod 700 "${AU_DIR}" "${AU_VAR_DIR}"
  [[ -f "${AU_VAR_DIR}/config/config.json" ]] && chmod 600 "${AU_VAR_DIR}/config/config.json"
  chmod 600 "$AU_ENV_FILE"

  msg_info "Restarting Service"
  if ! systemctl restart "$AU_SLUG"; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    au_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example the CPython minor no longer matching the packaged
  # wheels). Probe /api/health before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if au_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  au_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Artwork Uploader for Plex web UI (plain HTTP on the container address; the packaged service has no TLS listener):${CL}"
# Scheme-less on purpose: the service binds loopback 127.0.0.1:18151 in
# this install behind your own TLS reverse proxy, and a bare host keeps
# this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18151${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18151 by default (the tap formula bind). Open the web UI, go to Settings, and enter your external Plex base URL and token plus the TV/movie libraries; the server starts and /api/health answers before Plex is configured. Authentication is OFF upstream by default: enable Basic Auth or OIDC in Settings before exposing the service beyond loopback, and front public/LAN use with your own TLS reverse proxy.${CL}"
echo -e "${INFO}${YW} State lives under /opt/artwork-uploader-for-plex/var/artwork-uploader-for-plex (config/config.json mode 0600 holds the Plex token, OIDC secret, webhook token, auth hash and schedules; seed config/config.json is editable; bulk_imports/ and logs/ live beside it). The service env file /opt/artwork-uploader-for-plex/artwork-uploader-for-plex.env (mode 0600) holds ARTWORK_UPLOADER_HOST/PORT and ARTWORK_UPLOADER_VAR; apply edits with: systemctl restart artwork-uploader-for-plex${CL}"
echo -e "${INFO}${YW} Kometa: saving to the Kometa asset directory works with an operator path; Kometa auto-run needs the Docker CLI and a Docker daemon/socket running a Kometa container, which this package does not bundle. Plex local media assets mode needs filesystem access to the media folders; no Plex server or database is bundled.${CL}"
echo -e "${INFO}${YW} Logs: journalctl -u artwork-uploader-for-plex. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback artwork-uploader-for-plex && systemctl restart artwork-uploader-for-plex${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/plausible/analytics

APP="Plausible"
var_tags="${var_tags:-analytics;privacy;web}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_plausible_base_url to the public origin (for example
# https://analytics.example.com) before creating the container when the
# tracked sites and the dashboard use a public URL; empty seeds the
# loopback launcher default http://127.0.0.1:18131. BASE_URL is read at
# runtime by the Elixir release, so it can be changed later in the env
# file followed by a service restart.
export var_plausible_base_url="${var_plausible_base_url:-}"
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind
# loopback 127.0.0.1:18131 (plain HTTP).
export var_plausible_host="${var_plausible_host:-}"
export var_plausible_port="${var_plausible_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/plausible-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="plausible"
var_install="${NSAPP}-install"
color
catch_errors

# LISTEN_IP/HTTP_PORT from the per-service env file
# (operator-editable), falling back to the tap formula service bind
# loopback 127.0.0.1:18131 when unset or malformed.
PLAUSIBLE_ENV_FILE="/opt/plausible/plausible.env"

plausible_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PLAUSIBLE_ENV_FILE" 2>/dev/null | tail -n 1
}

plausible_env_host() {
  local host=""
  if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
    host="$(plausible_env_value LISTEN_IP)"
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

plausible_env_port() {
  local port=""
  if [[ -s "$PLAUSIBLE_ENV_FILE" ]]; then
    port="$(plausible_env_value HTTP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18131"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18131"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
plausible_probe_host() {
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

# Bounded liveness probe: upstream exposes GET /api/system/health/live
# returning HTTP 200 with {"ok":true} (liveness does not require the
# datastores; install/update run migrations against PostgreSQL and
# ClickHouse before starting the service). Any other result keeps the
# loop going until the deadline.
plausible_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto "=${probe_url%%://*}" --proto-redir "=${probe_url%%://*}" --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"ok"'* && "$body" == *'true'* ]]
}

plausible_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(plausible_probe_host "$(plausible_env_host)")"
  port="$(plausible_env_port)"
  local probe_scheme="${PLAUSIBLE_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid PLAUSIBLE_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/api/system/health/live"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if plausible_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (migrate, restart, or probe failure).
plausible_rollback_and_probe() {
  if tap_pkg_rollback plausible; then
    ln -sf /opt/plausible/current/bin/plausible /usr/local/bin/plausible
    systemctl restart plausible || true
    if plausible_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/system/health/live probe; check journalctl -u plausible"
    fi
  else
    msg_error "Rollback failed; check journalctl -u plausible"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/plausible/current && ! -x /opt/plausible/current/bin/plausible ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PLAUSIBLE_ENV_FILE" ]]; then
    msg_error "Plausible env file ${PLAUSIBLE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (plausible-latest / plausible-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/plausible-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.2.2":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.2.2"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/plausible/current 2>/dev/null || true)
  if ! tap_pkg_update plausible "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/plausible/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      plausible_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/plausible/current/bin/plausible /usr/local/bin/plausible
  msg_ok "Updated ${APP} package"

  msg_info "Running Plausible database migrations (plausible migrate)"
  # Migrations run against the stopped new version with the databases
  # still up: catch_errors stops only the app service, never the bundled
  # PostgreSQL or ClickHouse units.
  systemctl stop plausible || true
  if ! PLAUSIBLE_ENV_FILE="$PLAUSIBLE_ENV_FILE" /usr/local/bin/plausible migrate; then
    # Migrations are forward-only: a failed run may have applied some
    # migrations. Rolling the code back is best-effort; the migrated
    # schema stays readable by the previous version in the normal
    # additive case, and the probe below confirms it.
    msg_error "plausible migrate failed on the updated package; rolling back"
    plausible_rollback_and_probe
    exit 1
  fi
  msg_ok "Plausible database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart plausible; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    plausible_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example an OpenSSL 4 library/provider mismatch or a BEAM
  # boot error). Probe the liveness endpoint before reporting success;
  # on failure roll back, restart the previous version, and probe that
  # too.
  if plausible_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/system/health/live probe on the updated package; rolling back"
  plausible_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Plausible dashboard (plain HTTP on the container address; no TLS listener is configured):%s\n%s%s%shttp://%s:18131%s\n%s%s Service secrets and settings: /opt/plausible/plausible.env (mode 0600); operator copy with the generated credentials: /root/plausible-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 16 (plausible_db) and ClickHouse 24.12 (plausible_events_db) run in this container; generated passwords live only in the files above. Set BASE_URL in /opt/plausible/plausible.env to your public origin (https://... behind your TLS reverse proxy) before first use and restart the service; changing BASE_URL later needs a matching TLS proxy and restart.%s\n%s%s The service binds loopback 127.0.0.1:18131 by default (the tap formula service bind; LISTEN_IP/HTTP_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Open BASE_URL and create the first account: on first launch with no users registration is allowed even though DISABLE_REGISTRATION defaults to invite_only. After creating the admin, signups stay invite-only unless DISABLE_REGISTRATION is changed in the env file.%s\n%s%s Updates are pinned to the exact standalone package version (3.2.2) because the per-package plausible-latest release ships a releases-shaped manifest; migrations run after each package swap and a failed probe rolls back.%s\n%s%s Licence: Plausible Community Edition is AGPL-3.0-or-later (the tracker script is MIT). Review upstream terms before use.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback plausible && systemctl restart plausible%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

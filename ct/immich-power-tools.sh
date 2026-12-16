#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/immich-power-tools/immich-power-tools

APP="Immich Power Tools"
var_tags="${var_tags:-immich;photos;media;ai}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18058 (plain HTTP).
export var_immich_power_tools_host="${var_immich_power_tools_host:-}"
export var_immich_power_tools_port="${var_immich_power_tools_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/immich-power-tools-install.sh
# regardless of how variables() derives NSAPP/var_install from APP
# ("Immich Power Tools" would strip the spaces to immichpowertools and
# miss the hyphenated slug).
NSAPP="immich-power-tools"
var_install="${NSAPP}-install"
color
catch_errors

# IMMICH_POWER_TOOLS_HOSTNAME/PORT from the per-service env file
# (operator-editable), falling back to the tap formula service bind
# loopback 127.0.0.1:18058 when unset or malformed.
IMMICH_POWER_TOOLS_ENV_FILE="/opt/immich-power-tools/immich-power-tools.env"

immich_power_tools_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$IMMICH_POWER_TOOLS_ENV_FILE" 2>/dev/null | tail -n 1
}

immich_power_tools_config_host() {
  local host=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    host="$(immich_power_tools_env_value IMMICH_POWER_TOOLS_HOSTNAME)"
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

immich_power_tools_config_port() {
  local port=""
  if [[ -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    port="$(immich_power_tools_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18058"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18058"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
immich_power_tools_probe_host() {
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

# One bounded probe of the upstream health route. Upstream v0.26.0
# answers GET /api/health with HTTP 200 and JSON {"status":"healthy"}
# without querying the external Immich database (checked by the tap
# formula test), so this gates process liveness and SQLite boot.
immich_power_tools_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"healthy"'* ]]
}

immich_power_tools_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(immich_power_tools_probe_host "$(immich_power_tools_config_host)")"
  port="$(immich_power_tools_config_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if immich_power_tools_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
immich_power_tools_rollback_and_probe() {
  if tap_pkg_rollback immich-power-tools; then
    ln -sf /opt/immich-power-tools/current/bin/immich-power-tools /usr/local/bin/immich-power-tools
    systemctl restart immich-power-tools || true
    if immich_power_tools_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u immich-power-tools"
    fi
  else
    msg_error "Rollback failed; check journalctl -u immich-power-tools"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/immich-power-tools/current && ! -x /opt/immich-power-tools/current/bin/immich-power-tools ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$IMMICH_POWER_TOOLS_ENV_FILE" ]]; then
    msg_error "Immich Power Tools env file ${IMMICH_POWER_TOOLS_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1; then
    msg_error "${APP} requires Node.js on PATH; reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (immich-power-tools-latest / immich-power-tools-<version>,
  # never the repository-wide latest), so point tap-pkg at the rolling
  # tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/immich-power-tools-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.26.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json and Formula/immich-power-tools.rb.
  local version="0.26.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/immich-power-tools/current 2>/dev/null || true)
  if ! tap_pkg_update immich-power-tools "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/immich-power-tools/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      immich_power_tools_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/immich-power-tools/current/bin/immich-power-tools /usr/local/bin/immich-power-tools
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart immich-power-tools; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    immich_power_tools_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a bad Next.js build or missing native module).
  # Probe the upstream health route before reporting success; on
  # failure roll back, restart the previous version, and probe that too.
  if immich_power_tools_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  immich_power_tools_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Immich Power Tools dashboard (plain HTTP on the container address; the packaged Next.js server has no TLS listener configured):%s\n%s%s%s%s:18058%s\n%s%s Service settings and secrets: /opt/immich-power-tools/immich-power-tools.env (mode 0600); the JWT_SECRET was generated once and is never printed. An upstream variable reference is kept at /opt/immich-power-tools/immich-power-tools.env.sample (mode 0600).%s\n%s%s External requirements (not bundled): a reachable Immich server (3.0+ required by upstream v0.22.0+) at IMMICH_URL and direct PostgreSQL access to the Immich database (DB_USERNAME/DB_PASSWORD/DB_HOST/DB_PORT/DB_DATABASE_NAME). IMMICH_URL and the DB_* values are seeded as non-empty placeholders so the server boots and answers /api/health; replace them with your real Immich and PostgreSQL connection details and set IMMICH_API_KEY (all Immich permissions) as needed, then restart: systemctl restart immich-power-tools.%s\n%s%s Power Tools keeps its own SQLite state at /opt/immich-power-tools/var/app.db (mode 0700 directory; auto-migrated on boot, stores saved API keys unencrypted). It never migrates the Immich PostgreSQL schema. Back up app.db together with the env file and your Immich database.%s\n%s%s The service binds loopback 127.0.0.1:18058 by default (the tap formula service bind; set IMMICH_POWER_TOOLS_HOSTNAME/PORT in the env file or var_immich_power_tools_host/var_immich_power_tools_port before creating the container). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update pull the exact pinned tap version 0.26.0 through tap_pkg_update (the per-package immich-power-tools-latest release ships a releases-shaped manifest, so latest resolution fails closed), restart the service, gate on the bounded /api/health probe, and roll back to the previous version on failure. The env file and SQLite state live outside the versioned tap keg and survive upgrades.%s\n%s%s Licence: AGPL-3.0-only (upstream immich-power-tools/immich-power-tools). Review upstream terms before organisational use.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback immich-power-tools && systemctl restart immich-power-tools%s' \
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

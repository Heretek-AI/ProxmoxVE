#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/MISP/MISP

APP="MISP"
var_tags="${var_tags:-threat-intelligence;security;misp}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_misp_base_url to the public origin (for example
# https://misp.example.com) before creating the container so MISP builds
# links and API URLs for that origin; empty seeds the loopback default
# http://127.0.0.1:18141.
export var_misp_base_url="${var_misp_base_url:-}"
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18141 (plain HTTP).
export var_misp_host="${var_misp_host:-}"
export var_misp_port="${var_misp_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/misp-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="misp"
var_install="${NSAPP}-install"
color
catch_errors

# MISP_DB_HOST/MISP_PORT etc. live in the per-service env file outside the
# versioned tap keg, falling back to the tap registry bind 127.0.0.1:18141.
MISP_ENV_FILE="/opt/misp/misp.env"

misp_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$MISP_ENV_FILE" 2>/dev/null | tail -n 1
}

misp_config_host() {
  local host=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    host="$(misp_env_value MISP_HOST)"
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

misp_config_port() {
  local port=""
  if [[ -s "$MISP_ENV_FILE" ]]; then
    port="$(misp_env_value MISP_PORT)"
  fi
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    port="18141"
  else
    # Parse as decimal so leading zeros cannot be read as octal.
    port=$((10#$port))
    if ((port < 1 || port > 65535)); then
      port="18141"
    fi
  fi
  printf '%s\n' "$port"
}

# Bounded login-page probe: MISP answers GET /users/login with HTTP 200 once
# the PHP web app is serving (unauthenticated). Loopback/wildcard binds are
# probed on loopback; a specific LAN bind is probed scheme-less (curl
# defaults to plain HTTP; upstream has no TLS listener of its own).
misp_wait_for_login() {
  local host port deadline probe_url code
  host="$(misp_config_host)"
  port="$(misp_config_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_url="http://127.0.0.1:${port}/users/login"
    ;;
  *)
    probe_url="${host}:${port}/users/login"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run a command with the per-service env file sourced for that child only
# (never echoes the file's secrets).
misp_with_env() {
  (
    set -a
    # shellcheck source=/dev/null
    source "$MISP_ENV_FILE"
    set +a
    "$@"
  )
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap.
misp_rollback_and_probe() {
  if tap_pkg_rollback misp; then
    ln -sf /opt/misp/current/bin/misp /usr/local/bin/misp
    systemctl restart misp || true
    if misp_wait_for_login; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /users/login probe; check journalctl -u misp"
    fi
  else
    msg_error "Rollback failed; check journalctl -u misp"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/misp/current && ! -x /opt/misp/current/bin/misp ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$MISP_ENV_FILE" ]]; then
    msg_error "MISP env file ${MISP_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (misp-latest / misp-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE. Until the misp standalone artifact is
  # published this fails closed and leaves the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/misp-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts array,
  # but the per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,"releases":{...}}),
  # so "latest" fails closed. Keep the pin in step with homebrew-tap
  # pkg/packages.json; a newer tap build is picked up when this script's
  # pin is bumped.
  local version="3.0.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so a
  # failure before the swap leaves the running version untouched. Roll back
  # only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch or
  # verification failure.
  local current_before="" current_after="" current_changed=0
  current_before=$(readlink /opt/misp/current 2>/dev/null || true)
  if ! tap_pkg_update misp "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after=$(readlink /opt/misp/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      misp_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  current_after=$(readlink /opt/misp/current 2>/dev/null || true)
  if [[ "$current_after" != "$current_before" ]]; then
    current_changed=1
  fi
  ln -sf /opt/misp/current/bin/misp /usr/local/bin/misp
  if [[ ! -x /opt/misp/current/bin/misp ]]; then
    if [[ "$current_changed" -eq 1 ]]; then
      msg_error "Tap package activated but /opt/misp/current/bin/misp is missing or not executable; rolling back"
      misp_rollback_and_probe
    else
      msg_error "Tap package activated but /opt/misp/current/bin/misp is missing or not executable; current version unchanged by this attempt, not rolling back"
    fi
    exit 1
  fi
  msg_ok "Updated ${APP} package"

  msg_info "Stopping service and running MISP database migrations"
  systemctl stop misp || true
  if ! misp_with_env /usr/local/bin/misp migrate; then
    if [[ "$current_changed" -eq 1 ]]; then
      msg_error "MISP migrations (cake Admin runUpdates) failed on the updated package; rolling back"
      misp_rollback_and_probe
    else
      msg_error "MISP migrations (cake Admin runUpdates) failed on the updated package; current version unchanged by this attempt, not rolling back"
    fi
    exit 1
  fi
  msg_ok "MISP database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart misp; then
    if [[ "$current_changed" -eq 1 ]]; then
      msg_error "Failed to restart ${APP} on the updated package; rolling back"
      misp_rollback_and_probe
    else
      msg_error "Failed to restart ${APP} on the updated package; current version unchanged by this attempt, not rolling back"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example a missing PHP extension on the host). Probe the login
  # page before reporting success; on failure roll back, restart the
  # previous version, and probe that too.
  if misp_wait_for_login; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  if [[ "$current_changed" -eq 1 ]]; then
    msg_error "${APP} did not pass the /users/login probe on the updated package; rolling back"
    misp_rollback_and_probe
  else
    msg_error "${APP} did not pass the /users/login probe on the updated package; current version unchanged by this attempt, not rolling back"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} MISP login (plain HTTP on loopback inside the container; upstream has no TLS listener configured here):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18141/${CL}"
echo -e "${INFO}${YW} Service secrets and settings: /opt/misp/misp.env (mode 0600); operator copy with the generated admin/database credentials: /root/misp-credentials.txt (mode 0600, root only, never printed here). The seeded admin account is admin@admin.test; the generated password forces a change on first login.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user misp) and Redis caches MISP data; the generated database password lives only in the files above and is never regenerated over an existing env file.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18141 by default (the tap formula service bind; MISP_HOST/MISP_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; set MISP_SETTING_MISP__baseurl in the env file to that origin and restart MISP. Do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Background workers, Supervisor, GPG key generation, S/MIME/email, Python STIX modules and ZeroMQ are not bundled: MISP_SETTING_MISP__background_jobs defaults to false (synchronous mode). Taxonomies/warninglists/galaxies can be ingested later with: misp cake Admin updateJSON (slow; reads the bundled JSON data).${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback misp && systemctl restart misp${CL}"

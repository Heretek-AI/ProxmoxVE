#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/pentacent/keila

APP="Keila"
var_tags="${var_tags:-newsletter;email;marketing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_keila_url_host to the public hostname (for example
# newsletter.example.com) before creating the container; empty seeds
# the upstream default URL_HOST=localhost, which makes unsubscribe and
# form links point at localhost until changed in the env file.
export var_keila_url_host="${var_keila_url_host:-}"
# Optional listen port override, honoured by the ct and install scripts:
# empty keeps the tap registry port 18040. Keila has no host knob
# upstream (Phoenix http port only), so PORT binds all interfaces.
export var_keila_port="${var_keila_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/keila-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="keila"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg. It holds
# the database password, SECRET_KEY_BASE, and the seeded root account
# password, so it is mode 0600.
KEILA_ENV_FILE="/opt/keila/keila.env"
KEILA_DEFAULT_PORT="18040"
KEILA_PINNED_VERSION="0.40.2"
KEILA_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/keila-latest"
KEILA_CURRENT_BIN="/opt/keila/current/bin/keila"
KEILA_LINK_BIN="/usr/local/bin/keila"

keila_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KEILA_ENV_FILE" 2>/dev/null | tail -n 1
}

# PORT from the env file (operator-editable), falling back to the tap
# registry port 18040 when unset or malformed.
keila_env_port() {
  local port=""
  if [[ -s "$KEILA_ENV_FILE" ]]; then
    port="$(keila_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$KEILA_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KEILA_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# One bounded probe of the login page. Keila has no dedicated health
# endpoint; GET /auth/login answers HTTP 200 once Phoenix is serving
# and the database connection works.
keila_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

keila_wait_for_health() {
  local port deadline probe_url
  port="$(keila_env_port)"
  probe_url="http://127.0.0.1:${port}/auth/login"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if keila_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run a Keila release command (eval, migrate) with the env file loaded.
# Values are read without sourcing or eval so special characters in
# operator-edited SMTP passwords stay intact and are never printed.
keila_run_eval() {
  local expression="$1" line key value
  if [[ ! -s "$KEILA_ENV_FILE" ]]; then
    return 1
  fi
  (
    set -e
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
      '' | '#'*)
        continue
        ;;
      *=*)
        key="${line%%=*}"
        value="${line#*=}"
        ;;
      *)
        continue
        ;;
      esac
      case "$key" in
      [A-Za-z_][A-Za-z0-9_]*)
        export "${key}=${value}"
        ;;
      *)
        continue
        ;;
      esac
    done <"$KEILA_ENV_FILE"
    keila eval "$expression"
  )
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (migrate, restart, or probe failure).
keila_rollback_and_probe() {
  if tap_pkg_rollback keila; then
    ln -sf "$KEILA_CURRENT_BIN" "$KEILA_LINK_BIN"
    systemctl restart keila || true
    if keila_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /auth/login probe; check journalctl -u keila"
    fi
  else
    msg_error "Rollback failed; check journalctl -u keila"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/keila/current && ! -x "$KEILA_CURRENT_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$KEILA_ENV_FILE" ]]; then
    msg_error "Keila env file ${KEILA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (keila-latest / keila-<version>), so point tap-pkg at the
  # rolling tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="$KEILA_RELEASE_BASE"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.40.2":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="$KEILA_PINNED_VERSION"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/keila/current 2>/dev/null || true)
  if ! tap_pkg_update keila "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/keila/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      keila_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf "$KEILA_CURRENT_BIN" "$KEILA_LINK_BIN"
  msg_ok "Updated ${APP} package"

  msg_info "Running Keila database migrations (Keila.ReleaseTasks.migrate())"
  # Migrations run against the stopped new version with PostgreSQL still
  # up: catch_errors stops only the app service, never postgresql.
  systemctl stop keila || true
  if ! keila_run_eval "Keila.ReleaseTasks.migrate()"; then
    # Migrations are forward-only: a failed run may have applied some
    # migrations. Rolling the code back is best-effort; the migrated
    # schema stays compatible with the previous version in the normal
    # additive case, and the probe below confirms it.
    msg_error "Keila.ReleaseTasks.migrate() failed on the updated package; rolling back"
    keila_rollback_and_probe
    exit 1
  fi
  msg_ok "Keila database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart keila; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    keila_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a broken release). Probe the login page before
  # reporting success; on failure roll back, restart the previous
  # version, and probe that too.
  if keila_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /auth/login probe on the updated package; rolling back"
  keila_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Keila login (plain HTTP on the container address; upstream has no TLS listener):%s\n%s%s%s%s:18040/auth/login%s\n%s%s Service secrets and settings: /opt/keila/keila.env (mode 0600); operator copy with the seeded root account and generated password: /root/keila-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 16 runs in this container (database and user keila); the generated password lives only in the files above. The keg-local Keila.ReleaseTasks.init() was applied; updates run Keila.ReleaseTasks.migrate() automatically.%s\n%s%s The service binds ALL interfaces on port 18040 (upstream has no loopback-bind knob; PORT only). Do not expose it raw to the internet: front it with a TLS reverse proxy on your public hostname and a host firewall, and set URL_HOST (plus URL_SCHEMA/URL_PORT as needed) in the env file so unsubscribe and form links use the public URL.%s\n%s%s Replace the MAILER_SMTP_HOST, MAILER_SMTP_FROM_EMAIL, and MAILER_SMTP_PASSWORD placeholders in the env file with your real SMTP relay and sender settings, then restart the service (systemctl restart keila) before sending campaigns.%s\n%s%s Licence: AGPL-3.0-only. Updates pin exact version 0.40.2 (the per-package keila-latest manifest is releases-shaped, so latest resolution fails closed); bump the pin in step with homebrew-tap pkg/packages.json.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback keila && systemctl restart keila%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

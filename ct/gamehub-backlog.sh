#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/goncalojbsousa/gamehub-backlog

APP="GameHub Backlog"
var_tags="${var_tags:-gaming;media;nextjs}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18048 (plain HTTP).
export var_gamehub_backlog_host="${var_gamehub_backlog_host:-}"
export var_gamehub_backlog_port="${var_gamehub_backlog_port:-}"
# Set var_gamehub_backlog_url to the public origin (for example
# https://gamehub.example.com) before creating the container when a
# TLS reverse proxy fronts the service and OAuth callbacks use a public
# URL; empty seeds the loopback default http://127.0.0.1:18048.
export var_gamehub_backlog_url="${var_gamehub_backlog_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/gamehub-backlog-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="gamehub-backlog"
var_install="${NSAPP}-install"
color
catch_errors

# Exact version pinned to the tap formula / pkg/packages.json; the
# per-package gamehub-backlog-latest release ships a releases-shaped
# manifest, so tap_pkg_update must pass this exact version (resolving
# "latest" fails closed).
GAMEHUB_BACKLOG_PIN_VERSION="0.1.0.20260224-git196a9b8083a3"

# HOSTNAME/PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback
# 127.0.0.1:18048 when unset or malformed.
GAMEHUB_BACKLOG_ENV_FILE="/opt/gamehub-backlog/gamehub-backlog.env"

gamehub_backlog_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GAMEHUB_BACKLOG_ENV_FILE" 2>/dev/null | tail -n 1
}

gamehub_backlog_config_host() {
  local host=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    host="$(gamehub_backlog_env_value HOSTNAME)"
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

gamehub_backlog_config_port() {
  local port=""
  if [[ -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    port="$(gamehub_backlog_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18048"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18048"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
gamehub_backlog_probe_host() {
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

# One bounded probe of the Next.js standalone server root. The app
# answers / with a 2xx (or a 3xx redirect to sign-in/setup) once the
# server is serving; any other result keeps the wait loop going until
# the deadline. Database readiness is gated separately by the
# keg-local prisma migrate deploy that runs before the service starts.
gamehub_backlog_health_once() {
  local probe_url="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2* | 3*)
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

gamehub_backlog_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(gamehub_backlog_probe_host "$(gamehub_backlog_config_host)")"
  port="$(gamehub_backlog_config_port)"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if gamehub_backlog_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the keg-local Prisma migrations (idempotent). Reads DATABASE_URL
# literally from the env file (never sources or prints it) and uses the
# pinned schema + CLI staged in the tap keg. Re-run after upgrades.
gamehub_backlog_run_migrate() {
  local prisma_cli="/opt/gamehub-backlog/current/libexec/app/node_modules/prisma/build/index.js"
  local schema="/opt/gamehub-backlog/current/share/gamehub-backlog/prisma/schema.prisma"
  local database_url=""
  if [[ ! -s "$prisma_cli" ]]; then
    msg_error "Prisma CLI not found at ${prisma_cli}; the tap package did not stage it."
    return 1
  fi
  if [[ ! -s "$schema" ]]; then
    msg_error "Prisma schema not found at ${schema}; the tap package did not stage it."
    return 1
  fi
  database_url="$(gamehub_backlog_env_value DATABASE_URL)"
  if [[ -z "$database_url" ]]; then
    msg_error "DATABASE_URL is missing from ${GAMEHUB_BACKLOG_ENV_FILE}; reinstall ${APP}."
    return 1
  fi
  DATABASE_URL="$database_url" node "$prisma_cli" migrate deploy --schema "$schema"
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (migrate, restart, or probe failure).
gamehub_backlog_rollback_and_probe() {
  if tap_pkg_rollback gamehub-backlog; then
    ln -sf /opt/gamehub-backlog/current/bin/gamehub-backlog /usr/local/bin/gamehub-backlog
    systemctl restart gamehub-backlog || true
    if gamehub_backlog_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the / probe; check journalctl -u gamehub-backlog"
    fi
  else
    msg_error "Rollback failed; check journalctl -u gamehub-backlog"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/gamehub-backlog/current && ! -x /opt/gamehub-backlog/current/bin/gamehub-backlog ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$GAMEHUB_BACKLOG_ENV_FILE" ]]; then
    msg_error "GameHub Backlog env file ${GAMEHUB_BACKLOG_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (gamehub-backlog-latest / gamehub-backlog-<version>, never
  # the repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/gamehub-backlog-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"<version>":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="$GAMEHUB_BACKLOG_PIN_VERSION"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/gamehub-backlog/current 2>/dev/null || true)
  if ! tap_pkg_update gamehub-backlog "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/gamehub-backlog/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      gamehub_backlog_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/gamehub-backlog/current/bin/gamehub-backlog /usr/local/bin/gamehub-backlog
  msg_ok "Updated ${APP} package"

  msg_info "Running GameHub Backlog database migrations (prisma migrate deploy)"
  # Migrations run against the stopped new version with the database
  # still up: catch_errors stops only the app service, never PostgreSQL.
  systemctl stop gamehub-backlog || true
  if ! gamehub_backlog_run_migrate; then
    # Migrations are forward-only: a failed deploy may have applied
    # some migrations. Rolling the code back is best-effort; the
    # migrated schema stays compatible with the previous version in
    # the normal additive case, and the probe below confirms it.
    msg_error "prisma migrate deploy failed on the updated package; rolling back"
    gamehub_backlog_rollback_and_probe
    exit 1
  fi
  msg_ok "GameHub Backlog database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart gamehub-backlog; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    gamehub_backlog_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Next.js boot error on a bad build). Probe the
  # root route before reporting success; on failure roll back, restart
  # the previous version, and probe that too.
  if gamehub_backlog_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the / probe on the updated package; rolling back"
  gamehub_backlog_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s GameHub Backlog dashboard (plain HTTP on the container address; the packaged Next.js server has no TLS listener configured):%s\n%s%s%s%s:18048%s\n%s%s Service secrets and settings: /opt/gamehub-backlog/gamehub-backlog.env (mode 0600); operator copy with the generated credentials: /root/gamehub-backlog-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s Sign-in provider and IGDB values are seeded as placeholders (NEXTAUTH_STEAM_SECRET, IGDB_CLIENT, IGDB_CLIENT_SECRET); at least one complete sign-in provider must be configured before users can sign in. Replace them in the env file, then restart the service (systemctl restart gamehub-backlog). The generated database, auth, and salt secrets are real and preserved across reinstalls.%s\n%s%s PostgreSQL 16 runs in this container (database and user gamehub); the generated password lives only in the files above. The keg-local prisma migrate deploy has been applied; updates re-run it automatically.%s\n%s%s The service binds loopback 127.0.0.1:18048 by default (the tap formula service bind; HOSTNAME/PORT are operator-editable in the env file). Set NEXTAUTH_URL in the env file to your public origin and front the port with a TLS reverse proxy for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s The standalone package is pinned to exact version 0.1.0.20260224-git196a9b8083a3; both install and update fail closed until the gamehub-backlog standalone artifact is published to Heretek-AI/homebrew-tap (the per-package gamehub-backlog-latest release ships a releases-shaped manifest, so tap_pkg_update cannot resolve latest).%s\n%s%s Licence: MIT (upstream goncalojbsousa/gamehub-backlog). Game catalogue data comes from the IGDB API and requires Twitch developer credentials; without them the app shell serves but search and game pages cannot load data.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback gamehub-backlog && systemctl restart gamehub-backlog%s' \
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

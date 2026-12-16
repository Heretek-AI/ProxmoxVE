#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.com/esaqa/psono/psono-server

APP="Psono"
var_tags="${var_tags:-password;security;productivity}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18115 (plain HTTP; front it with a TLS reverse proxy for LAN
# or public use).
export var_psono_host="${var_psono_host:-}"
export var_psono_port="${var_psono_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/psono-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="psono"
var_install="${NSAPP}-install"
color
catch_errors

# PSONO_HOST/PSONO_PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback 127.0.0.1:18115
# when unset or malformed.
PSONO_ENV_FILE="/opt/psono/psono.env"

psono_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$PSONO_ENV_FILE" 2>/dev/null | tail -n 1
}

psono_env_host() {
  local host=""
  if [[ -s "$PSONO_ENV_FILE" ]]; then
    host="$(psono_env_value PSONO_HOST)"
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

psono_env_port() {
  local port=""
  if [[ -s "$PSONO_ENV_FILE" ]]; then
    port="$(psono_env_value PSONO_PORT)"
  fi
  case "$port" in
    '' | *[!0-9]*)
      port="18115"
      ;;
    *)
      # All-digit port passes through; the range check below applies.
      ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18115"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
psono_probe_host() {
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

# One bounded probe of the upstream health route. GET /healthcheck/
# answers HTTP 200 with JSON {"db_read":{"healthy":true},
# "db_sync":{"healthy":true},"time_sync":{"healthy":true},...} when the
# database answers, all migrations are applied (db_sync) and the clock
# check passes (HEALTHCHECK_TIME_SYNC_ENABLED is disabled in the env
# file so the probe does not depend on outbound NTP). Any other result
# (including HTTP 400 from an unhealthy database/migration state) keeps
# the loop going until the deadline.
psono_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"db_read"'* && "$body" == *'"db_sync"'* && "$body" == *'"healthy":true'* ]]
}

psono_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(psono_probe_host "$(psono_env_host)")"
  port="$(psono_env_port)"
  probe_url="http://${probe_host}:${port}/healthcheck/"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if psono_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run 'psono migrate' (manage.py presetup + migrate, idempotent) with the
# env file loaded verbatim: parse KEY=value lines and export each value
# without sourcing or evaluating shell code, so the bcrypt salt's dollar signs
# characters reach Psono unchanged. The launcher never prints secrets.
psono_run_migrations() {
  local launcher="$1"
  if [[ ! -x "$launcher" ]]; then
    msg_error "Psono launcher not found at ${launcher}; the tap package was not activated."
    return 1
  fi
  if [[ ! -s "$PSONO_ENV_FILE" ]]; then
    msg_error "Psono env file ${PSONO_ENV_FILE} not found; reinstall Psono."
    return 1
  fi
  (
    local key value line
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ -z "$line" || "$line" == \#* ]] && continue
      if [[ "$line" != *=* ]]; then
        printf 'psono: invalid line in %s (expected KEY=value)\n' "$PSONO_ENV_FILE" >&2
        exit 1
      fi
      key="${line%%=*}"
      value="${line#*=}"
      if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        printf 'psono: invalid variable name in %s: %s\n' "$PSONO_ENV_FILE" "$key" >&2
        exit 1
      fi
      export "$key=$value"
    done <"$PSONO_ENV_FILE"
    "$launcher" migrate
  )
}

# Roll the tap package back, relink the launcher, restart the previous
# version and probe it. Used when an update fails after the current swap
# (migration, restart, or probe failure).
psono_rollback_and_probe() {
  if tap_pkg_rollback psono; then
    ln -sf /opt/psono/current/bin/psono /usr/local/bin/psono
    systemctl restart psono || true
    if psono_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /healthcheck/ probe; check journalctl -u psono"
    fi
  else
    msg_error "Rollback failed; check journalctl -u psono"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/psono/current && ! -x /opt/psono/current/bin/psono ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$PSONO_ENV_FILE" ]]; then
    msg_error "Psono env file ${PSONO_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s /opt/psono/.psono_server/settings.yaml ]]; then
    msg_error "Psono settings file /opt/psono/.psono_server/settings.yaml not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels and compiled scrypt extension are CPython 3.14
  # builds; the launcher refuses any other minor and the standalone
  # launcher resolves python3.14 from PATH. Fail before touching the tap
  # package when the runtime no longer matches; reinstalling the LXC
  # re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.14 >/dev/null 2>&1; then
    python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.14" ]]; then
    msg_error "${APP} requires CPython 3.14 on PATH as python3.14 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (psono-latest / psono-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/psono-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{...}}), so resolving "latest" finds no entry and fails
  # closed. Keep the pin in step with homebrew-tap pkg/packages.json; a
  # newer tap build is picked up when this script's pin is bumped.
  local version="7.5.16"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/psono/current 2>/dev/null || true)
  if ! tap_pkg_update psono "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/psono/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      psono_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/psono/current/bin/psono /usr/local/bin/psono
  msg_ok "Updated ${APP} package"

  msg_info "Running Psono database migrations (presetup + migrate)"
  # Migrations run against the stopped new version with the database still
  # up: catch_errors stops only the app service, never PostgreSQL.
  systemctl stop psono || true
  if ! psono_run_migrations /opt/psono/current/bin/psono; then
    # Migrations are forward-only: a failed deploy may have applied some
    # migrations. Rolling the code back is best-effort; the migrated
    # schema stays compatible with the previous version in the normal
    # additive case, and the probe below confirms it.
    msg_error "Psono migrations failed on the updated package; rolling back"
    psono_rollback_and_probe
    exit 1
  fi
  msg_ok "Psono database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart psono; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    psono_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to serve
  # (for example a CPython minor mismatch or a bad migration). Probe the
  # upstream health route before reporting success; on failure roll back,
  # restart the previous version and probe that too.
  if psono_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /healthcheck/ probe on the updated package; rolling back"
  psono_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${INFO}${YW} ${APP} password-manager API server (Django/Daphne; plain HTTP on its bind/port inside the container; the web and admin clients are separate upstream projects and are not bundled):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18115/healthcheck/${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18115 by default (the tap formula service bind). For LAN or public use set PSONO_HOST/PSONO_PORT in /opt/psono/psono.env (mode 0600), put a TLS reverse proxy on your public hostname in front of it (the packaged Daphne server has no TLS listener), and restart: systemctl restart psono.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user 'psono'); the generated database password and Psono server secrets live only in /opt/psono/psono.env and /root/psono-credentials.txt (both mode 0600, root only) and are never printed. Preserve them across reinstall/upgrade: a new database password breaks the role, a new SECRET_KEY signs sessions out, and new PRIVATE_KEY/DB_SECRET/EMAIL_SECRET_SALT values cannot read existing stored data.${CL}"
echo -e "${INFO}${YW} The editable Psono settings file is /opt/psono/.psono_server/settings.yaml (mode 0600, seeded once from the keg sample). Edit HOST_URL, ALLOWED_DOMAINS, WEB_CLIENT_URL, EMAIL_* and other non-secret options there; /opt/psono/psono.env overrides the generated secrets, database URL, bind/port and health clock check. No user is seeded: register an account after configuring SMTP/WEB_CLIENT_URL, or bootstrap an active account with 'psono manage createuser <username> <password> <email>' (change the password afterwards).${CL}"
echo -e "${INFO}${YW} Updates pin the exact tap version 7.5.16 because the per-package psono-latest release ships a releases-shaped manifest that tap_pkg_update 'latest' resolution cannot read; bump the pin with homebrew-tap pkg/packages.json. Until the standalone psono artifact is published, install and update fail closed. Licence: Apache-2.0; bundled Python dependencies keep their own licences.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback psono && systemctl restart psono${CL}"

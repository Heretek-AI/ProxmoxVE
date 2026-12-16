#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/grimmory-tools/grimmory

APP="Grimmory"
var_tags="${var_tags:-books;library;ebooks}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18102 (plain HTTP).
export var_grimmory_host="${var_grimmory_host:-}"
export var_grimmory_port="${var_grimmory_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/grimmory-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="grimmory"
var_install="${NSAPP}-install"
color
catch_errors

GRIMMORY_DEFAULT_HOST="127.0.0.1"
GRIMMORY_DEFAULT_PORT="18102"
GRIMMORY_HEALTH_PATH="/api/v1/healthcheck"
GRIMMORY_ENV_FILE="/opt/grimmory/grimmory.env"

# Major version of the java on PATH (empty when java is missing or
# unparseable). Temurin prints e.g. openjdk version "25.0.1".
grimmory_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed non-secret keys below.
grimmory_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GRIMMORY_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_ADDRESS/SERVER_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
grimmory_env_host() {
  local host=""
  if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
    host="$(grimmory_env_value SERVER_ADDRESS)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GRIMMORY_DEFAULT_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

grimmory_env_port() {
  local port=""
  if [[ -s "$GRIMMORY_ENV_FILE" ]]; then
    port="$(grimmory_env_value SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GRIMMORY_DEFAULT_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$GRIMMORY_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
grimmory_probe_host() {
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

# One bounded probe of the upstream health route. In upstream
# v3.6.0 (HealthcheckController) GET /api/v1/healthcheck answers
# HTTP 200 with a JSON body carrying message "Pong" and nested
# data.status "UP"; the route is unauthenticated (SecurityConfig
# permitAll) and runs without querying the database.
grimmory_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"Pong"'* && "$body" == *'"UP"'* ]]
}

grimmory_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(grimmory_probe_host "$(grimmory_env_host)")"
  port="$(grimmory_env_port)"
  probe_url="http://${probe_host}:${port}${GRIMMORY_HEALTH_PATH}"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if grimmory_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
grimmory_rollback_and_probe() {
  if tap_pkg_rollback grimmory; then
    ln -sf /opt/grimmory/current/bin/grimmory /usr/local/bin/grimmory
    systemctl restart grimmory || true
    if grimmory_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the ${GRIMMORY_HEALTH_PATH} probe; check journalctl -u grimmory"
    fi
  else
    msg_error "Rollback failed; check journalctl -u grimmory"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/grimmory/current && ! -x /opt/grimmory/current/bin/grimmory ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$GRIMMORY_ENV_FILE" ]]; then
    msg_error "Grimmory env file ${GRIMMORY_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone package is the Grimmory fat jar plus its launcher;
  # it bundles no JRE and the launcher resolves java from PATH. The jar
  # is built with Java 25 (upstream minimum). Fail before touching the
  # tap package when the runtime no longer matches.
  local java_major=""
  java_major="$(grimmory_java_major)"
  if [[ -z "$java_major" ]] || ((java_major < 25)); then
    msg_error "${APP} requires Java 25 or newer on PATH (found: ${java_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (grimmory-latest / grimmory-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/grimmory-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.6.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.6.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/grimmory/current 2>/dev/null || true)
  if ! tap_pkg_update grimmory "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/grimmory/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      grimmory_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/grimmory/current/bin/grimmory /usr/local/bin/grimmory
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart grimmory; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    grimmory_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve; Flyway migrations embedded in the jar also run on startup.
  # Probe the health route before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if grimmory_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the ${GRIMMORY_HEALTH_PATH} probe on the updated package; rolling back"
  grimmory_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Grimmory dashboard (plain HTTP on the container address; the packaged Spring Boot server has no TLS listener configured):%s\n%s%s%s%s:18102%s\n%s%s Service configuration and database secrets: /opt/grimmory/grimmory.env (mode 0600); operator copy with the generated database password: /root/grimmory-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s First visit: open /setup in the browser to create the initial admin account. No default credentials are seeded.%s\n%s%s MariaDB runs in this container (database and user grimmory); Flyway migrations embedded in grimmory.jar run automatically on first start and updates. Back up the database together with /opt/grimmory/var (data, bookdrop, books).%s\n%s%s The service binds loopback 127.0.0.1:18102 by default (the tap formula service bind; SERVER_ADDRESS/SERVER_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Updates via /usr/bin/update use tap_pkg_update pinned to the exact version 3.6.0 because the per-package grimmory-latest release ships a releases-shaped manifest (the pin is kept in step with homebrew-tap pkg/packages.json). Until the grimmory standalone artifact is published, install and update fail closed with nothing activated.%s\n%s%s Optional tools: ffmpeg (ffprobe) is installed for audiobook chapter extraction; Kobo epub-to-kepub conversion additionally needs kepubify on PATH (not bundled by this installer).%s\n%s%s Licence: AGPL-3.0-only (upstream grimmory-tools/grimmory).%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback grimmory && systemctl restart grimmory%s' \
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

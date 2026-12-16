#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/eitchtee/WYGIWYH

APP="WYGIWYH"
var_tags="${var_tags:-finance;personal-finance}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_wygiwyh_host / var_wygiwyh_port before creating the container
# to change the bind from the tap formula loopback default
# 127.0.0.1:18116 (put a TLS reverse proxy in front first: the Django
# app speaks plain HTTP and has no TLS listener). Set
# var_wygiwyh_url to the public origin (for example
# https://finance.example.com) when a reverse proxy fronts the app so
# Django CSRF trusted origins and OAuth metadata use that external URL.
export var_wygiwyh_host="${var_wygiwyh_host:-}"
export var_wygiwyh_port="${var_wygiwyh_port:-}"
export var_wygiwyh_url="${var_wygiwyh_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/wygiwyh-install.sh.
NSAPP="wygiwyh"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file (operator-editable, mode 0600), falling
# back to the tap registry bind 127.0.0.1:18116 when unset or malformed.
readonly WYGIWYH_ENV_FILE="/opt/wygiwyh/wygiwyh.env"
readonly WYGIWYH_DEFAULT_HOST="127.0.0.1"
readonly WYGIWYH_DEFAULT_PORT="18116"

wygiwyh_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$WYGIWYH_ENV_FILE" 2>/dev/null | tail -n 1
}

wygiwyh_env_host() {
  local host=""
  if [[ -s "$WYGIWYH_ENV_FILE" ]]; then
    host="$(wygiwyh_env_value WYGIWYH_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$WYGIWYH_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

wygiwyh_env_port() {
  local port=""
  if [[ -s "$WYGIWYH_ENV_FILE" ]]; then
    port="$(wygiwyh_env_value WYGIWYH_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$WYGIWYH_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$WYGIWYH_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
wygiwyh_probe_host() {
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

# One bounded probe of the public login page (GET /login/ answers
# HTTP 200 with the page title "... :: WYGIWYH" in upstream 0.28.0).
wygiwyh_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"WYGIWYH"* ]]
}

wygiwyh_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(wygiwyh_probe_host "$(wygiwyh_env_host)")"
  port="$(wygiwyh_env_port)"
  probe_url="http://${probe_host}:${port}/login/"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if wygiwyh_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or health probe failure).
wygiwyh_rollback_and_probe() {
  if tap_pkg_rollback wygiwyh; then
    ln -sf /opt/wygiwyh/current/bin/wygiwyh /usr/local/bin/wygiwyh
    systemctl restart wygiwyh || true
    if wygiwyh_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /login/ probe; check journalctl -u wygiwyh"
    fi
  else
    msg_error "Rollback failed; check journalctl -u wygiwyh"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/wygiwyh/current && ! -x /opt/wygiwyh/current/bin/wygiwyh ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$WYGIWYH_ENV_FILE" ]]; then
    msg_error "WYGIWYH env file ${WYGIWYH_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels are CPython 3.14 builds (upstream
  # requires-python >=3.14), the launcher refuses other minors, and
  # the standalone launcher resolves python3.14 from PATH.
  local python_minor=""
  if command -v python3.14 >/dev/null 2>&1; then
    python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.14" ]]; then
    msg_error "${APP} requires CPython 3.14 on PATH as python3.14 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (wygiwyh-latest / wygiwyh-<version>, never the repository-
  # wide latest), so point tap-pkg at the rolling tag unless the
  # operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/wygiwyh-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"0.28.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json.
  local version="0.28.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/wygiwyh/current 2>/dev/null || true)
  if ! tap_pkg_update wygiwyh "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/wygiwyh/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      wygiwyh_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/wygiwyh/current/bin/wygiwyh /usr/local/bin/wygiwyh
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart wygiwyh; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    wygiwyh_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # The launcher runs migrations and setup commands at start before
  # gunicorn binds, so a probe failure means the new package or its
  # migration failed; roll back to the previous version and probe it.
  if wygiwyh_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /login/ probe on the updated package; rolling back"
  wygiwyh_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} WYGIWYH dashboard (plain HTTP on the container address; the packaged Django app has no TLS listener configured):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18116${CL}"
echo -e "${INFO}${YW} Service settings, generated secrets, and admin credentials: ${WYGIWYH_ENV_FILE} (mode 0600); operator copy with the generated credentials: /root/wygiwyh-credentials.txt (mode 0600, root only, never printed here).${CL}"
echo -e "${INFO}${YW} A superuser is seeded from ADMIN_EMAIL/ADMIN_PASSWORD on first start (the credentials are in the files above); log in at /login/ and change the password or remove the admin variables from the env file after first login.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user wygiwyh); the generated password lives only in the files above. The launcher runs Django migrations, setup_users, and setup_oauth on every service start.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18116 by default (the tap formula service bind; WYGIWYH_HOST/WYGIWYH_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use, set URL to that public origin and add the hostname to DJANGO_ALLOWED_HOSTS (set HTTPS_ENABLED=true when the proxy terminates TLS); do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update use tap_pkg_update with the exact pinned version 0.28.0 from the wygiwyh-latest release (the releases-shaped manifest makes tap_pkg_update latest fail closed; keep the pin in step with homebrew-tap pkg/packages.json), restart the service, and gate on the bounded /login/ probe, rolling back to the previous version when the probe fails.${CL}"
echo -e "${INFO}${YW} Licence: AGPL-3.0-only; review upstream terms before modifying or network-hosting the application.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback wygiwyh && systemctl restart wygiwyh${CL}"

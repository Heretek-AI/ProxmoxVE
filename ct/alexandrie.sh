#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Smaug6739/Alexandrie

APP="Alexandrie"
var_tags="${var_tags:-notes;markdown;knowledge-base}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_alexandrie_public_url to the public origin (for example
# https://notes.example.com) before creating the container when users
# reach the app through a reverse proxy; empty seeds the loopback
# launcher default http://127.0.0.1:18123 as FRONTEND_URL and
# NUXT_PUBLIC_BASE_URL (reset links, CORS, canonical metadata).
export var_alexandrie_public_url="${var_alexandrie_public_url:-}"
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind
# loopback 127.0.0.1:18123 (plain HTTP).
export var_alexandrie_host="${var_alexandrie_host:-}"
export var_alexandrie_port="${var_alexandrie_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/alexandrie-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="alexandrie"
var_install="${NSAPP}-install"
color
catch_errors

# HOST/PORT from the per-service env file (operator-editable), falling
# back to the tap formula service bind loopback 127.0.0.1:18123 when
# unset or malformed. The tap launcher keeps the Go backend on internal
# loopback 127.0.0.1:18201 and proxies /api/** same-origin to it.
ALEXANDRIE_ENV_FILE="/opt/alexandrie/alexandrie.env"

alexandrie_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ALEXANDRIE_ENV_FILE" 2>/dev/null | tail -n 1
}

alexandrie_config_host() {
  local host=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    host="$(alexandrie_env_value HOST)"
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

alexandrie_config_port() {
  local port=""
  if [[ -s "$ALEXANDRIE_ENV_FILE" ]]; then
    port="$(alexandrie_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18123"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18123"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
alexandrie_probe_host() {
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

# One bounded probe through the Nuxt same-origin /api proxy to the Go
# backend. Upstream has no dedicated health route; GET
# /api/auth/oidc/providers is handled by the backend and returns HTTP
# 404 with JSON {"status":"error","message":"OIDC is not configured"}
# when OIDC is not configured (the default), or HTTP 200 with a JSON
# status envelope when providers exist. Requiring one of those codes and
# a "status" body token proves both the frontend proxy and backend are
# serving.
alexandrie_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$body" == *'"status"'* ]] || return 1
  case "$code" in
  200 | 404) return 0 ;;
  *) return 1 ;;
  esac
}

alexandrie_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(alexandrie_probe_host "$(alexandrie_config_host)")"
  port="$(alexandrie_config_port)"
  probe_url="http://${probe_host}:${port}/api/auth/oidc/providers"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if alexandrie_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure). Note the backend migrates its MySQL
# schema on startup and upstream migrations are forward-only, so back up
# the database before updates.
alexandrie_rollback_and_probe() {
  if tap_pkg_rollback alexandrie; then
    ln -sf /opt/alexandrie/current/bin/alexandrie /usr/local/bin/alexandrie
    systemctl restart alexandrie || true
    if alexandrie_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check journalctl -u alexandrie"
    fi
  else
    msg_error "Rollback failed; check journalctl -u alexandrie"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/alexandrie/current && ! -x /opt/alexandrie/current/bin/alexandrie ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$ALEXANDRIE_ENV_FILE" ]]; then
    msg_error "Alexandrie env file ${ALEXANDRIE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged Nuxt server targets Node 26 (the upstream Dockerfile
  # pin); fail before touching the tap package when the runtime no
  # longer matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "26" ]]; then
    msg_error "${APP} requires Node 26.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (alexandrie-latest / alexandrie-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/alexandrie-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"8.14.4":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="8.14.4"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/alexandrie/current 2>/dev/null || true)
  if ! tap_pkg_update alexandrie "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/alexandrie/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      alexandrie_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/alexandrie/current/bin/alexandrie /usr/local/bin/alexandrie
  msg_ok "Updated ${APP} package"

  # The backend applies embedded golang-migrate migrations on startup;
  # no separate migrate command exists. Restart and probe the new
  # version before reporting success.
  msg_info "Restarting Service"
  if ! systemctl restart alexandrie; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    alexandrie_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if alexandrie_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/auth/oidc/providers probe on the updated package; rolling back"
  alexandrie_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Alexandrie notes UI (plain HTTP on the container address; the packaged Nuxt server has no TLS listener configured):%s\n%s%s%s%s:18123%s\n%s%s Service secrets and settings: /opt/alexandrie/alexandrie.env (mode 0600); operator copy with the generated credentials: /root/alexandrie-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s MySQL/MariaDB runs in this container (database and user alexandrie); the backend applies its embedded schema migrations on startup. No default account is seeded: register the first user at /signup on loopback, then optionally add that account ID (SELECT id, username FROM users;) to ADMIN_ACCOUNTS in the env file and restart to grant app admin.%s\n%s%s Optional S3-compatible object storage (upstream RustFS) is not bundled: uploads, avatars and ZIP import/export/backup stay disabled while MINIO_* is empty. Point MINIO_ENDPOINT/MINIO_PUBLIC_URL/MINIO_ACCESSKEY/MINIO_SECRETKEY/MINIO_BUCKET (and NUXT_PUBLIC_BASE_CDN) at an external S3 service and restart to enable media.%s\n%s%s The service binds loopback 127.0.0.1:18123 by default (the tap formula service bind; HOST/PORT are operator-editable in the env file). Set FRONTEND_URL/NUXT_PUBLIC_BASE_URL to your public origin and ALLOW_UNSECURE=false behind TLS; front the plain-HTTP bind with a TLS reverse proxy for LAN or public use.%s\n%s%s Updates are pinned to the exact tap version 8.14.4 because the per-package release manifest is releases-shaped (tap_pkg_update latest fails closed); bump the pin in this ct script when a newer tap build is published, and back up MySQL before updates because migrations are forward-only. Licence: MIT.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback alexandrie && systemctl restart alexandrie%s' \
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

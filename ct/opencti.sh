#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenCTI-Platform/opencti

APP="OpenCTI"
var_tags="${var_tags:-security;threat-intelligence;cti}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# OpenCTI's httpServer.listen(PORT) has no bind-host knob, so the
# platform listens on ALL interfaces on APP__PORT (plain HTTP); front
# it with your own TLS reverse proxy and/or firewall. var_opencti_host
# is the public hostname used to build APP__BASE_URL when
# var_opencti_base_url is empty; var_opencti_port overrides 18143.
export var_opencti_host="${var_opencti_host:-}"
export var_opencti_port="${var_opencti_port:-}"
export var_opencti_base_url="${var_opencti_base_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/opencti-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="opencti"
var_install="${NSAPP}-install"
color
catch_errors

# Stable per-service env file outside the versioned tap keg (mirrors
# the formula's brew-services opencti.env, but survives 'current'
# swaps). It holds the admin/encryption/dependency secrets, so it is
# mode 0600.
OPENCTI_ENV_FILE="/opt/opencti/opencti.env"

opencti_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENCTI_ENV_FILE" 2>/dev/null | tail -n 1
}

# APP__PORT from the env file (operator-editable after install),
# falling back to the tap registry port 18143 when unset or malformed.
opencti_env_port() {
  local port=""
  if [[ -s "$OPENCTI_ENV_FILE" ]]; then
    port="$(opencti_env_value APP__PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18143"
    ;;
  *)
    if [[ ${#port} -gt 5 ]]; then
      port="18143"
    elif ((10#$port < 1 || 10#$port > 65535)); then
      port="18143"
    else
      port=$((10#$port))
    fi
    ;;
  esac
  printf '%s\n' "$port"
}

# One bounded probe of the platform health route. GET /health with the
# configured APP__HEALTH_ACCESS_KEY answers HTTP 200 with
# {"status":"success"} once the platform is initialized and the health
# monitor reports Elasticsearch/S3/RabbitMQ/Redis healthy; a default
# ChangeMe or wrong key answers 401. Never prints the key.
opencti_health_once() {
  local port="$1" health_key probe_url probe code body
  health_key="$(opencti_env_value APP__HEALTH_ACCESS_KEY)"
  if [[ -z "$health_key" ]]; then
    return 1
  fi
  probe_url="http://127.0.0.1:${port}/health?health_access_key=${health_key}"
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"success"'* ]]
}

opencti_wait_for_health() {
  local deadline port
  deadline=$((SECONDS + 240))
  while ((SECONDS < deadline)); do
    port="$(opencti_env_port)"
    if opencti_health_once "$port"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink both launchers, restart the
# platform, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
opencti_rollback_and_probe() {
  if tap_pkg_rollback opencti; then
    ln -sf /opt/opencti/current/bin/opencti /usr/local/bin/opencti
    ln -sf /opt/opencti/current/bin/opencti-worker /usr/local/bin/opencti-worker
    systemctl restart opencti || true
    if opencti_wait_for_health; then
      if systemctl is-enabled -q opencti-worker 2>/dev/null; then
        systemctl restart opencti-worker || true
      fi
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /health probe; check journalctl -u opencti"
    fi
  else
    msg_error "Rollback failed; check journalctl -u opencti"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/opencti/current && ! -x /opt/opencti/current/bin/opencti ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$OPENCTI_ENV_FILE" ]]; then
    msg_error "OpenCTI env file ${OPENCTI_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone package's relaunched platform requires Node 24.x on
  # PATH (the tap node@24 runtime the package is built against); fail
  # before touching the tap package when the runtime no longer matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (opencti-latest / opencti-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/opencti-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"7.261215.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json.
  local version="7.261215.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before="" current_after="" activated="false"
  current_before=$(readlink /opt/opencti/current 2>/dev/null || true)
  if ! tap_pkg_update opencti "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after=$(readlink /opt/opencti/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      opencti_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  current_after=$(readlink /opt/opencti/current 2>/dev/null || true)
  if [[ "$current_after" != "$current_before" ]]; then
    activated="true"
  fi
  ln -sf /opt/opencti/current/bin/opencti /usr/local/bin/opencti
  ln -sf /opt/opencti/current/bin/opencti-worker /usr/local/bin/opencti-worker
  msg_ok "Updated ${APP} package"

  # The platform applies its own schema/data migrations on startup; the
  # env file and /opt/opencti/var/opencti live outside the versioned keg
  # and persist across the swap.
  msg_info "Restarting Service"
  if ! systemctl restart opencti; then
    if [[ "$activated" == "true" ]]; then
      msg_error "Failed to restart ${APP} on the updated package; rolling back"
      opencti_rollback_and_probe
    else
      msg_error "Failed to restart ${APP}; package version was already current, not rolling back"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing libpython3.13 or an app boot error).
  # Probe the platform /health route before reporting success; on
  # failure roll back only if this update activated a different
  # package, then restart the previous version and probe that too.
  if ! opencti_wait_for_health; then
    if [[ "$activated" == "true" ]]; then
      msg_error "${APP} did not pass the /health probe on the updated package; rolling back"
      opencti_rollback_and_probe
    else
      msg_error "${APP} did not pass the /health probe; package version was already current, not rolling back"
    fi
    exit 1
  fi

  if systemctl is-enabled -q opencti-worker 2>/dev/null; then
    if ! systemctl restart opencti-worker; then
      msg_error "Platform updated and healthy, but restarting the ${APP} worker failed; check journalctl -u opencti-worker"
      exit 1
    fi
  fi
  msg_ok "Updated successfully!"
  exit 0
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s OpenCTI dashboard (plain HTTP on the container address; the packaged platform has no TLS listener configured):%s\n%s%s%s%s:%s%s\n%s%s Initial admin credentials and secrets: /root/opencti-credentials.txt (mode 0600, root only) and /opt/opencti/opencti.env (mode 0600); never printed here. Change the generated admin password after first sign-in and keep the env file private.%s\n%s%s Managed backing services run loopback-only in this container: Elasticsearch 8 (127.0.0.1:9200), Redis (127.0.0.1:6379, password-protected), RabbitMQ (127.0.0.1:5672, management 127.0.0.1:15672, distribution 127.0.0.1:25672, epmd 127.0.0.1:4369), and Silo S3 (127.0.0.1:9000, console 127.0.0.1:9001). The opencti-worker service is enabled for connector/ingestion queues; connector images are not bundled.%s\n%s%s The platform binds ALL interfaces on APP__PORT (default 18143; upstream httpServer.listen has no bind-host knob) in plain HTTP. Set APP__BASE_URL in /opt/opencti/opencti.env to your public origin, front the port with your own TLS reverse proxy and/or firewall, and restart opencti; do not expose the plain-HTTP port raw to the internet.%s\n%s%s SMTP is disabled by default (SMTP__ENABLED=false); configure a relay and edit the env file, then restart opencti. OpenCTI Community Edition is Apache-2.0; Enterprise Edition features require a separate Filigran licence.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 7.261215.0 (the per-package opencti-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; keep the pin in step with homebrew-tap pkg/packages.json), relink the launchers, restart opencti, gate on the bounded /health probe, and roll back to the previous version on failure. Until the standalone opencti artifact is published, install and update fail closed.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback opencti && systemctl restart opencti; once the /health probe passes, run: systemctl is-enabled -q opencti-worker && systemctl restart opencti-worker%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${var_opencti_port:-18143}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

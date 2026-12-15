#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SunneV/OpenRegex

APP="OpenRegex"
var_tags="${var_tags:-regex;developer-tools;testing}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_openregex_host / var_openregex_port before creating the
# container to change the frontend bind/port from the loopback default
# 127.0.0.1:18021 (put a TLS reverse proxy in front first: the frontend
# itself speaks plain HTTP and has no TLS listener).
export var_openregex_host="${var_openregex_host:-}"
export var_openregex_port="${var_openregex_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/openregex-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("OpenRegex" would
# not survive lowercasing and hyphenation intact).
NSAPP="openregex"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service env file (operator-editable, mode 0600), falling back to
# the tap registry frontend port 18021 on loopback when a value is
# unset or malformed.
OPENREGEX_ENV_FILE="/opt/openregex/openregex.env"

openregex_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$OPENREGEX_ENV_FILE" 2>/dev/null | tail -n 1
}

openregex_env_port() {
  local port=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    port="$(openregex_env_value OPENREGEX_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18021" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18021"
  fi
  printf '%s\n' "$port"
}

openregex_env_host() {
  local host=""
  if [[ -s "$OPENREGEX_ENV_FILE" ]]; then
    host="$(openregex_env_value OPENREGEX_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="127.0.0.1" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
openregex_probe_host() {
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

# Bounded health probe: the frontend answers GET /api/health (proxied
# to the backend) with HTTP 200 once nginx and the backend are serving,
# but the body reports "degraded" while Redis is unreachable, so the
# body must report healthy; the Python worker must also have
# registered, which /api/engines shows as the python3.14_re engine.
# Any other result keeps the loop going until the deadline.
openregex_wait_for_health() {
  local host port probe_host deadline body engines
  host="$(openregex_env_host)"
  port="$(openregex_env_port)"
  probe_host="$(openregex_probe_host "$host")"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    body="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/health" 2>/dev/null || true)"
    case "$body" in
    *'"status": "healthy"'* | *'"status":"healthy"'*)
      engines="$(curl -fsS --connect-timeout 2 --max-time 5 "http://${probe_host}:${port}/api/engines" 2>/dev/null || true)"
      case "$engines" in
      *python3.14_re*) return 0 ;;
      *)
        # Backend and Redis are up but the Python worker has not
        # registered yet; keep probing until it does or we time out.
        ;;
      esac
      ;;
    *)
      # Not healthy yet (still starting, or Redis degraded).
      ;;
    esac
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/openregex/current && ! -x /opt/openregex/current/bin/openregex ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The packaged wheels (pydantic-core, regex) are CPython 3.14 builds
  # (upstream's requires-python floor); the launcher refuses any other
  # minor, and the standalone launcher resolves python3.14 from PATH.
  # Fail before touching the tap package when the runtime no longer
  # matches; reinstalling the LXC re-provisions it via setup_uv.
  local python_minor=""
  if command -v python3.14 >/dev/null 2>&1; then
    python_minor="$(python3.14 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || true)"
  fi
  if [[ "$python_minor" != "3.14" ]]; then
    msg_error "${APP} requires CPython 3.14 on PATH as python3.14 (found: ${python_minor:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (openregex-latest / openregex-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the openregex
  # standalone artifact is published this fails closed and leaves the
  # running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/openregex-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps 'current' after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed 'current'; an unconditional
  # rollback would silently downgrade to '.previous' on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/openregex/current 2>/dev/null || true)
  if ! tap_pkg_update openregex latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/openregex/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback openregex || msg_error "Rollback failed"
      ln -sf /opt/openregex/current/bin/openregex /usr/local/bin/openregex 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/openregex/current/bin/openregex /usr/local/bin/openregex
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart openregex; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback openregex; then
      ln -sf /opt/openregex/current/bin/openregex /usr/local/bin/openregex
      systemctl restart openregex || true
    else
      msg_error "Rollback failed; check journalctl -u openregex"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example the CPython minor no longer matching the
  # packaged wheels). Probe health + worker registration before
  # reporting success; on failure roll back, restart the previous
  # version, and probe that too.
  if openregex_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health + /api/engines probe on the updated package; rolling back"
  if tap_pkg_rollback openregex; then
    ln -sf /opt/openregex/current/bin/openregex /usr/local/bin/openregex
    systemctl restart openregex || true
    if openregex_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check journalctl -u openregex"
    fi
  else
    msg_error "Rollback failed; check journalctl -u openregex"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenRegex frontend (nginx, plain HTTP; proxies /api to the backend):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18021/api/health${CL}"
echo -e "${INFO}${YW} The frontend binds loopback 127.0.0.1:18021 by default (the tap registry port). For LAN use, set OPENREGEX_HOST/OPENREGEX_PORT in /opt/openregex/openregex.env (mode 0600), put your own TLS reverse proxy in front (the frontend has no TLS listener), and restart: systemctl restart openregex. The backend is loopback-only on 18022 and only nginx reaches it.${CL}"
echo -e "${INFO}${YW} Redis runs in this container on loopback 127.0.0.1:6379 only (generated requirepass). The password lives in /opt/openregex/openregex.env (REDIS_URL, mode 0600) and /etc/redis/redis.conf (owner redis, mode 0600); values are never printed. Without a reachable Redis the combined service exits and /api/health reports degraded.${CL}"
echo -e "${INFO}${YW} Scope: this installer bundles the frontend, the backend, and the Python worker only (python3.14_re and python3.14_regex engines). The other twelve upstream regex workers, the PostgreSQL/MySQL-backed workers, and the optional AI worker are not bundled: they are separate upstream container images that self-register on the same REDIS_URL when run where they can reach this Redis.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback openregex && systemctl restart openregex${CL}"

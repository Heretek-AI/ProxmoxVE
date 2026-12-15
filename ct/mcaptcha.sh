#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mCaptcha/mCaptcha

APP="mCaptcha"
var_tags="${var_tags:-captcha;security;privacy}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# Only the mCaptcha cache sidecar runs in Docker here (the
# module-enabled redis image mcaptcha/cache, via the compose stack in
# /opt/mcaptcha/cache); the mcaptcha server binary and PostgreSQL 16
# run natively in this container. No privileged LXC is requested.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_mcaptcha_hostname to the public domain (for example
# captcha.example.com) before creating the container when real use is
# intended; empty seeds the placeholder mcaptcha.local, which only
# works for the local health probe (authentication requires
# server.domain to match the public hostname the service is served
# under).
export var_mcaptcha_hostname="${var_mcaptcha_hostname:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/mcaptcha-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mcaptcha"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned tap keg (mirrors the
# formula etc/mcaptcha/config.toml, but survives 'current' swaps). The
# standalone tap package runs no post_install step, so the installer
# seeds this writable copy from the packaged share sample. It holds
# the database password and generated secrets, so it is mode 0600.
MCAPTCHA_CONFIG_FILE="/opt/mcaptcha/etc/mcaptcha/config.toml"

# Read one key from the [server] section of the editable config
# (operator-editable after install). Callers pass only the fixed key
# names ip and port here; secrets are never read back this way.
mcaptcha_config_server_value() {
  local key="$1"
  awk -v key="$key" '
    /^[[:space:]]*\[/ {
      section = $0
      sub(/^[[:space:]]*\[/, "", section)
      sub(/\].*/, "", section)
      next
    }
    section == "server" && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      line = $0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      gsub(/"/, "", line)
      print line
      exit
    }
  ' "$MCAPTCHA_CONFIG_FILE" 2>/dev/null | head -n 1
}

# Bind/port from the editable config, falling back to the formula
# loopback bind 127.0.0.1:18018 when unset or malformed.
mcaptcha_config_bind() {
  local bind=""
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    bind="$(mcaptcha_config_server_value ip)"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$bind"
}

mcaptcha_config_port() {
  local port=""
  if [[ -s "$MCAPTCHA_CONFIG_FILE" ]]; then
    port="$(mcaptcha_config_server_value port)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18018"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18018"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
mcaptcha_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# Bounded health probe: mCaptcha answers GET /api/v1/meta/health with
# HTTP 200 once it is serving, reporting the database and redis
# component states in the JSON body ({"db":true,"redis":true} when
# healthy). The endpoint returns 200 even when a component is down,
# so both fields must be true for the probe to pass. Any other result
# keeps the loop going until the deadline.
mcaptcha_wait_for_health() {
  local bind port host deadline body probe_url
  bind="$(mcaptcha_config_bind)"
  port="$(mcaptcha_config_port)"
  host="$(mcaptcha_probe_host "$bind")"
  probe_url="http://${host}:${port}/api/v1/meta/health"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    body="$(curl -fsS --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$body" == *'"db":true'* && "$body" == *'"redis":true'* ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/mcaptcha/current && ! -x /opt/mcaptcha/current/bin/mcaptcha ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s /opt/mcaptcha/cache/docker-compose.yml ]]; then
    msg_error "mCaptcha cache stack not found at /opt/mcaptcha/cache/docker-compose.yml; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (mcaptcha-latest / mcaptcha-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the mcaptcha
  # standalone artifact is published this fails closed and leaves the
  # running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/mcaptcha-latest"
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
  current_before=$(readlink /opt/mcaptcha/current 2>/dev/null || true)
  if ! tap_pkg_update mcaptcha latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/mcaptcha/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback mcaptcha || msg_error "Rollback failed"
      ln -sf /opt/mcaptcha/current/bin/mcaptcha /usr/local/bin/mcaptcha 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/mcaptcha/current/bin/mcaptcha /usr/local/bin/mcaptcha
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart mcaptcha-cache || ! systemctl restart mcaptcha; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback mcaptcha; then
      ln -sf /opt/mcaptcha/current/bin/mcaptcha /usr/local/bin/mcaptcha
      systemctl restart mcaptcha-cache || true
      systemctl restart mcaptcha || true
    else
      msg_error "Rollback failed; check journalctl -u mcaptcha -u mcaptcha-cache"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a config it can no longer parse). Probe the
  # meta health endpoint (database and module redis both true) before
  # reporting success; on failure roll back, restart the previous
  # version, and probe that too.
  if mcaptcha_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/v1/meta/health probe on the updated package; rolling back"
  if tap_pkg_rollback mcaptcha; then
    ln -sf /opt/mcaptcha/current/bin/mcaptcha /usr/local/bin/mcaptcha
    systemctl restart mcaptcha-cache || true
    systemctl restart mcaptcha || true
    if mcaptcha_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check journalctl -u mcaptcha -u mcaptcha-cache"
    fi
  else
    msg_error "Rollback failed; check journalctl -u mcaptcha -u mcaptcha-cache"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Health probe inside the container (plain HTTP on its bind/port; upstream has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18018/api/v1/meta/health${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18018 by default (the tap formula bind on the registry port). For real use set server.domain in /opt/mcaptcha/etc/mcaptcha/config.toml (mode 0600) to your public hostname (preset var_mcaptcha_hostname before creating the container), put a TLS reverse proxy on that hostname in front of the bind with server.proxy_has_tls = true, and restart: systemctl restart mcaptcha. Authentication does not work unless server.domain matches the served hostname.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs natively in this container (database and user 'mcaptcha'); the generated password lives only in /opt/mcaptcha/etc/mcaptcha/config.toml and /root/mcaptcha-db-credentials.txt (both mode 0600, root only) and is never printed. The config also holds the generated cookie secret and captcha salt.${CL}"
echo -e "${INFO}${YW} Redis note: the cache sidecar runs the module-enabled mcaptcha/cache image (digest-pinned) via Docker Compose at /opt/mcaptcha/cache, published on loopback 127.0.0.1:6379 only. The server requires the mCaptcha Redis module (url + pool in the config [redis] section); a plain Redis server is rejected at startup. Do not repoint [redis] at plain Redis.${CL}"
echo -e "${INFO}${YW} Standalone note: the tap package runs no post_install step, so the installer copied the packaged share/mcaptcha/config.toml sample to the writable /opt/mcaptcha/etc/mcaptcha/config.toml and pointed MCAPTCHA_CONFIG at it. Upgrades preserve that copy. Registration is enabled and the demo user is disabled in the seeded config.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback mcaptcha && systemctl restart mcaptcha${CL}"

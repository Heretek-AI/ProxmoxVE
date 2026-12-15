#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/LemmyNet/lemmy

APP="Lemmy"
var_tags="${var_tags:-social;fediverse;forum}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_lemmy_hostname to the public domain (for example
# lemmy.example.com) before creating the container when real federation
# is intended; empty seeds the placeholder lemmy.local, which only
# works for the local site probe.
export var_lemmy_hostname="${var_lemmy_hostname:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/lemmy-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="lemmy"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable config outside the versioned tap keg (mirrors the
# formula etc/lemmy/config.hjson, but survives 'current' swaps). It
# holds the PostgreSQL password, so it is mode 0600.
LEMMY_CONFIG_FILE="/opt/lemmy/etc/lemmy/config.hjson"

# bind/port from the editable config (operator-editable after
# install), falling back to the formula loopback bind 127.0.0.1:18036
# when unset or malformed. The seeded config keeps one bind: and one
# top-level port: line; the first match wins.
lemmy_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$LEMMY_CONFIG_FILE" 2>/dev/null | head -n 1
}

lemmy_config_bind() {
  local bind=""
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    bind="$(lemmy_config_value bind)"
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

lemmy_config_port() {
  local port=""
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$LEMMY_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18036"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18036"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
lemmy_probe_host() {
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

# Bounded site probe: Lemmy answers GET /api/v3/site with HTTP 200
# once it is serving (unauthenticated). Any other result keeps the
# loop going until the deadline. tls_enabled in the config only
# describes the public scheme for federation URLs; the server itself
# speaks plain HTTP on its bind/port behind your TLS reverse proxy.
lemmy_wait_for_site() {
  local bind port host deadline code probe_url
  bind="$(lemmy_config_bind)"
  port="$(lemmy_config_port)"
  host="$(lemmy_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/v3/site"
    ;;
  *)
    probe_url="${host}:${port}/api/v3/site"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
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

  if [[ ! -L /opt/lemmy/current && ! -x /opt/lemmy/current/bin/lemmy_server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (lemmy-latest / lemmy-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE. Until the lemmy standalone artifact is
  # published this fails closed and leaves the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/lemmy-latest"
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
  current_before=$(readlink /opt/lemmy/current 2>/dev/null || true)
  if ! tap_pkg_update lemmy latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/lemmy/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback lemmy || msg_error "Rollback failed"
      ln -sf /opt/lemmy/current/bin/lemmy_server /usr/local/bin/lemmy_server 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/lemmy/current/bin/lemmy_server /usr/local/bin/lemmy_server
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart lemmy; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback lemmy; then
      ln -sf /opt/lemmy/current/bin/lemmy_server /usr/local/bin/lemmy_server
      systemctl restart lemmy || true
    else
      msg_error "Rollback failed; check journalctl -u lemmy"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host libpq.so.5). Probe the site
  # endpoint before reporting success; on failure roll back, restart
  # the previous version, and probe that too.
  if lemmy_wait_for_site; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/v3/site probe on the updated package; rolling back"
  if tap_pkg_rollback lemmy; then
    ln -sf /opt/lemmy/current/bin/lemmy_server /usr/local/bin/lemmy_server
    systemctl restart lemmy || true
    if lemmy_wait_for_site; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the site probe; check journalctl -u lemmy"
    fi
  else
    msg_error "Rollback failed; check journalctl -u lemmy"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Lemmy API server (plain HTTP on its bind/port inside the container; upstream has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18036/api/v3/site${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18036 by default (the tap formula service bind). For LAN or federated use, set hostname/bind/port in /opt/lemmy/etc/lemmy/config.hjson (mode 0600), keep tls_enabled: true, put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart lemmy.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user 'lemmy'); the generated password lives only in /opt/lemmy/etc/lemmy/config.hjson and /root/lemmy-db-credentials.txt (both mode 0600, root only) and is never printed.${CL}"
echo -e "${INFO}${YW} pict-rs and the lemmy-ui web frontend are not bundled: the seeded config sets pictrs image_mode \"None\" (remote images stay direct links, no local thumbnails). Register the first account promptly after first start -- it becomes the admin -- then restrict registration.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback lemmy && systemctl restart lemmy${CL}"

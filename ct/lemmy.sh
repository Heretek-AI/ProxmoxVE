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

# Stable editable config outside the versioned release directories.
# It holds the PostgreSQL password, so it is mode 0600.
LEMMY_CONFIG_FILE="/opt/lemmy/etc/lemmy/config.hjson"
LEMMY_CURRENT="/opt/lemmy/current"
LEMMY_UPDATE_BIN="/usr/local/bin/lemmy-update"
LEMMY_EMPTY=""

# bind/port from the editable config (operator-editable after
# install), falling back to the loopback bind 127.0.0.1:18036 when
# unset or malformed. The seeded config keeps one bind: and one
# top-level port: line; the first match wins.
lemmy_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$LEMMY_CONFIG_FILE" 2>/dev/null | head -n 1
}

lemmy_config_bind() {
  local bind="$LEMMY_EMPTY"
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    bind="$(lemmy_config_value bind)"
  fi
  case "$bind" in
  *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  if [[ -z "$bind" ]]; then
    bind="127.0.0.1"
  fi
  printf '%s\n' "$bind"
}

lemmy_config_port() {
  local port="$LEMMY_EMPTY"
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$LEMMY_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  *[!0-9]*)
    port="18036"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="18036"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18036"
  fi
  printf '%s\n' "$port"
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$LEMMY_CURRENT" || ! -x "${LEMMY_CURRENT}/bin/lemmy_server" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x "$LEMMY_UPDATE_BIN" ]]; then
    msg_error "Lemmy updater not found at ${LEMMY_UPDATE_BIN}; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$LEMMY_CONFIG_FILE" ]]; then
    msg_error "Lemmy config ${LEMMY_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # /usr/local/bin/lemmy-update is the one update path install and
  # update share: it re-resolves the latest official upstream
  # LemmyNet/lemmy release, downloads and SHA-256-verifies the Linux
  # binary asset (or builds lemmy_server natively from the official
  # source archive when no verified binary is published) BEFORE
  # stopping anything, swaps the versioned release symlink, restarts
  # the service, and gates on the bounded /api/v3/site probe. On
  # failure after the swap it restores the previous release,
  # restarts it, and probes again; the editable config and the
  # PostgreSQL data are never touched.
  local requested="$LEMMY_EMPTY"
  case "${LEMMY_VERSION:-}" in
  '' | latest)
    requested="latest"
    ;;
  *)
    requested="$LEMMY_VERSION"
    ;;
  esac

  msg_info "Updating ${APP} from the official upstream LemmyNet/lemmy release"
  if ! $STD "$LEMMY_UPDATE_BIN" "$requested"; then
    msg_error "Updating ${APP} failed (see above); where the release swap had already happened the previous version was rolled back and re-probed. Check journalctl -u lemmy"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Lemmy API server (plain HTTP on its bind/port inside the container; upstream has no TLS listener of its own):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}127.0.0.1:18036/api/v3/site${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18036 by default. For LAN or federated use, set hostname/bind/port in /opt/lemmy/etc/lemmy/config.hjson (mode 0600), keep tls_enabled: true, put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart lemmy.${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user 'lemmy'); the generated password lives only in /opt/lemmy/etc/lemmy/config.hjson and /root/lemmy-db-credentials.txt (both mode 0600, root only) and is never printed.${CL}"
echo -e "${INFO}${YW} pict-rs and the lemmy-ui web frontend are not bundled: the seeded config sets pictrs image_mode \"None\" (remote images stay direct links, no local thumbnails). Register the first account promptly after first start -- it becomes the admin -- then restrict registration.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update run /usr/local/bin/lemmy-update: official upstream release binaries (SHA-256 verified) with a native cargo source-build fallback, swapped under /opt/lemmy/current with probe-gated rollback.${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ente-io/ente

APP="Ente"
var_tags="${var_tags:-photos;encryption;storage;2fa}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_ente_io_api_origin to the public origin the Ente Photos web app
# and API are served from (for example https://photos.example.com) before
# creating the container when LAN or public access is intended; empty
# seeds the loopback default http://127.0.0.1:18101, which the tap
# launcher bakes into the static web bundles on first start.
export var_ente_io_api_origin="${var_ente_io_api_origin:-}"
# Set var_ente_io_albums_origin to the public origin serving the public
# Albums app (for example https://albums.example.com) so museum embeds it
# in share links; empty keeps the loopback default http://127.0.0.1:3002.
export var_ente_io_albums_origin="${var_ente_io_albums_origin:-}"
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18101 (plain HTTP on the embedded nginx frontend).
export var_ente_io_host="${var_ente_io_host:-}"
export var_ente_io_port="${var_ente_io_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/ente-io-install.sh regardless of how
# variables() derives NSAPP/var_install from APP ("Ente" would derive
# "ente", missing the hyphenated slug).
NSAPP="ente-io"
var_install="${NSAPP}-install"
color
catch_errors

# ENTE_HOST/ENTE_PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback 127.0.0.1:18101
# when unset or malformed.
ENTE_ENV_FILE="/opt/ente-io/ente-io.env"
readonly ENTE_LOOPBACK="127.0.0.1"
ENTE_DEFAULT_HOST="$ENTE_LOOPBACK"
ENTE_DEFAULT_PORT="18101"

ente_io_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ENTE_ENV_FILE" 2>/dev/null | tail -n 1
}

ente_io_env_host() {
  local host=""
  if [[ -s "$ENTE_ENV_FILE" ]]; then
    host="$(ente_io_env_value ENTE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$ENTE_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

ente_io_env_port() {
  local port=""
  if [[ -s "$ENTE_ENV_FILE" ]]; then
    port="$(ente_io_env_value ENTE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$ENTE_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ENTE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
ente_io_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "$ENTE_LOOPBACK"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded health probe: the embedded nginx frontend proxies GET /ping on
# the Photos origin to the internal museum API, which runs SELECT 1
# against PostgreSQL and answers HTTP 200 with JSON message "pong". Any
# other result keeps the loop going until the deadline.
ente_io_wait_for_health() {
  local probe_host port deadline probe response code body
  probe_host="$(ente_io_probe_host "$(ente_io_env_host)")"
  port="$(ente_io_env_port)"
  probe="http://${ENTE_LOOPBACK}:${port}/ping"
  if [[ "$probe_host" != "$ENTE_LOOPBACK" ]]; then
    probe="http://${probe_host}:${port}/ping"
  fi
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    response="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe" 2>/dev/null || true)"
    code="${response##*$'\n'}"
    body="${response%$'\n'*}"
    body="${body//$'\n'/}"
    if [[ "$code" == "200" && "$body" == *'"message"'* && "$body" == *'"pong"'* ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
ente_io_rollback_and_probe() {
  if tap_pkg_rollback ente-io; then
    ln -sf /opt/ente-io/current/bin/ente-io /usr/local/bin/ente-io
    systemctl restart ente-io || true
    if ente_io_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /ping probe; check journalctl -u ente-io"
    fi
  else
    msg_error "Rollback failed; check journalctl -u ente-io"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/ente-io/current && ! -x /opt/ente-io/current/bin/ente-io ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$ENTE_ENV_FILE" ]]; then
    msg_error "Ente env file ${ENTE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The embedded nginx is resolved from PATH by the relocated standalone
  # launcher; fail before touching the package when it is missing.
  if ! command -v nginx >/dev/null 2>&1; then
    msg_error "${APP} requires nginx on PATH (apt install nginx); refusing to update into a dead service."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (ente-io-latest / ente-io-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/ente-io-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts array,
  # but the per-package tap release ships a releases-shaped manifest
  # ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"<version>":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="0.0.0.20261216161326-git65a5ee9"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/ente-io/current 2>/dev/null || true)
  if ! tap_pkg_update ente-io "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/ente-io/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      ente_io_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/ente-io/current/bin/ente-io /usr/local/bin/ente-io
  msg_ok "Updated ${APP} package"

  # museum applies its SQL migrations automatically on startup, so a
  # failed migration can surface as a failed restart or health probe.
  # The env file and PostgreSQL data live outside the versioned keg.
  msg_info "Restarting Service"
  if ! systemctl restart ente-io; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    ente_io_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a museum migration error or nginx startup error).
  # Probe through the Photos origin before reporting success; on failure
  # roll back, restart the previous version, and probe that too.
  if ente_io_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /ping probe on the updated package; rolling back"
  ente_io_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
msg_info "Ente Photos dashboard (plain HTTP on the container address; the embedded nginx frontend has no TLS listener configured):"
msg_info "${IP}:${ENTE_DEFAULT_PORT}"
msg_info "Service environment and generated secrets: ${ENTE_ENV_FILE} (mode 0600); operator copy: /root/ente-io-credentials.txt (mode 0600, root only, never printed)."
msg_info "PostgreSQL 16, MinIO (S3) and mc run in this container. MinIO serves loopback 127.0.0.1:3200/3201 only; nginx proxies /b2-eu-cen/ and the other bucket paths through the Photos origin via ENTE_S3_PROXY_TARGET=http://127.0.0.1:3200. Internal museum API: 127.0.0.1:8080; public Albums app: 127.0.0.1:3002."
msg_info "Set ENTE_API_ORIGIN and ENTE_APPS_PUBLIC_ALBUMS in ${ENTE_ENV_FILE} to your public origins before relying on LAN/public access (the launcher bakes them into the web bundles on first start; changing them later requires deleting /opt/ente-io/var/ente-io/web or reinstalling). Front 127.0.0.1:18101 and 127.0.0.1:3002 with your TLS reverse proxy; never expose the plain-HTTP binds raw to the internet."
msg_info "Object storage uploads: museum returns presigned S3 URLs using the configured endpoint (default the Photos origin); if you change ENTE_API_ORIGIN to a public URL, make sure the container can reach that URL or set the museum/S3 settings deliberately. The generated credentials and ENTE_KEY_ENCRYPTION/ENTE_KEY_HASH/ENTE_JWT_SECRET must be kept and backed up; losing the encryption/hash keys makes stored user email encryption/hashes unrecoverable."
msg_info "Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback ente-io && systemctl restart ente-io"

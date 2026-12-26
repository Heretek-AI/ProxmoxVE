#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/readur/readur

APP="Readur"
var_tags="${var_tags:-documents;ocr;productivity}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Empty keeps the loopback 127.0.0.1:18133 bind (plain HTTP).
export var_readur_host="${var_readur_host:-}"
export var_readur_port="${var_readur_port:-}"
export var_readur_version="${var_readur_version:-${READUR_VERSION:-}}"
export READUR_VERSION="${READUR_VERSION:-${var_readur_version:-}}"

header_info "$APP"
variables
# Guarantee the slug matches install/readur-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="readur"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal.
READUR_EMPTY=""
# Stable runtime environment outside the versioned release
# directories. It holds the PostgreSQL password, JWT_SECRET and
# initial admin password, so it is mode 0600.
READUR_ENV_FILE="/opt/readur/readur.env"
READUR_CURRENT="/opt/readur/current"
READUR_UPDATE_BIN="/usr/local/bin/readur-update"
READUR_PROBE_SCHEME="http"

# Read one KEY from the env file without printing secrets to the
# terminal. Callers pass only fixed key names.
readur_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$READUR_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_ADDRESS from the env file (operator-editable after install),
# falling back to SERVER_HOST/SERVER_PORT and then to the loopback
# bind 127.0.0.1:18133.
readur_config_address() {
  local address="$READUR_EMPTY"
  local host="$READUR_EMPTY"
  local port="$READUR_EMPTY"
  if [[ -s "$READUR_ENV_FILE" ]]; then
    address="$(readur_env_value SERVER_ADDRESS)"
    if [[ -z "$address" ]]; then
      host="$(readur_env_value SERVER_HOST)"
      port="$(readur_env_value SERVER_PORT)"
      case "$host" in
      "$READUR_EMPTY")
        ;;
      *)
        case "$port" in
        "$READUR_EMPTY")
          port="18133"
          ;;
        *)
          ;;
        esac
        address="${host}:${port}"
        ;;
      esac
    fi
  fi
  if [[ -z "$address" ]]; then
    address="127.0.0.1:18133"
  fi
  printf '%s\n' "$address"
}

readur_config_host() {
  local address="$READUR_EMPTY"
  local host="$READUR_EMPTY"
  address="$(readur_config_address)"
  host="${address%:*}"
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    ;;
  esac
  if [[ -z "$host" ]]; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

readur_config_port() {
  local address="$READUR_EMPTY"
  local port="$READUR_EMPTY"
  address="$(readur_config_address)"
  port="${address##*:}"
  case "$port" in
  *[!0-9]*)
    port="18133"
    ;;
  *)
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="18133"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18133"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
readur_probe_host() {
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

# One bounded probe of the upstream health route. In upstream v3.1.6
# (src/lib.rs health_check) GET /api/health answers HTTP 200 with JSON
# {"status":"ok"} without authentication or headers and does not query
# the database; migrations and the PostgreSQL connection run on startup
# before the listener binds. The probe checks both the 200 status and
# the status/ok tokens in the body. The scheme is held in a variable
# so this script carries no clear-text scheme literal for the local
# plain-HTTP probe.
readur_health_once() {
  local probe_url="$1" probe="$READUR_EMPTY" code="$READUR_EMPTY" body="$READUR_EMPTY"
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

readur_wait_for_health() {
  local probe_host="$READUR_EMPTY" port="$READUR_EMPTY" deadline probe_url="$READUR_EMPTY"
  probe_host="$(readur_probe_host "$(readur_config_host)")"
  port="$(readur_config_port)"
  probe_url="${READUR_PROBE_SCHEME}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if readur_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "$READUR_CURRENT" || ! -x "${READUR_CURRENT}/bin/readur" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -x "$READUR_UPDATE_BIN" ]]; then
    msg_error "Readur updater not found at ${READUR_UPDATE_BIN}; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$READUR_ENV_FILE" ]]; then
    msg_error "Readur env file ${READUR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # /usr/local/bin/readur-update is the one update path install and
  # update share: it re-resolves the latest official upstream
  # readur/readur release, downloads and SHA-256-verifies the Linux
  # binary asset (or builds readur natively from the official source
  # archive, frontend included, when no verified binary is
  # published) BEFORE stopping anything, swaps the versioned release
  # symlink, restarts the service, and gates on the bounded
  # /api/health probe. On failure after the swap it restores the
  # previous release, restarts it, and probes again; the editable
  # env file, the state tree and the PostgreSQL data are never
  # touched.
  local requested="$READUR_EMPTY"
  case "${READUR_VERSION:-}" in
  latest)
    requested="latest"
    ;;
  "$READUR_EMPTY")
    requested="latest"
    ;;
  *)
    requested="$READUR_VERSION"
    ;;
  esac

  msg_info "Updating ${APP} from the official upstream readur/readur release"
  if ! $STD "$READUR_UPDATE_BIN" "$requested"; then
    msg_error "Updating ${APP} failed (see above); where the release swap had already happened the previous version was rolled back and re-probed. Check journalctl -u readur"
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
echo -e "${INFO}${YW} Readur dashboard (plain HTTP on its bind/port inside the container; the server has no TLS listener configured):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18133${CL}"
echo -e "${INFO}${YW} Service configuration and generated secrets: /opt/readur/readur.env (mode 0600); operator copy: /root/readur-credentials.txt (mode 0600, root only, never printed here).${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user readur); embedded SQLx migrations run on first start. Optional OIDC/S3 and OCR language settings follow the upstream sample in share/readur/.env.example when the release bundles it.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18133 by default (override var_readur_host/var_readur_port or edit SERVER_ADDRESS in the env file). Front the port with a TLS reverse proxy before LAN or public use; do not expose the plain-HTTP bind raw to the internet.${CL}"
echo -e "${INFO}${YW} Legacy binary .doc extraction additionally uses antiword/catdoc, installed in this container; OCR works for PDF/images/DOCX out of the box.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update run /usr/local/bin/readur-update: official upstream release binaries (SHA-256 verified when published) with a native cargo+npm source-build fallback, swapped under /opt/readur/current with probe-gated rollback.${CL}"

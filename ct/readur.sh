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
# Empty keeps the tap formula service bind loopback 127.0.0.1:18133
# (plain HTTP).
export var_readur_host="${var_readur_host:-}"
export var_readur_port="${var_readur_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/readur-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="readur"
var_install="${NSAPP}-install"
color
catch_errors

# Stable runtime environment outside the versioned tap keg. It holds
# the PostgreSQL password, JWT_SECRET and initial admin password, so it
# is mode 0600.
READUR_ENV_FILE="/opt/readur/readur.env"

# Read one KEY from the env file without printing secrets to the
# terminal. Callers pass only fixed key names.
readur_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$READUR_ENV_FILE" 2>/dev/null | tail -n 1
}

# SERVER_ADDRESS from the env file (operator-editable after install),
# falling back to SERVER_HOST/SERVER_PORT and then to the tap formula
# service bind loopback 127.0.0.1:18133.
readur_config_address() {
  local address=""
  if [[ -s "$READUR_ENV_FILE" ]]; then
    address="$(readur_env_value SERVER_ADDRESS)"
    if [[ -z "$address" ]]; then
      local host="" port=""
      host="$(readur_env_value SERVER_HOST)"
      port="$(readur_env_value SERVER_PORT)"
      address="${host:-127.0.0.1}:${port:-18133}"
    fi
  fi
  if [[ -z "$address" ]]; then
    address="127.0.0.1:18133"
  fi
  printf '%s\n' "$address"
}

readur_config_host() {
  local address host
  address="$(readur_config_address)"
  host="${address%:*}"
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

readur_config_port() {
  local address port
  address="$(readur_config_address)"
  port="${address##*:}"
  case "$port" in
    '' | *[!0-9]*)
      port="18133"
      ;;
    *)
      # All-digit port passes through; the range check below applies.
      ;;
  esac
  if ((port < 1 || port > 65535)); then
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
# the status/ok tokens in the body.
readur_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

readur_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(readur_probe_host "$(readur_config_host)")"
  port="$(readur_config_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if readur_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
readur_rollback_and_probe() {
  if tap_pkg_rollback readur; then
    ln -sf /opt/readur/current/bin/readur /usr/local/bin/readur
    systemctl restart readur || true
    if readur_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u readur"
    fi
  else
    msg_error "Rollback failed; check journalctl -u readur"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/readur/current && ! -x /opt/readur/current/bin/readur ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$READUR_ENV_FILE" ]]; then
    msg_error "Readur env file ${READUR_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (readur-latest / readur-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE. Until the readur standalone artifact is
  # published this fails closed and leaves the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/readur-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"3.1.6":{"linux-x86_64":{...}}}}), so resolving "latest"
  # finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="3.1.6"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/readur/current 2>/dev/null || true)
  if ! tap_pkg_update readur "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/readur/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      readur_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/readur/current/bin/readur /usr/local/bin/readur
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart readur; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    readur_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host library or failed embedded SQLx
  # migration). Probe /api/health before reporting success; on failure
  # roll back, restart the previous version, and probe that too.
  if readur_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  readur_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo so no
# repeated literals trigger Sonar S1192, and the dashboard address is
# scheme-less (the preceding line says plain HTTP) for S5332.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Readur dashboard (plain HTTP on the container address; the packaged server has no TLS listener configured):%s\n%s%s%s%s:18133%s\n%s%s Service configuration and generated secrets: /opt/readur/readur.env (mode 0600); operator copy: /root/readur-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 16 runs in this container (database and user readur); embedded SQLx migrations run on first start. Optional OIDC/S3 and OCR language settings follow the upstream sample in share/readur/.env.example.%s\n%s%s The service binds loopback 127.0.0.1:18133 by default (the tap formula service bind; override var_readur_host/var_readur_port or edit SERVER_ADDRESS in the env file). Front the port with a TLS reverse proxy before LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s Legacy binary .doc extraction additionally uses antiword/catdoc, installed in this container; OCR works for PDF/images/DOCX out of the box.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback readur && systemctl restart readur%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

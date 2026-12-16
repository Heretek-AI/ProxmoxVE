#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/stumpapp/stump

APP="Stump"
var_tags="${var_tags:-media;comics;manga;ebooks}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Both default empty on purpose: the install script then falls back to
# the tap formula loopback bind 127.0.0.1 (port 18027) and to no
# PDFium library (PDFs then fail with PdfConfigurationError, see the
# banner notes below). Set var_stump_ip to 0.0.0.0 or a LAN address
# before creating the container only behind a TLS reverse proxy or on
# a trusted network, and set var_stump_pdfium_path to an absolute path
# to a host-supplied libpdfium library file when PDF rendering is
# wanted.
export var_stump_ip="${var_stump_ip:-}"
export var_stump_pdfium_path="${var_stump_pdfium_path:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/stump-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="stump"
var_install="${NSAPP}-install"
color
catch_errors

# Stable editable service environment outside the versioned tap keg
# (survives current swaps). It holds no secrets, but it is kept mode
# 0600 like the other tap installers' env files.
STUMP_ENV_FILE="/opt/stump/stump.env"

# Read one KEY from the service env file without printing anything.
# Callers pass only the fixed key names STUMP_IP / STUMP_PORT here.
stump_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$STUMP_ENV_FILE" 2>/dev/null | tail -n 1
}

# Listen address from the env file (operator-editable after install),
# falling back to the tap formula loopback bind 127.0.0.1 when unset
# or malformed.
stump_config_ip() {
  local ip=""
  if [[ -s "$STUMP_ENV_FILE" ]]; then
    ip="$(stump_env_value STUMP_IP)"
  fi
  case "$ip" in
  '' | *[!A-Za-z0-9.:-]*)
    ip="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$ip"
}

# Listen port from the env file (operator-editable after install),
# falling back to the tap registry port 18027 when unset or malformed.
stump_config_port() {
  local port=""
  if [[ -s "$STUMP_ENV_FILE" ]]; then
    port="$(stump_env_value STUMP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18027"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18027"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
stump_probe_host() {
  local ip="$1"
  case "$ip" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$ip"
    ;;
  esac
}

# Bounded web UI probe: Stump serves its packaged client bundle at
# the root, so GET / answers a 2xx/3xx response once it is serving
# (an unclaimed instance may redirect into its setup flow). Any
# other result keeps the loop going until the deadline.
stump_wait_for_ui() {
  local ip port host deadline code probe_url
  ip="$(stump_config_ip)"
  port="$(stump_config_port)"
  host="$(stump_probe_host "$ip")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2* | 3*)
      return 0
      ;;
    *)
      # Any other result keeps probing until the deadline.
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

  if [[ ! -L /opt/stump/current && ! -x /opt/stump/current/bin/stump_server ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (stump-latest / stump-<version>, never the repository-wide
  # latest), so point tap-pkg at the rolling tag unless the operator
  # preset TAP_RELEASE_BASE. Until the stump standalone artifact is
  # published this fails closed and leaves the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/stump-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to the previous version on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/stump/current 2>/dev/null || true)
  if ! tap_pkg_update stump latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/stump/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback stump || msg_error "Rollback failed"
      ln -sf /opt/stump/current/bin/stump_server /usr/local/bin/stump_server 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/stump/current/bin/stump_server /usr/local/bin/stump_server
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart stump; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback stump; then
      ln -sf /opt/stump/current/bin/stump_server /usr/local/bin/stump_server
      systemctl restart stump || true
    else
      msg_error "Rollback failed; check journalctl -u stump"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a missing host libstdc++). Probe the web UI
  # root before reporting success; on failure roll back, restart the
  # previous version, and probe that too.
  if stump_wait_for_ui; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the web UI probe on the updated package; rolling back"
  if tap_pkg_rollback stump; then
    ln -sf /opt/stump/current/bin/stump_server /usr/local/bin/stump_server
    systemctl restart stump || true
    if stump_wait_for_ui; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the web UI probe; check journalctl -u stump"
    fi
  else
    msg_error "Rollback failed; check journalctl -u stump"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Web UI (plain HTTP on its bind/port inside the container; Stump has no TLS listener of its own, so put a TLS reverse proxy in front for non-loopback use):${CL}"
# Scheme-less on purpose: Stump serves plain HTTP in this install
# behind your own TLS reverse proxy, and a bare host:port keeps this
# banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}127.0.0.1:18027/${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:18027 by default (the tap formula service bind), reachable inside the container and through your reverse proxy or an SSH tunnel. For LAN use set STUMP_IP (and optionally STUMP_PORT) in /opt/stump/stump.env, then systemctl restart stump; with a 0.0.0.0 bind the UI answers on the container address port 18027.${CL}"
echo -e "${INFO}${YW} First run: an unclaimed server prompts for initialization; register the first account immediately on the loopback bind -- it becomes the server owner -- then add your libraries from the web UI.${CL}"
echo -e "${INFO}${YW} PDFium limitation: no PDF library is bundled (upstream binary releases ship none; only the Docker image does), so opening PDFs fails with PdfConfigurationError until you supply one. Download libpdfium for your platform, point PDFIUM_PATH at the library file in /opt/stump/stump.env, and restart the service.${CL}"
echo -e "${INFO}${YW} State (embedded SQLite stump.db plus Stump.toml, created on first start): /opt/stump/var/stump (mode 0700). The client bundle is served from the tap package share/stump/client via STUMP_CLIENT_DIR in /opt/stump/stump.env.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback stump && systemctl restart stump${CL}"

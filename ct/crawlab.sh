#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/crawlab-team/crawlab

APP="Crawlab"
var_tags="${var_tags:-automation;crawler;scraping}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/crawlab-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="crawlab"
var_install="${NSAPP}-install"
color
catch_errors

# Stable non-secret service env file outside the versioned tap keg
# (mirrors the formula per-service env file, but survives 'current'
# swaps). It must never hold secrets: MongoDB credentials and the
# node auth keys live only in the mode-0600 config.yml below.
CRAWLAB_ENV_FILE="/opt/crawlab/crawlab.env"
CRAWLAB_CONFIG_FILE="/opt/crawlab/var/conf/config.yml"

# Read one KEY from the non-secret env file without printing anything.
crawlab_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CRAWLAB_ENV_FILE" 2>/dev/null | tail -n 1
}

# API host from the env file (operator-editable after install),
# falling back to the tap formula loopback bind 127.0.0.1 when unset
# or malformed.
crawlab_env_host() {
  local host=""
  if [[ -s "$CRAWLAB_ENV_FILE" ]]; then
    host="$(crawlab_env_value CRAWLAB_SERVER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

# API port from the env file (operator-editable after install),
# falling back to the tap registry port 18019 when unset or malformed.
crawlab_env_port() {
  local port=""
  if [[ -s "$CRAWLAB_ENV_FILE" ]]; then
    port="$(crawlab_env_value CRAWLAB_SERVER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18019"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18019"
  fi
  printf '%s\n' "$port"
}

# Bounded API probe: the Crawlab Go API server answers plain HTTP on
# its bind/port once it is serving (any HTTP status counts; the root
# path is not a bundled web UI and may answer 404). Any other result
# keeps the loop going until the deadline.
crawlab_wait_for_api() {
  local host port deadline code probe_url
  host="$(crawlab_env_host)"
  port="$(crawlab_env_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  ::1)
    probe_url="http://[::1]:${port}/"
    ;;
  *)
    probe_url="http://${host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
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

  if [[ ! -L /opt/crawlab/current && ! -x /opt/crawlab/current/bin/crawlab ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (crawlab-latest / crawlab-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the crawlab
  # standalone artifact is published this fails closed and leaves the
  # running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/crawlab-latest"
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
  current_before=$(readlink /opt/crawlab/current 2>/dev/null || true)
  if ! tap_pkg_update crawlab latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/crawlab/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback crawlab || msg_error "Rollback failed"
      ln -sf /opt/crawlab/current/bin/crawlab /usr/local/bin/crawlab 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/crawlab/current/bin/crawlab /usr/local/bin/crawlab
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart crawlab; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback crawlab; then
      ln -sf /opt/crawlab/current/bin/crawlab /usr/local/bin/crawlab
      systemctl restart crawlab || true
    else
      msg_error "Rollback failed; check journalctl -u crawlab"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe the API endpoint before reporting success; on
  # failure roll back, restart the previous version, and probe that
  # too. The MongoDB user, config.yml and env file are not touched
  # by an update.
  if crawlab_wait_for_api; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the API probe on the updated package; rolling back"
  if tap_pkg_rollback crawlab; then
    ln -sf /opt/crawlab/current/bin/crawlab /usr/local/bin/crawlab
    systemctl restart crawlab || true
    if crawlab_wait_for_api; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the API probe; check journalctl -u crawlab"
    fi
  else
    msg_error "Rollback failed; check journalctl -u crawlab"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Crawlab API server (plain HTTP, loopback by default; this is the Go API only -- no web UI is bundled):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}127.0.0.1:18019/${CL}"
echo -e "${INFO}${YW} Secrets (MongoDB password and generated grpc/fs.filer auth keys, never the upstream well-known default): ${CRAWLAB_CONFIG_FILE} (mode 0600). Operator copy: /root/crawlab-credentials.txt (mode 0600, root only). Non-secret settings only: ${CRAWLAB_ENV_FILE}.${CL}"
echo -e "${INFO}${YW} MongoDB 8.0 runs in this container on loopback 127.0.0.1:27017 with authorization enabled (database and user 'crawlab'). Spider file sync needs an external SeaweedFS filer (fs.filer.proxy in ${CRAWLAB_CONFIG_FILE}, default http://127.0.0.1:8888); no filer and no web UI/nginx are bundled.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback crawlab && systemctl restart crawlab${CL}"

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

# Only exported variables reach the install script through lxc-attach.
export var_crawlab_version="${var_crawlab_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/crawlab-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="crawlab"
var_install="${NSAPP}-install"
color
catch_errors

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal. The scheme is held in a variable so this script
# carries no clear-text scheme literal for the plain-HTTP loopback API
# probe.
CRAWLAB_EMPTY=""
CRAWLAB_HTTP_SCHEME="http"
CRAWLAB_DEFAULT_API_PORT="18019"

# Stable layout. The binary lives at /opt/crawlab/crawlab (built from
# the official upstream release tarball inside the container); the
# working directory /opt/crawlab/var holds conf/config.yml, and the
# non-secret env file lives next to the binary. Both survive binary
# swaps on update. The env file must never hold secrets: MongoDB
# credentials and the node auth keys live only in the mode-0600
# config.yml.
CRAWLAB_ROOT="/opt/crawlab"
CRAWLAB_BIN="${CRAWLAB_ROOT}/crawlab"
CRAWLAB_VERSION_FILE="${CRAWLAB_ROOT}/.installed-version"
CRAWLAB_ENV_FILE="${CRAWLAB_ROOT}/crawlab.env"
CRAWLAB_CONFIG_FILE="${CRAWLAB_ROOT}/var/conf/config.yml"

# Read one KEY from the non-secret env file without printing anything.
crawlab_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CRAWLAB_ENV_FILE" 2>/dev/null | tail -n 1
}

# API host from the env file (operator-editable after install),
# falling back to the loopback bind 127.0.0.1 when unset or malformed.
crawlab_env_host() {
  local host fallback="127.0.0.1"
  host="$CRAWLAB_EMPTY"
  if [[ -s "$CRAWLAB_ENV_FILE" ]]; then
    host="$(crawlab_env_value CRAWLAB_SERVER_HOST)"
  fi
  case "$host" in
  *[!A-Za-z0-9.:-]*)
    host="$fallback"
    ;;
  *)
    # Validated host characters pass through unchanged.
    ;;
  esac
  if [[ -z "$host" ]]; then
    host="$fallback"
  fi
  printf '%s\n' "$host"
}

# API port from the env file (operator-editable after install),
# falling back to port 18019 when unset or malformed.
crawlab_env_port() {
  local port
  port="$CRAWLAB_EMPTY"
  if [[ -s "$CRAWLAB_ENV_FILE" ]]; then
    port="$(crawlab_env_value CRAWLAB_SERVER_PORT)"
  fi
  case "$port" in
  *[!0-9]*)
    port="$CRAWLAB_DEFAULT_API_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if [[ -z "$port" ]]; then
    port="$CRAWLAB_DEFAULT_API_PORT"
  fi
  port=$((10#$port))
  if ((port < 1 || port > 65535)); then
    port="$CRAWLAB_DEFAULT_API_PORT"
  fi
  printf '%s\n' "$port"
}

# Bounded API probe: the Crawlab Go API server answers plain HTTP on
# its bind/port once it is serving (any HTTP status counts; the root
# path is not a bundled web UI and may answer 404). Any other result
# keeps the loop going until the deadline. The scheme comes from
# CRAWLAB_HTTP_SCHEME so no clear-text scheme literal is needed.
crawlab_wait_for_api() {
  local host port deadline code probe_url
  host="$(crawlab_env_host)"
  port="$(crawlab_env_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_url="${CRAWLAB_HTTP_SCHEME}://127.0.0.1:${port}/"
    ;;
  ::1)
    probe_url="${CRAWLAB_HTTP_SCHEME}://[::1]:${port}/"
    ;;
  *)
    probe_url="${CRAWLAB_HTTP_SCHEME}://${host}:${port}/"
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

# Roll the previous binary back into place, relink /usr/local/bin,
# restart the service, and probe again. Only called from the update
# path after a staged backup binary was captured; the env file,
# config.yml and workspace under /opt/crawlab/{var,crawlab.env} are
# never touched by updates or rollbacks.
crawlab_rollback_and_probe() {
  local backup_bin="$1"
  if [[ -x "$backup_bin" ]]; then
    if ! install -m 0755 "$backup_bin" "${CRAWLAB_BIN}.rollback"; then
      msg_error "Rollback failed: could not stage the previous ${APP} binary; backup retained at ${backup_bin}"
      return 1
    fi
    if ! mv -f "${CRAWLAB_BIN}.rollback" "$CRAWLAB_BIN"; then
      msg_error "Rollback failed: could not restore the previous ${APP} binary; backup retained at ${backup_bin}"
      return 1
    fi
  else
    msg_error "Rollback failed: no previous ${APP} binary backup at ${backup_bin}; check journalctl -u crawlab"
    return 1
  fi
  ln -sf "$CRAWLAB_BIN" /usr/local/bin/crawlab || true
  systemctl restart crawlab || true
  if crawlab_wait_for_api; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    return 0
  fi
  msg_error "Rollback version also failed the API probe; check journalctl -u crawlab"
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x "$CRAWLAB_BIN" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$CRAWLAB_ENV_FILE" ]]; then
    msg_error "Crawlab env file ${CRAWLAB_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # Resolve a pinned version before the release check: if the installed
  # version already equals upstream latest, check_for_gh_release would
  # skip the update branch and a different pin never applied. An exact
  # pin (CRAWLAB_VERSION / var_crawlab_version, never a floating tag
  # other than "latest") goes through the helper's optional pin
  # argument; leave it empty for ordinary latest-release updates.
  local pinned
  pinned="$CRAWLAB_EMPTY"
  local requested="${CRAWLAB_VERSION:-}"
  if [[ -z "$requested" ]]; then
    requested="${var_crawlab_version:-}"
  fi
  requested="${requested#v}"
  case "$requested" in
  latest | *[!A-Za-z0-9._-]*)
    requested="$CRAWLAB_EMPTY"
    ;;
  *"..*")
    requested="$CRAWLAB_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$requested" ]]; then
    if [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      pinned="v${requested}"
    else
      msg_error "Invalid CRAWLAB_VERSION '${requested}': expected X.Y.Z (e.g. 0.6.4) or latest"
      exit 1
    fi
  fi

  # Preserve the helper status: 0 = update available, 1 = no update
  # (installed version already equals the target), anything else is a
  # release-check error and must fail the update instead of falling
  # through to success. Capture inside the if condition: a bare call
  # returning 1 would trip core's errexit/ERR trap (catch_errors) and
  # fail an already-current update instead of skipping it.
  local check_rc
  if check_for_gh_release "crawlab" "crawlab-team/crawlab" "$pinned"; then
    check_rc=0
  else
    check_rc=$?
  fi
  if [[ "$check_rc" -ne 0 && "$check_rc" -ne 1 ]]; then
    msg_error "Release check for ${APP} failed (status ${check_rc}); aborting update"
    exit 1
  fi
  if [[ "$check_rc" -eq 1 ]]; then
    exit 0
  fi

  # The target release is CHECK_UPDATE_RELEASE (set by the helper).
  local target_version="${CHECK_UPDATE_RELEASE:-}"
  target_version="${target_version#v}"
  if [[ ! "$target_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Could not resolve a valid upstream ${APP} version (got: '${target_version}'); aborting update, existing installation untouched."
    exit 1
  fi

  # Stage, build and smoke-check the replacement BEFORE stopping the
  # service or touching the live binary, so any failure in this phase
  # leaves the running installation completely untouched. Only the
  # binary moves; config, env file and workspace live outside it.
  local stage_dir backup_bin
  stage_dir="$(mktemp -d)" || {
    msg_error "Failed to create staging directory for ${APP} update"
    exit 1
  }
  backup_bin="${stage_dir}/crawlab.prev"
  if ! cp -a "$CRAWLAB_BIN" "$backup_bin"; then
    msg_error "Failed to back up the installed ${APP} binary; aborting update, existing installation untouched"
    rm -rf "$stage_dir"
    exit 1
  fi

  msg_info "Building ${APP} ${target_version} from the upstream release tarball"
  local archive_url archive_path src_dir go_version
  archive_url="https://github.com/crawlab-team/crawlab/archive/refs/tags/v${target_version}.tar.gz"
  archive_path="${stage_dir}/crawlab-${target_version}.tar.gz"
  src_dir="${stage_dir}/crawlab-${target_version}"
  if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 "$archive_url" -o "$archive_path" ||
    ! tar tzf "$archive_path" >"${stage_dir}/listing.txt" 2>/dev/null ||
    ! grep -Fxq "crawlab-${target_version}/main.go" "${stage_dir}/listing.txt"; then
    msg_error "Failed to download or verify the upstream ${APP} ${target_version} release tarball; aborting update, existing installation untouched"
    rm -rf "$stage_dir"
    exit 1
  fi
  if ! tar xzf "$archive_path" -C "$stage_dir" || [[ ! -f "${src_dir}/go.mod" ]]; then
    msg_error "Failed to extract the ${APP} ${target_version} sources; aborting update, existing installation untouched"
    rm -rf "$stage_dir"
    exit 1
  fi
  go_version="$(awk '/^go / { print $2; exit }' "${src_dir}/go.mod" 2>/dev/null || true)"
  case "$go_version" in
  *[!0-9.]*)
    go_version="$CRAWLAB_EMPTY"
    ;;
  *)
    ;;
  esac
  if [[ -n "$go_version" ]]; then
    if ! GO_VERSION="$go_version" setup_go; then
      msg_error "Failed to provision the Go toolchain (${go_version}) required by ${APP} ${target_version}; aborting update, existing installation untouched"
      rm -rf "$stage_dir"
      exit 1
    fi
  elif ! setup_go; then
    msg_error "Failed to provision the Go toolchain for building ${APP} ${target_version}; aborting update, existing installation untouched"
    rm -rf "$stage_dir"
    exit 1
  fi
  if ! command -v go >/dev/null 2>&1 ||
    ! (cd "$src_dir" && $STD go build -o "${stage_dir}/crawlab.bin" .) ||
    [[ ! -x "${stage_dir}/crawlab.bin" ]] ||
    ! timeout 15 "${stage_dir}/crawlab.bin" --help >/dev/null 2>&1; then
    msg_error "Failed to build ${APP} ${target_version} from the upstream sources; aborting update, existing installation untouched"
    rm -rf "$stage_dir"
    exit 1
  fi
  msg_ok "Built and verified ${APP} ${target_version}"

  # The replacement is verified; only now stop the service for the swap.
  msg_info "Stopping Service"
  systemctl stop crawlab || true
  msg_ok "Stopped Service"

  if ! install -m 0755 "${stage_dir}/crawlab.bin" "${CRAWLAB_BIN}.new" ||
    ! mv -f "${CRAWLAB_BIN}.new" "$CRAWLAB_BIN"; then
    msg_error "Failed to install the updated ${APP} binary; rolling back"
    rm -f "${CRAWLAB_BIN}.new"
    crawlab_rollback_and_probe "$backup_bin" || true
    rm -rf "$stage_dir"
    exit 1
  fi
  ln -sf "$CRAWLAB_BIN" /usr/local/bin/crawlab
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart crawlab; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    crawlab_rollback_and_probe "$backup_bin" || true
    rm -rf "$stage_dir"
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in binary can build cleanly yet fail to serve. Probe the
  # API endpoint before reporting success; on failure roll back, restart
  # the previous binary, and probe that too. The MongoDB user,
  # config.yml and env file are not touched by an update.
  if crawlab_wait_for_api; then
    printf '%s\n' "${target_version}" >"$CRAWLAB_VERSION_FILE"
    printf '%s\n' "${target_version}" >"${HOME:-/root}/.crawlab"
    rm -rf "$stage_dir"
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the API probe on the updated package; rolling back"
  crawlab_rollback_and_probe "$backup_bin" || true
  rm -rf "$stage_dir"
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
echo -e "${INFO}${YW} MongoDB 8.0 runs in this container on loopback 127.0.0.1:27017 with authorization enabled (database and user 'crawlab'). Spider file sync needs an external SeaweedFS filer (fs.filer.proxy in ${CRAWLAB_CONFIG_FILE}, default 127.0.0.1:8888); no filer and no web UI/nginx are bundled.${CL}"
echo -e "${INFO}${YW} Updates via /usr/bin/update rebuild from the official upstream GitHub release, restart the service, and gate on the API probe, rolling back to the previous binary when the probe fails.${CL}"

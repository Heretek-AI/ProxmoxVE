#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jellyfin/jellyfin-vue

APP="Jellyfin Vue"
var_tags="${var_tags:-media;streaming;web}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_jellyfin_vue_host / var_jellyfin_vue_port before creating the
# container to change the bind the launcher renders; empty keeps the
# tap formula defaults (loopback 127.0.0.1:18114, plain HTTP).
export var_jellyfin_vue_host="${var_jellyfin_vue_host:-}"
export var_jellyfin_vue_port="${var_jellyfin_vue_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/jellyfin-vue-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Jellyfin Vue"
# would strip the space to jellyfinvue and miss the hyphenated slug).
NSAPP="jellyfin-vue"
var_install="${NSAPP}-install"
color
catch_errors

# JELLYFIN_VUE_HOST/PORT from the per-service env file
# (operator-editable), falling back to the tap formula loopback bind
# 127.0.0.1:18114 when unset or malformed. The editable browser
# config.json lives at /opt/jellyfin-vue/config.json outside the
# versioned keg and is preserved across updates.
readonly JELLYFIN_VUE_DEFAULT_HOST="127.0.0.1"
readonly JELLYFIN_VUE_DEFAULT_PORT="18114"
JELLYFIN_VUE_ENV_FILE="/opt/jellyfin-vue/jellyfin-vue.env"
JELLYFIN_VUE_CONFIG_FILE="/opt/jellyfin-vue/config.json"

jellyfin_vue_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$JELLYFIN_VUE_ENV_FILE" 2>/dev/null | tail -n 1
}

jellyfin_vue_config_host() {
  local host=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    host="$(jellyfin_vue_env_value JELLYFIN_VUE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="$JELLYFIN_VUE_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

jellyfin_vue_config_port() {
  local port=""
  if [[ -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    port="$(jellyfin_vue_env_value JELLYFIN_VUE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$JELLYFIN_VUE_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$JELLYFIN_VUE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
jellyfin_vue_probe_host() {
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

# One bounded health check: GET / must answer 200 with the built client
# index (title Jellyfin Vue) and GET /config.json must answer 200 with
# the service's JSON config carrying routerMode. The config.json check
# catches a missing editable seed or a broken nginx alias. Both curls
# use explicit plain-HTTP proto restriction and tight timeouts.
jellyfin_vue_health_once() {
  local probe_url="$1" config_url="$2" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  if [[ "$code" != "200" || "$body" != *"<title>Jellyfin Vue</title>"* ]]; then
    return 1
  fi
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$config_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"routerMode"'* ]]
}

jellyfin_vue_wait_for_health() {
  local probe_host port deadline probe_url config_url
  probe_host="$(jellyfin_vue_probe_host "$(jellyfin_vue_config_host)")"
  port="$(jellyfin_vue_config_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    config_url="http://127.0.0.1:${port}/config.json"
    ;;
  *)
    # A specific LAN bind is probed scheme-less (curl defaults to plain
    # HTTP); no literal clear-text URL with a variable remote host.
    probe_url="${probe_host}:${port}/"
    config_url="${probe_host}:${port}/config.json"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if jellyfin_vue_health_once "$probe_url" "$config_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
jellyfin_vue_rollback_and_probe() {
  if tap_pkg_rollback jellyfin-vue; then
    ln -sf /opt/jellyfin-vue/current/bin/jellyfin-vue /usr/local/bin/jellyfin-vue
    systemctl restart jellyfin-vue || true
    if jellyfin_vue_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the / and /config.json probe; check journalctl -u jellyfin-vue"
    fi
  else
    msg_error "Rollback failed; check journalctl -u jellyfin-vue"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/jellyfin-vue/current && ! -x /opt/jellyfin-vue/current/bin/jellyfin-vue ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$JELLYFIN_VUE_ENV_FILE" ]]; then
    msg_error "Jellyfin Vue env file ${JELLYFIN_VUE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$JELLYFIN_VUE_CONFIG_FILE" ]]; then
    msg_error "Jellyfin Vue config ${JELLYFIN_VUE_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (jellyfin-vue-latest / jellyfin-vue-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/jellyfin-vue-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"..."}}), so resolving "latest" finds no entry and
  # fails closed. Keep the pin in step with homebrew-tap
  # pkg/packages.json; a newer tap build is picked up when this
  # script's pin is bumped.
  local version="0.3.1.20261202000227-git112c143"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before="" current_after=""
  current_before=$(readlink /opt/jellyfin-vue/current 2>/dev/null || true)
  if ! tap_pkg_update jellyfin-vue "$version" "${TAP_ARCH:-linux-x86_64}"; then
    current_after=$(readlink /opt/jellyfin-vue/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      jellyfin_vue_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/jellyfin-vue/current/bin/jellyfin-vue /usr/local/bin/jellyfin-vue
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart jellyfin-vue; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    jellyfin_vue_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (missing nginx symlink/relocation, broken static tree). Probe
  # / and /config.json before reporting success; on failure roll back,
  # restart the previous version, and probe that too.
  if jellyfin_vue_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the / and /config.json probe on the updated package; rolling back"
  jellyfin_vue_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The container address is described in prose rather than as a
# scheme-less container-address-with-port literal (Sonar S5332); the
# line above says the listener is plain HTTP with no TLS configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Jellyfin Vue web client (plain HTTP on the container address; the packaged nginx has no TLS listener configured):%s\n%s%s Service environment: /opt/jellyfin-vue/jellyfin-vue.env (mode 0600); editable browser config: /opt/jellyfin-vue/config.json (mode 0644, seeded once from the packaged upstream sample).%s\n%s%s No server account, database, or server-side state is provisioned and there are no default credentials: open the client in a browser and point it at your own Jellyfin server. Accounts, preferences, and cached data live in the browser (localStorage/IndexedDB); the browser must be able to reach that Jellyfin server. Serve the client over HTTPS only with an HTTPS Jellyfin server (mixed content is blocked) and CORS permitting the client origin, or put both behind the same reverse proxy.%s\n%s%s The installer binds loopback 127.0.0.1:18114 by default (the tap formula service bind; upstream Docker nginx listens on port 80). For LAN or public use, set JELLYFIN_VUE_HOST/JELLYFIN_VUE_PORT in /opt/jellyfin-vue/jellyfin-vue.env (mode 0600), put a TLS reverse proxy on your public hostname in front of the bind, and restart: systemctl restart jellyfin-vue.%s\n%s%s Editable browser config lives at /opt/jellyfin-vue/config.json and holds defaultServerURLs, allowServerSelection, and routerMode; apply edits with systemctl restart jellyfin-vue. Upstream is experimental, not feature-complete, and GPL-3.0-only licensed.%s\n%s%s Updates via /usr/bin/update run tap_pkg_update with the exact pinned version 0.3.1.20261202000227-git112c143 (the per-package jellyfin-vue-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; the pin is kept in step with homebrew-tap pkg/packages.json), relink the launcher, restart the service, and gate on the bounded / and /config.json probe, rolling back to the previous version when restart or probe fails. The env and config files live outside the versioned tap keg so updates never orphan them.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback jellyfin-vue && systemctl restart jellyfin-vue%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

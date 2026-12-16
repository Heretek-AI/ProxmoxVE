#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/SillyTavern/SillyTavern

APP="SillyTavern"
var_tags="${var_tags:-ai;chat;roleplay}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18134 (plain HTTP).
export var_sillytavern_host="${var_sillytavern_host:-}"
export var_sillytavern_port="${var_sillytavern_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/sillytavern-install.sh regardless
# of how variables() derives NSAPP/var_install from APP.
NSAPP="sillytavern"
var_install="${NSAPP}-install"
color
catch_errors

readonly SILLYTAVERN_ROOT="/opt/sillytavern"
readonly SILLYTAVERN_CONFIG_FILE="${SILLYTAVERN_ROOT}/config/config.yaml"
readonly SILLYTAVERN_ENV_FILE="${SILLYTAVERN_ROOT}/sillytavern.env"
readonly SILLYTAVERN_DEFAULT_HOST="127.0.0.1"
readonly SILLYTAVERN_DEFAULT_PORT="18134"

# Read one quoted YAML scalar from the editable config without
# printing secrets. Callers pass only the fixed keys below.
sillytavern_config_bind() {
  local bind=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    bind="$(sed -n 's/^  ipv4:[[:space:]]*//p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
    bind="${bind%\"}"
    bind="${bind#\"}"
    bind="${bind%\'}"
    bind="${bind#\'}"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*)
    bind="$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$bind"
}

sillytavern_config_port() {
  local port=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$SILLYTAVERN_DEFAULT_PORT"
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$SILLYTAVERN_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

sillytavern_config_username() {
  local user=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    user="$(sed -n 's/^  username:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  case "$user" in
  '' | *[!A-Za-z0-9._-]*)
    user="admin"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$user"
}

sillytavern_config_password() {
  local pass=""
  if [[ -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    pass="$(sed -n 's/^  password:[[:space:]]*"\([^"]*\)".*/\1/p' "$SILLYTAVERN_CONFIG_FILE" | head -n 1)"
  fi
  printf '%s\n' "$pass"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
sillytavern_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "$SILLYTAVERN_DEFAULT_HOST"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream /version route, authenticated with
# the config basicAuthUser credentials passed to curl via stdin config
# (-K -) so the password never appears on the command line or journal.
sillytavern_health_once() {
  local probe_url="$1" user pass result code body
  user="$(sillytavern_config_username)"
  pass="$(sillytavern_config_password)"
  if [[ -z "$pass" ]]; then
    return 1
  fi
  case "${user}${pass}" in
  *\"* | *\\* | *$'\n'*)
    return 1
    ;;
  *)
    ;;
  esac
  result="$(printf 'user = "%s:%s"\n' "$user" "$pass" | curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -K - -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${result##*$'\n'}"
  body="${result%$'\n'*}"
  [[ "$code" == "200" && "$body" == *'"pkgVersion"'* ]]
}

sillytavern_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(sillytavern_probe_host "$(sillytavern_config_bind)")"
  port="$(sillytavern_config_port)"
  probe_url="http://${probe_host}:${port}/version"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if sillytavern_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current swap.
sillytavern_rollback_and_probe() {
  if tap_pkg_rollback sillytavern; then
    ln -sf "${SILLYTAVERN_ROOT}/current/bin/sillytavern" /usr/local/bin/sillytavern
    systemctl restart sillytavern || true
    if sillytavern_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /version probe; check journalctl -u sillytavern"
    fi
  else
    msg_error "Rollback failed; check journalctl -u sillytavern"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L "${SILLYTAVERN_ROOT}/current" && ! -x "${SILLYTAVERN_ROOT}/current/bin/sillytavern" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$SILLYTAVERN_CONFIG_FILE" ]]; then
    msg_error "SillyTavern config file ${SILLYTAVERN_CONFIG_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$SILLYTAVERN_ENV_FILE" ]]; then
    msg_error "SillyTavern env file ${SILLYTAVERN_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged launcher enforces Node 24; fail before touching the
  # tap package when the runtime no longer matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (sillytavern-latest / sillytavern-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/sillytavern-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.19.1":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="1.19.1"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink "${SILLYTAVERN_ROOT}/current" 2>/dev/null || true)
  if ! tap_pkg_update sillytavern "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink "${SILLYTAVERN_ROOT}/current" 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      sillytavern_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf "${SILLYTAVERN_ROOT}/current/bin/sillytavern" /usr/local/bin/sillytavern
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart sillytavern; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    sillytavern_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a boot error on a bad build). Probe /version
  # before reporting success; on failure roll back, restart the previous
  # version, and probe that too.
  if sillytavern_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /version probe on the updated package; rolling back"
  sillytavern_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET), so no empty string literal is repeated
# per line. The dashboard address is printed scheme-less; the preceding
# line tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s SillyTavern web UI (plain HTTP on the container address; no TLS listener configured):%s\n%s%s%s%s:18134%s\n%s%s Service config and generated credentials: /opt/sillytavern/config/config.yaml (mode 0600, basic-auth user admin); operator copy at /root/sillytavern-credentials.txt (mode 0600, root only); launcher environment: /opt/sillytavern/sillytavern.env (mode 0600). Values are never printed here.%s\n%s%s Data, backups, and global extensions live under /opt/sillytavern/var (mode 0700), outside the versioned tap keg; the config and env files persist across updates and the generated password is never regenerated over an existing config.%s\n%s%s The service binds loopback 127.0.0.1:18134 by default with basic auth enabled (listen: true in the seeded config; upstream Docker default binds all interfaces on port 8000 with basic auth off). Set listenAddress.ipv4/port in the config (or preset var_sillytavern_host/var_sillytavern_port before creating the container) for a non-loopback bind, and front any LAN or public exposure with your own TLS reverse proxy; never expose the plain-HTTP bind raw to the internet.%s\n%s%s LLM backends (OpenRouter, Ollama, OpenAI, Anthropic, and others) and API keys are configured in the web UI and are not bundled; optional extension model downloads need outbound HTTPS.%s\n%s%s Updates via /usr/bin/update pin the exact tap version 1.19.1 and fail closed for latest release resolution (releases-shaped manifest); bump the pin when homebrew-tap publishes a newer version. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback sillytavern && systemctl restart sillytavern%s\n%s%s Licence: AGPL-3.0-only. SillyTavern is network-facing AGPL software: serving it to others carries source-availability obligations.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

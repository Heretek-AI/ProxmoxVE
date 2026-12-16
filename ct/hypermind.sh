#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/lklynet/hypermind

APP="Hypermind"
var_tags="${var_tags:-p2p;fun;social}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-4}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18137 (plain HTTP, front with your own TLS reverse proxy).
export var_hypermind_host="${var_hypermind_host:-}"
export var_hypermind_port="${var_hypermind_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/hypermind-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="hypermind"
var_install="${NSAPP}-install"
color
catch_errors

# HOST/PORT from the per-service env file (operator-editable), falling
# back to the tap formula service bind loopback 127.0.0.1:18137 when
# unset or malformed.
HYPERMIND_ENV_FILE="/opt/hypermind/hypermind.env"

hypermind_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HYPERMIND_ENV_FILE" 2>/dev/null | tail -n 1
}

hypermind_config_host() {
  local host=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    host="$(hypermind_env_value HOST)"
  fi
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

hypermind_config_port() {
  local port=""
  if [[ -s "$HYPERMIND_ENV_FILE" ]]; then
    port="$(hypermind_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18137"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18137"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
hypermind_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the upstream stats API. Hypermind only starts
# listening after its Hyperswarm node has joined the swarm (usually a
# few seconds), then GET /api/stats answers HTTP 200 with JSON carrying
# the live "count" and "totalUnique" fields (src/web/routes/stats.js).
# The probe requires both the 200 status and those JSON keys.
hypermind_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"count"'* && "$body" == *'"totalUnique"'* ]]
}

hypermind_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(hypermind_probe_host "$(hypermind_config_host)")"
  port="$(hypermind_config_port)"
  probe_url="http://${probe_host}:${port}/api/stats"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if hypermind_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
hypermind_rollback_and_probe() {
  if tap_pkg_rollback hypermind; then
    ln -sf /opt/hypermind/current/bin/hypermind /usr/local/bin/hypermind
    systemctl restart hypermind || true
    if hypermind_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/stats probe; check journalctl -u hypermind"
    fi
  else
    msg_error "Rollback failed; check journalctl -u hypermind"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/hypermind/current && ! -x /opt/hypermind/current/bin/hypermind ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$HYPERMIND_ENV_FILE" ]]; then
    msg_error "Hypermind env file ${HYPERMIND_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged launcher enforces Node 24.x; fail before touching the
  # tap package when the runtime no longer matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (hypermind-latest / hypermind-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/hypermind-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.0.1":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="1.0.1"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an
  # unconditional rollback would silently downgrade to .previous on a
  # transient fetch or verification failure.
  local current_before=""
  current_before=$(readlink /opt/hypermind/current 2>/dev/null || true)
  if ! tap_pkg_update hypermind "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/hypermind/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      hypermind_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/hypermind/current/bin/hypermind /usr/local/bin/hypermind
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart hypermind; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    hypermind_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (a bad build, a bind conflict, a missing Node runtime). Probe
  # /api/stats before reporting success; on failure roll back, restart
  # the previous version, and probe that too.
  if hypermind_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/stats probe on the updated package; rolling back"
  hypermind_rollback_and_probe
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no empty string literal is repeated per line (Sonar shell:S1192).
# The dashboard address is printed scheme-less; the preceding line
# tells clients it is plain HTTP with no TLS listener configured.
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Hypermind dashboard (plain HTTP on the container address; the packaged Node server has no TLS listener configured):%s\n%s%s%s%s:18137%s\n%s%s Settings live in /opt/hypermind/hypermind.env (mode 0600). No secrets, database, accounts, or default credentials are required: the P2P node identity is generated in memory at each start and live/total counts reset when the service restarts.%s\n%s%s The service binds loopback 127.0.0.1:18137 by default (the tap formula service bind; HOST/PORT are operator-editable in the env file, and the packaging patch makes the Express listener honour HOST). Front the loopback port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP port raw to the internet.%s\n%s%s Optional non-secret flags in the env file: ENABLE_CHAT=true enables the ephemeral P2P chat, ENABLE_MAP=true the peer map, plus ENABLE_THEMES, VISUAL_LIMIT, MAX_PEERS, MAX_CONNECTIONS, MAX_RELAY_HOPS, PEER_TIMEOUT, HEARTBEAT_INTERVAL, CONNECTION_ROTATION_INTERVAL, MAX_MESSAGE_SIZE, CHAT_RATE_LIMIT, and TOPIC_NAME. The node joins the public Hyperswarm DHT over outbound UDP/TCP: allow egress and NAT/UDP forwarding; upstream recommends host networking for best connectivity.%s\n%s%s Licence: MIT. Hypermind is a joke/novelty P2P project that counts deployments of itself and offers ephemeral chat; upstream separates the Hypermind-Swarm social fork, which is not bundled here.%s\n%s%s Updates: /usr/bin/update runs tap_pkg_update with the exact pinned version 1.0.1 (the per-package hypermind-latest release ships a releases-shaped manifest, so tap_pkg_update latest fails closed; the pin is kept in step with homebrew-tap pkg/packages.json), restarts the service, and gates on the bounded GET /api/stats probe, rolling back to the previous version on failure. The env file lives outside the versioned tap keg so updates never orphan it.%s\n%s%s Health probe: GET /api/stats returns JSON with count, totalUnique, and diagnostics; the live dashboard uses Server-Sent Events. Logs: journalctl -u hypermind. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback hypermind && ln -sf /opt/hypermind/current/bin/hypermind /usr/local/bin/hypermind && systemctl restart hypermind%s' \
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

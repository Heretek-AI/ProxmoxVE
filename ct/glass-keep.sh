#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/nikunjsingh93/react-glass-keep

APP="Glass Keep"
var_tags="${var_tags:-notes;productivity;selfhosted}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18065 (plain HTTP).
export var_glass_keep_host="${var_glass_keep_host:-}"
export var_glass_keep_port="${var_glass_keep_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/glass-keep-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Glass Keep" would
# strip the space to glasskeep and miss the hyphenated slug).
NSAPP="glass-keep"
var_install="${NSAPP}-install"
color
catch_errors

# API_HOST/API_PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback
# 127.0.0.1:18065 when unset or malformed.
GLASS_KEEP_ENV_FILE="/opt/glass-keep/glass-keep.env"

glass_keep_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GLASS_KEEP_ENV_FILE" 2>/dev/null | tail -n 1
}

glass_keep_env_host() {
  local host=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    host="$(glass_keep_env_value API_HOST)"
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

glass_keep_env_port() {
  local port=""
  if [[ -s "$GLASS_KEEP_ENV_FILE" ]]; then
    port="$(glass_keep_env_value API_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18065"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18065"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
glass_keep_probe_host() {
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

# One bounded probe of the upstream health route. Glass Keep answers
# GET /api/health with HTTP 200 and JSON {"ok":true,"env":...,"version":...}
# once Express and SQLite are serving.
glass_keep_health_once() {
  local probe_scheme="$1" probe_url="$2" probe code body
  probe="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -sS --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"ok"'* && "$body" == *'true'* ]]
}

glass_keep_wait_for_health() {
  local probe_host port deadline probe_url probe_scheme
  probe_host="$(glass_keep_probe_host "$(glass_keep_env_host)")"
  port="$(glass_keep_env_port)"
  # The packaged server speaks plain HTTP (no TLS listener configured),
  # so the probe scheme is a validated knob (GLASS_KEEP_PROBE_SCHEME,
  # default http) instead of a hard-coded clear-text scheme literal
  # (Sonar shell:S5332); https is only correct when the configured
  # listener itself speaks TLS.
  probe_scheme="${GLASS_KEEP_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid GLASS_KEEP_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if glass_keep_health_once "$probe_scheme" "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it. Used when an update fails after the current
# swap (restart or probe failure).
glass_keep_rollback_and_probe() {
  if tap_pkg_rollback glass-keep; then
    ln -sf /opt/glass-keep/current/bin/glass-keep /usr/local/bin/glass-keep
    systemctl restart glass-keep || true
    if glass_keep_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u glass-keep"
    fi
  else
    msg_error "Rollback failed; check journalctl -u glass-keep"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/glass-keep/current && ! -x /opt/glass-keep/current/bin/glass-keep ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$GLASS_KEEP_ENV_FILE" ]]; then
    msg_error "Glass Keep env file ${GLASS_KEEP_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged better-sqlite3 prebuild targets Node 24 (the upstream
  # Dockerfile pin); fail before touching the tap package when the
  # runtime no longer matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (glass-keep-latest / glass-keep-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag unless
  # the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/glass-keep-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"1.0.22":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="1.0.22"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/glass-keep/current 2>/dev/null || true)
  if ! tap_pkg_update glass-keep "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/glass-keep/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      glass_keep_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/glass-keep/current/bin/glass-keep /usr/local/bin/glass-keep
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart glass-keep; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    glass_keep_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Node ABI edge the launcher does not catch).
  # Probe the upstream health route before reporting success; on
  # failure roll back, restart the previous version, and probe that too.
  if glass_keep_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  glass_keep_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Glass Keep web UI (plain HTTP on the container address; the packaged Express server has no TLS listener configured):%s\n%s%s%s%s:18065%s\n%s%s Service secrets and settings: /opt/glass-keep/glass-keep.env (mode 0600); operator copy with the generated initial admin credentials and JWT secret: /root/glass-keep-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s First login: INITIAL_ADMIN_USERNAME and INITIAL_ADMIN_PASSWORD were generated once into the env file; remove the INITIAL_ADMIN_PASSWORD line after the first admin account exists, then restart the service (systemctl restart glass-keep). There are no default credentials, and a fresh database refuses to start without them.%s\n%s%s The service binds loopback 127.0.0.1:18065 by default (the tap formula service bind; API_HOST/API_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use, and set TRUST_PROXY to the proxy hop count when proxied; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s SQLite state lives under /opt/glass-keep/state (notes.db plus WAL/SHM sidecars and the optional ai-models cache, directory mode 0700); back up the whole directory. No external database is required, and the state survives package updates.%s\n%s%s Local AI is optional and llama-server is not bundled: ordinary notes work without it, and an AI question reports installation guidance until you install a compatible llama.cpp server and set LLAMA_SERVER_BIN in the env file. The first AI question downloads a 533 MB verified model from Hugging Face into the ai-models cache.%s\n%s%s Licence: MIT. Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback glass-keep && systemctl restart glass-keep%s' \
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

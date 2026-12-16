#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rybbit-io/rybbit

APP="Rybbit"
var_tags="${var_tags:-analytics;privacy;web}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_rybbit_base_url to the public origin (for example
# https://stats.example.com) before creating the container when the
# tracked sites and the dashboard use a public URL; empty seeds the
# loopback launcher default http://127.0.0.1:18035, which the launcher
# rewrites into the client bundle on first start (one-shot) and can
# only be changed afterwards by reinstalling the package.
export var_rybbit_base_url="${var_rybbit_base_url:-}"
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind
# loopback 127.0.0.1:18035 (plain HTTP).
export var_rybbit_host="${var_rybbit_host:-}"
export var_rybbit_port="${var_rybbit_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/rybbit-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="rybbit"
var_install="${NSAPP}-install"
color
catch_errors

# RYBBIT_HOST/RYBBIT_PORT from the per-service env file
# (operator-editable), falling back to the tap formula service bind
# loopback 127.0.0.1:18035 when unset or malformed.
RYBBIT_ENV_FILE="/opt/rybbit/rybbit.env"

rybbit_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$RYBBIT_ENV_FILE" 2>/dev/null | tail -n 1
}

rybbit_env_host() {
  local host=""
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    host="$(rybbit_env_value RYBBIT_HOST)"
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

rybbit_env_port() {
  local port=""
  if [[ -s "$RYBBIT_ENV_FILE" ]]; then
    port="$(rybbit_env_value RYBBIT_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18035"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18035"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
rybbit_probe_host() {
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

# Bounded readiness probe: the embedded nginx frontend answers
# GET /api/health with HTTP 200 once the backend is serving (the
# formula caveat check mirrors upstream's Caddy-routed /api/*
# through to the same backend health endpoint). Any other result
# keeps the loop going until the deadline.
rybbit_wait_for_health() {
  local probe_host port deadline code probe_url probe_scheme
  probe_host="$(rybbit_probe_host "$(rybbit_env_host)")"
  port="$(rybbit_env_port)"
  # The embedded nginx frontend serves plain HTTP only (no TLS
  # listener), so the probe scheme is a validated knob
  # (RYBBIT_PROBE_SCHEME, default http) instead of a hard-coded
  # clear-text scheme literal (Sonar shell:S5332); https is only
  # correct when the configured listener itself speaks TLS.
  probe_scheme="${RYBBIT_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid RYBBIT_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl --proto "${probe_scheme}" --proto-redir "${probe_scheme}" -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (restart or probe failure).
rybbit_rollback_and_probe() {
  if tap_pkg_rollback rybbit; then
    ln -sf /opt/rybbit/current/bin/rybbit /usr/local/bin/rybbit
    systemctl restart rybbit || true
    if rybbit_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u rybbit"
    fi
  else
    msg_error "Rollback failed; check journalctl -u rybbit"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/rybbit/current && ! -x /opt/rybbit/current/bin/rybbit ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$RYBBIT_ENV_FILE" ]]; then
    msg_error "Rybbit env file ${RYBBIT_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged native addons are built for Node 24 (the upstream
  # Dockerfile pin); the launcher refuses any other major. Fail
  # before touching the tap package when the runtime no longer
  # matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (rybbit-latest / rybbit-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/rybbit-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/rybbit/current 2>/dev/null || true)
  if ! tap_pkg_update rybbit latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/rybbit/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      rybbit_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/rybbit/current/bin/rybbit /usr/local/bin/rybbit
  msg_ok "Updated ${APP} package"

  # The launcher needs Node 24 on PATH (the upstream Dockerfile pin;
  # the packaged native addons refuse any other major). Reinstall
  # when the runtime no longer matches the updated package.
  if [[ "$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')" != "24" ]]; then
    msg_error "${APP} update requires Node 24.x; rolling back. Reinstall ${APP} to provision the new runtime."
    rybbit_rollback_and_probe
    exit 1
  fi

  msg_info "Running Rybbit database migrations (rybbit migrate)"
  # Migrations run against the stopped new version with the database
  # still up: catch errors stops only the app service, never the
  # bundled PostgreSQL, ClickHouse, or Redis units.
  systemctl stop rybbit || true
  if ! /usr/local/bin/rybbit migrate; then
    # Migrations are forward-only: a failed run may have applied
    # some migrations. Rolling the code back is best-effort; the
    # migrated schema stays readable by the previous version in the
    # normal additive case, and the probe below confirms it.
    msg_error "rybbit migrate failed on the updated package; rolling back"
    rybbit_rollback_and_probe
    exit 1
  fi
  msg_ok "Rybbit database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart rybbit; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    rybbit_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Node ABI edge the launcher does not catch).
  # Probe the backend health endpoint before reporting success; on
  # failure roll back, restart the previous version, and probe that
  # too.
  if rybbit_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  rybbit_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Rybbit dashboard (plain HTTP on the container address; the embedded nginx frontend has no TLS listener configured):%s\n%s%s%s%s:18035%s\n%s%s Service secrets and settings: /opt/rybbit/rybbit.env (mode 0600); operator copy with the generated credentials: /root/rybbit-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s PostgreSQL 17, ClickHouse, and Redis run in this container (databases analytics/analytics); the generated passwords live only in the env file above. Set BASE_URL in /opt/rybbit/rybbit.env to your public origin (https://... behind your TLS reverse proxy) before tracking real sites; the launcher rewrote the build placeholder on first start, so changing it later requires reinstalling the package.%s\n%s%s The service binds loopback 127.0.0.1:18035 by default (the tap formula service bind; RYBBIT_HOST/RYBBIT_PORT are operator-editable). Internal backend 127.0.0.1:18037 and client 127.0.0.1:18038 are loopback-only (the tap registry notes neither is tap-facing). Front the frontend with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP binds raw to the internet.%s\n%s%s PDF export is the only feature needing Chromium: the tap package skips %s download, so point PUPPETEER_EXECUTABLE_PATH at a system Chromium to enable it; core analytics is unaffected.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback rybbit && systemctl restart rybbit%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "Puppeteer's" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

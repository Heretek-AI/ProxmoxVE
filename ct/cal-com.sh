#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/calcom/cal.com

APP="Cal.com"
var_tags="${var_tags:-scheduling;booking;calendar}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_cal_com_hostname to the public domain (for example
# cal.example.com) before creating the container when public bookings
# are intended; empty seeds the loopback launcher default
# http://127.0.0.1:18020, which the launcher bakes into the static
# chunks on first start and cannot be changed afterwards.
export var_cal_com_hostname="${var_cal_com_hostname:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/cal-com-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Cal.com" would
# not survive lowercasing with the hyphen intact).
NSAPP="cal-com"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service env file (operator-editable), falling back to the tap
# registry port 18020 when unset or malformed.
CAL_COM_ENV_FILE="/opt/cal-com/cal-com.env"

cal_com_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$CAL_COM_ENV_FILE" 2>/dev/null | tail -n 1
}

cal_com_env_port() {
  local port=""
  if [[ -s "$CAL_COM_ENV_FILE" ]]; then
    port="$(cal_com_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18020" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18020"
  fi
  printf '%s\n' "$port"
}

# Node major the packaged deasync prebuild was built for, read from
# the installed keg; falls back to upstream's Dockerfile major (20).
cal_com_required_node_major() {
  local dir=""
  dir="$(find /opt/cal-com/current/libexec/app -type d -path '*/deasync/bin/linux-*-node-*' 2>/dev/null | head -n 1)"
  if [[ -n "$dir" ]]; then
    dir="${dir##*node-}"
    case "$dir" in
    '' | *[!0-9]*)
      # Malformed suffix: fall through to the upstream default below.
      ;;
    *)
      printf '%s\n' "$dir"
      return 0
      ;;
    esac
  fi
  printf '%s\n' "20"
}

cal_com_node_major() {
  node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p'
}

# Bounded login-page probe: Cal.com answers GET /auth/login with a
# 2xx/3xx response once it is serving (unauthenticated). Any other
# result keeps the loop going until the deadline.
cal_com_wait_for_login() {
  local port deadline code
  port="$(cal_com_env_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/auth/login" 2>/dev/null || true)"
    case "$code" in
    2* | 3*)
      return 0
      ;;
    *)
      # Not serving yet; keep probing until the deadline.
      ;;
    esac
    sleep 3
  done
  return 1
}

# Re-apply the keg-local Prisma migrations after a tap upgrade
# (idempotent, forward-only). Uses the env file
# (DATABASE_URL/DATABASE_DIRECT_URL) and the pinned schema + CLI
# staged in the active keg; never prints the database URL.
cal_com_run_migrate() {
  local prisma_cli="/opt/cal-com/current/libexec/app/node_modules/prisma/build/index.js"
  local schema="/opt/cal-com/current/share/cal-com/prisma/schema.prisma"
  if [[ ! -s "$prisma_cli" ]]; then
    msg_error "Prisma CLI not found at ${prisma_cli}; the tap package did not stage it."
    return 1
  fi
  if [[ ! -s "$schema" ]]; then
    schema="$(find /opt/cal-com/current -name schema.prisma -path '*prisma*' -type f 2>/dev/null | head -n 1)"
  fi
  if [[ -z "$schema" || ! -s "$schema" ]]; then
    msg_error "Prisma schema not found under /opt/cal-com/current; the tap package did not stage it."
    return 1
  fi
  set -a
  # shellcheck source=/dev/null
  source "$CAL_COM_ENV_FILE"
  set +a
  node "$prisma_cli" migrate deploy --schema "$schema"
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (migrate, restart, or probe failure).
cal_com_rollback_and_probe() {
  if tap_pkg_rollback cal-com; then
    ln -sf /opt/cal-com/current/bin/cal-com /usr/local/bin/cal-com
    systemctl restart cal-com || true
    if cal_com_wait_for_login; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the login probe; check journalctl -u cal-com"
    fi
  else
    msg_error "Rollback failed; check journalctl -u cal-com"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/cal-com/current && ! -x /opt/cal-com/current/bin/cal-com ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$CAL_COM_ENV_FILE" ]]; then
    msg_error "Cal.com env file ${CAL_COM_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged deasync prebuild is built for one Node major (read
  # from the keg after the swap below); the launcher needs that
  # major on PATH. A missing runtime fails before anything changes.
  if ! command -v node >/dev/null 2>&1; then
    msg_error "${APP} requires Node on PATH (the packaged deasync prebuild ABI); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (cal-com-latest / cal-com-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the cal-com
  # standalone artifact is published this fails closed and leaves
  # the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/cal-com-latest"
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
  current_before=$(readlink /opt/cal-com/current 2>/dev/null || true)
  if ! tap_pkg_update cal-com latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/cal-com/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      cal_com_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/cal-com/current/bin/cal-com /usr/local/bin/cal-com
  msg_ok "Updated ${APP} package"

  # The new keg may carry a deasync prebuild for a different Node
  # major than the running version. Roll back before touching the
  # database when PATH node does not match the new package.
  local required_major=""
  required_major="$(cal_com_required_node_major)"
  if [[ "$(cal_com_node_major)" != "$required_major" ]]; then
    msg_error "${APP} update requires Node ${required_major}.x (found: $(cal_com_node_major)); rolling back. Reinstall ${APP} to provision the new runtime."
    cal_com_rollback_and_probe
    exit 1
  fi

  msg_info "Running Cal.com database migrations (prisma migrate deploy)"
  systemctl stop cal-com || true
  if ! cal_com_run_migrate; then
    # Migrations are forward-only: a failed deploy may have applied
    # some migrations. Rolling the code back is best-effort; the
    # migrated schema stays compatible with the previous version in
    # the normal additive case, and the probe below confirms it.
    msg_error "prisma migrate deploy failed on the updated package; rolling back"
    cal_com_rollback_and_probe
    exit 1
  fi
  msg_ok "Cal.com database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart cal-com; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    cal_com_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Node ABI edge the launcher does not catch).
  # Probe the login page before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if cal_com_wait_for_login; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /auth/login probe on the updated package; rolling back"
  cal_com_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Cal.com login (plain HTTP on loopback inside the container; upstream has no TLS listener):${CL}"
# Scheme-less on purpose: Cal.com serves plain HTTP on port 18020 in
# this install behind your own TLS reverse proxy, and a bare host
# keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18020/auth/login${CL}"
echo -e "${INFO}${YW} Service secrets and settings: /opt/cal-com/cal-com.env (mode 0600); operator copy with the generated credentials: /root/cal-com-credentials.txt (mode 0600, root only, never printed here).${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user calcom); the generated password lives only in the env file above.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18020 by default (the tap formula service bind). Front it with a TLS reverse proxy on your public hostname for public bookings. NEXT_PUBLIC_WEBAPP_URL was baked in at first start: changing it later requires reinstalling the package.${CL}"
echo -e "${INFO}${YW} On first launch the app redirects to /auth/setup to create the first admin account.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback cal-com && systemctl restart cal-com${CL}"

#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Combodo/iTop

APP="iTop"
var_tags="${var_tags:-itsm;cmdb;business}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Optional bind overrides, honoured the same way in the ct and install
# scripts: empty keeps the tap formula service bind loopback
# 127.0.0.1:18050 (plain HTTP).
export var_itop_host="${var_itop_host:-}"
export var_itop_port="${var_itop_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/itop-install.sh regardless of how
# variables() derives NSAPP/var_install from APP.
NSAPP="itop"
var_install="${NSAPP}-install"
color
catch_errors

# HOST/PORT from the per-service env file (operator-editable), falling
# back to the tap formula service bind loopback 127.0.0.1:18050 when
# unset or malformed.
ITOP_ENV_FILE="/opt/itop/itop.env"
ITOP_DEFAULT_HOST="127.0.0.1"
ITOP_DEFAULT_PORT="18050"

itop_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$ITOP_ENV_FILE" 2>/dev/null | tail -n 1
}

itop_config_host() {
  local host=""
  if [[ -s "$ITOP_ENV_FILE" ]]; then
    host="$(itop_env_value ITOP_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9._-]*)
    host="$ITOP_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

itop_config_port() {
  local port=""
  if [[ -s "$ITOP_ENV_FILE" ]]; then
    port="$(itop_env_value ITOP_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="$ITOP_DEFAULT_PORT"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$ITOP_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
itop_probe_host() {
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

# Bounded root probe: iTop answers GET / with a 2xx or 3xx status once
# nginx and php-fpm are serving (the formula caveat check; before setup
# the root redirects to /setup/). Any other result keeps the loop going
# until the deadline. The server speaks plain HTTP only, so the probe
# pins curl to HTTP; non-loopback binds stay scheme-less host:port.
itop_wait_for_health() {
  local probe_host port deadline code probe_url
  probe_host="$(itop_probe_host "$(itop_config_host)")"
  port="$(itop_config_port)"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl --proto '=http' --proto-redir '=http' -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or the service failed); keep probing.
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

  if [[ ! -L /opt/itop/current && ! -x /opt/itop/current/bin/itop ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$ITOP_ENV_FILE" ]]; then
    msg_error "iTop env file ${ITOP_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (itop-latest / itop-<version>, both with --latest=false),
  # never the repository-wide latest, so point tap-pkg at the
  # per-package tag unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/itop-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately (3.3.0-1, the upstream release
  # zip the homebrew-tap formula installs). The per-package release
  # ships a releases-shaped manifest, so tap_pkg_update "latest" would
  # fail closed; bump this pin in step with the tap formula/package.
  local version="3.3.0-1"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before
  current_before=$(readlink /opt/itop/current 2>/dev/null || true)
  if ! tap_pkg_update itop "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after
    current_after=$(readlink /opt/itop/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback itop || msg_error "Rollback failed"
      ln -sf /opt/itop/current/bin/itop /usr/local/bin/itop 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/itop/current/bin/itop /usr/local/bin/itop
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart itop; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback itop; then
      ln -sf /opt/itop/current/bin/itop /usr/local/bin/itop
      systemctl restart itop || true
    else
      msg_error "Rollback failed; check journalctl -u itop"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a broken nginx or php-fpm host binary). Probe the
  # loopback root before reporting success; on failure roll back,
  # restart the previous version, and probe that too. The env file and
  # the live web tree under /opt/itop/var/itop are never touched here.
  if itop_wait_for_health; then
    msg_ok "Updated successfully!"
    msg_info "Note: the tap package update refreshes the pristine keg under /opt/itop/current only; the live web tree at /opt/itop/var/itop/web is preserved by design. Follow the tap formula upgrade procedure (back up the live tree, replace its code preserving conf/, data/, log/, extensions/, env-*/ and .itop-tree-complete, chmod u+w conf/production/config-itop.php, restart, run the upgrade wizard at /setup/, then chmod 400 the config) to apply the new iTop code."
    exit 0
  fi
  msg_error "${APP} did not pass the loopback probe on the updated package; rolling back"
  if tap_pkg_rollback itop; then
    ln -sf /opt/itop/current/bin/itop /usr/local/bin/itop
    systemctl restart itop || true
    if itop_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the loopback probe; check journalctl -u itop"
    fi
  else
    msg_error "Rollback failed; check journalctl -u itop"
  fi
  exit 1
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s args,
# reset hoisted into CL_RESET) and printed with a single echo, so no
# repeated empty string literal is emitted per line (Sonar shell:S1192).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s iTop web UI (plain HTTP on loopback inside the container; the launcher serves nginx + php-fpm):%s\n%s%s%shttp://127.0.0.1:%s/%s\n%s%s Complete the setup wizard at /setup/ (the root redirects there on first start): enter 127.0.0.1 (not localhost) as the database server with database/user itop and the generated password from /opt/itop/itop.env (mode 0600) or /root/itop-db-credentials.txt (mode 0600, root only; secrets are never printed here), the administrator account, and the Graphviz dot path /usr/bin/dot.%s\n%s%s MariaDB runs in this container and the generated iTop database password lives only in the mode-0600 files above; the wizard writes /opt/itop/var/itop/web/conf/production/config-itop.php (chmod 400 it after setup; make it writable again only for a setup/upgrade run). The pristine keg at /opt/itop/current stays untouched and /opt/itop/var/itop/web is the live tree.%s\n%s%s The service binds loopback 127.0.0.1:18050 by default (the tap formula service bind; ITOP_HOST/ITOP_PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname before LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s iTop 3.3 supports PHP 8.2-8.4 only and needs the provisioned php8.4 packages, nginx and graphviz; the installer verifies the standalone launcher points at runtimes available on this host before enabling the service.%s\n%s%s Upgrades are manual for the live tree: /usr/bin/update runs tap_pkg_update pinned to 3.3.0-1 (the itop-latest release ships a releases-shaped manifest, so latest resolution fails closed), swaps the pristine keg, restarts and probes with rollback, but preserves /opt/itop/var/itop/web; replace its code preserving conf/, data/, log/, extensions/, env-*/ and .itop-tree-complete, then run the upgrade wizard at /setup/ and chmod 400 the config again.%s\n%s%s Licensing: AGPL-3.0-only (Combodo/iTop). No standalone itop package is registered in homebrew-tap pkg/packages.json yet (the open tap formula is bottle-only); install fails closed until the tap publishes an itop-latest release.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback itop && systemctl restart itop%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${ITOP_DEFAULT_PORT}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

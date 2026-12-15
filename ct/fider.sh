#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getfider/fider

APP="Fider"
var_tags="${var_tags:-social;feedback;community}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_fider_base_url to the public URL users open (for example
# https://feedback.example.com) before creating the container when
# real use behind a TLS reverse proxy is intended; empty seeds the
# loopback http://127.0.0.1:18026, which only works for the local
# health probe.
export var_fider_base_url="${var_fider_base_url:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/fider-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="fider"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service env file (operator-editable, mode 0600), falling back
# to the tap formula service bind 127.0.0.1:18026 when unset or
# malformed. It holds the PostgreSQL password and JWT secret.
FIDER_ENV_FILE="/opt/fider/fider.env"

fider_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$FIDER_ENV_FILE" 2>/dev/null | tail -n 1
}

fider_env_port() {
  local port=""
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    port="$(fider_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18026"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18026"
  fi
  printf '%s\n' "$port"
}

fider_env_host() {
  local host=""
  if [[ -s "$FIDER_ENV_FILE" ]]; then
    host="$(fider_env_value HOST)"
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

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
fider_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# Bounded health probe: Fider answers GET /_health with HTTP 200
# once it is serving (the formula caveat check, also exposed as the
# launcher ping subcommand). Any other result keeps the loop going
# until the deadline.
fider_wait_for_health() {
  local bind port host deadline code probe_url
  bind="$(fider_env_host)"
  port="$(fider_env_port)"
  host="$(fider_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/_health"
    ;;
  *)
    probe_url="${host}:${port}/_health"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Run the explicit schema migrations with values read back from the
# env file (fider migrate). The server itself never migrates, so
# this runs once before first start and again after upgrades;
# re-running it is idempotent (pending migrations only). Values are
# passed explicitly and never printed or sourced: the env file is a
# systemd EnvironmentFile, not a shell script.
fider_run_migrate() {
  local database_url="" jwt_value="" base_url="" email_noreply="" smtp_host="" smtp_port="" host="" port=""
  database_url="$(fider_env_value DATABASE_URL)"
  jwt_value="$(fider_env_value JWT_SECRET)"
  base_url="$(fider_env_value BASE_URL)"
  email_noreply="$(fider_env_value EMAIL_NOREPLY)"
  smtp_host="$(fider_env_value EMAIL_SMTP_HOST)"
  smtp_port="$(fider_env_value EMAIL_SMTP_PORT)"
  host="$(fider_env_value HOST)"
  port="$(fider_env_value PORT)"
  if [[ -z "$database_url" || -z "$jwt_value" || -z "$base_url" || -z "$email_noreply" || -z "$smtp_host" || -z "$smtp_port" ]]; then
    msg_error "Fider environment file ${FIDER_ENV_FILE} is missing a required value (DATABASE_URL, JWT_SECRET, BASE_URL, EMAIL_NOREPLY, EMAIL_SMTP_HOST or EMAIL_SMTP_PORT); refusing to run migrations."
    return 1
  fi
  DATABASE_URL="$database_url" JWT_SECRET="$jwt_value" BASE_URL="$base_url" EMAIL_NOREPLY="$email_noreply" EMAIL_SMTP_HOST="$smtp_host" EMAIL_SMTP_PORT="$smtp_port" HOST="${host:-127.0.0.1}" PORT="${port:-18026}" /usr/local/bin/fider migrate
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (migrate, restart, or probe failure).
fider_rollback_and_probe() {
  if tap_pkg_rollback fider; then
    ln -sf /opt/fider/current/bin/fider /usr/local/bin/fider
    systemctl restart fider || true
    if fider_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /_health probe; check journalctl -u fider"
    fi
  else
    msg_error "Rollback failed; check journalctl -u fider"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/fider/current && ! -x /opt/fider/current/bin/fider ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$FIDER_ENV_FILE" ]]; then
    msg_error "Fider env file ${FIDER_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (fider-latest / fider-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE. Until the fider
  # standalone artifact is published this fails closed and leaves
  # the running version alone.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/fider-latest"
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
  current_before=$(readlink /opt/fider/current 2>/dev/null || true)
  if ! tap_pkg_update fider latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/fider/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      fider_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/fider/current/bin/fider /usr/local/bin/fider
  msg_ok "Updated ${APP} package"

  # The server itself never migrates, so apply the new package
  # migrations explicitly while the service is stopped (idempotent:
  # pending migrations only), then restart it below.
  msg_info "Running Fider database migrations (fider migrate)"
  systemctl stop fider || true
  if ! fider_run_migrate; then
    # Migrations are forward-only: a failed run may have applied
    # some migrations. Rolling the code back is best-effort; the
    # migrated schema stays compatible with the previous version in
    # the normal additive case, and the probe confirms it.
    msg_error "fider migrate failed on the updated package; rolling back"
    fider_rollback_and_probe
    exit 1
  fi
  msg_ok "Fider database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart fider; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    fider_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve. Probe the health endpoint before reporting success; on
  # failure roll back, restart the previous version, and probe
  # that too.
  if fider_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /_health probe on the updated package; rolling back"
  fider_rollback_and_probe
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Fider health endpoint (plain HTTP on loopback inside the container; upstream has no TLS listener):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://127.0.0.1:18026/_health${CL}"
echo -e "${INFO}${YW} Service secrets and settings: /opt/fider/fider.env (mode 0600); operator copy with the generated credentials: /root/fider-credentials.txt (mode 0600, root only, never printed here). The PostgreSQL password also lives in /root/fider-db-credentials.txt (mode 0600).${CL}"
echo -e "${INFO}${YW} PostgreSQL 16 runs in this container (database and user fider); the generated password lives only in the env file and credentials files above.${CL}"
echo -e "${INFO}${YW} The service binds loopback 127.0.0.1:18026 by default (the tap formula service bind). Set BASE_URL in /opt/fider/fider.env to the public URL users open, front it with a TLS reverse proxy on your public hostname, and restart: systemctl restart fider.${CL}"
echo -e "${INFO}${YW} Set EMAIL_NOREPLY / EMAIL_SMTP_HOST / EMAIL_SMTP_PORT in the env file to a real SMTP server for notification mail; the seeded local SMTP host will not deliver. Never rotate the JWT secret casually: a new secret logs all users out.${CL}"
echo -e "${INFO}${YW} Database migrations are explicit (fider migrate): the installer runs them once before first start and the updater runs them after every tap upgrade, before restart.${CL}"
echo -e "${INFO}${YW} Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback fider && systemctl restart fider${CL}"

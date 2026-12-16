#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/elie222/inbox-zero

APP="Inbox Zero"
var_tags="${var_tags:-email;ai;productivity}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_inbox_zero_base_url to the public origin (for example
# https://mail.example.com) before creating the container when Gmail
# OAuth callbacks and webhooks use a public URL; empty seeds the
# loopback launcher default http://127.0.0.1:18057, which the launcher
# rewrites into the client bundle on first start (one-shot) and can
# only be changed afterwards by reinstalling the package.
export var_inbox_zero_base_url="${var_inbox_zero_base_url:-}"
# Optional bind overrides, honoured the same way in the ct and
# install scripts: empty keeps the tap formula service bind
# loopback 127.0.0.1:18057 (plain HTTP).
export var_inbox_zero_host="${var_inbox_zero_host:-}"
export var_inbox_zero_port="${var_inbox_zero_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/inbox-zero-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Inbox Zero"
# would strip the space to inboxzero and miss the hyphenated slug).
NSAPP="inbox-zero"
var_install="${NSAPP}-install"
color
catch_errors

# HOSTNAME/PORT from the per-service env file (operator-editable),
# falling back to the tap formula service bind loopback
# 127.0.0.1:18057 when unset or malformed.
INBOX_ZERO_ENV_FILE="/opt/inbox-zero/inbox-zero.env"

inbox_zero_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$INBOX_ZERO_ENV_FILE" 2>/dev/null | tail -n 1
}

inbox_zero_config_host() {
  local host=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    host="$(inbox_zero_env_value HOSTNAME)"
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

inbox_zero_config_port() {
  local port=""
  if [[ -s "$INBOX_ZERO_ENV_FILE" ]]; then
    port="$(inbox_zero_env_value PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18057"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18057"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
inbox_zero_probe_host() {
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

# One bounded probe of the upstream health route. In upstream v2.30.0
# (apps/web/app/api/health/route.ts) GET /api/health answers HTTP 200
# with JSON {"status":"ok"} when no x-health-api-key header is sent.
# That route is a lightweight liveness check and does not query the
# database; database readiness is gated separately by running
# prisma migrate deploy before the service starts. The probe checks
# both the 200 status and the status/ok tokens in the body.
inbox_zero_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *'"status"'* && "$body" == *'"ok"'* ]]
}

inbox_zero_wait_for_health() {
  local probe_host port deadline probe_url
  probe_host="$(inbox_zero_probe_host "$(inbox_zero_config_host)")"
  port="$(inbox_zero_config_port)"
  probe_url="http://${probe_host}:${port}/api/health"
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if inbox_zero_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Run the keg-local Prisma migrations (idempotent). Uses the env file
# (DATABASE_URL/DIRECT_URL) and the pinned schema, config and CLI
# staged in the tap keg; never prints the database URL.
inbox_zero_run_migrate() {
  local prisma_cli="/opt/inbox-zero/current/libexec/prisma-cli/node_modules/prisma/build/index.js"
  local prisma_modules="/opt/inbox-zero/current/libexec/prisma-cli/node_modules"
  local prisma_config="/opt/inbox-zero/current/share/inbox-zero/prisma.config.ts"
  if [[ ! -s "$prisma_cli" ]]; then
    msg_error "Prisma CLI not found at ${prisma_cli}; the tap package did not stage it."
    return 1
  fi
  if [[ ! -s "$prisma_config" ]]; then
    msg_error "Prisma config not found at ${prisma_config}; the tap package did not stage it."
    return 1
  fi
  (
    set -a
    # shellcheck source=/dev/null
    source "$INBOX_ZERO_ENV_FILE"
    set +a
    NODE_PATH="$prisma_modules" node "$prisma_cli" migrate deploy --config "$prisma_config"
  )
}

# Roll the tap package back, relink the launcher, restart the
# previous version, and probe it. Used when an update fails after
# the current swap (migrate, restart, or probe failure).
inbox_zero_rollback_and_probe() {
  if tap_pkg_rollback inbox-zero; then
    ln -sf /opt/inbox-zero/current/bin/inbox-zero /usr/local/bin/inbox-zero
    systemctl restart inbox-zero || true
    if inbox_zero_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /api/health probe; check journalctl -u inbox-zero"
    fi
  else
    msg_error "Rollback failed; check journalctl -u inbox-zero"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/inbox-zero/current && ! -x /opt/inbox-zero/current/bin/inbox-zero ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi
  if [[ ! -s "$INBOX_ZERO_ENV_FILE" ]]; then
    msg_error "Inbox Zero env file ${INBOX_ZERO_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  # The packaged Next.js standalone build targets Node 24 (the
  # upstream Dockerfile pin); fail before touching the tap package
  # when the runtime no longer matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (inbox-zero-latest / inbox-zero-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/inbox-zero-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  # The version is pinned deliberately. tap_pkg_update's "latest"
  # resolution reads a manifest with a top-level packages/artifacts
  # array, but the per-package tap release ships a releases-shaped
  # manifest ({"schema_version":1,"package":...,"latest":...,
  # "releases":{"2.30.0":{"linux-x86_64":{...}}}}), so resolving
  # "latest" finds no entry and fails closed. Keep the pin in step with
  # homebrew-tap pkg/packages.json; a newer tap build is picked up when
  # this script's pin is bumped.
  local version="2.30.0"

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps current after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed current; an unconditional
  # rollback would silently downgrade to .previous on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/inbox-zero/current 2>/dev/null || true)
  if ! tap_pkg_update inbox-zero "$version" "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/inbox-zero/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      inbox_zero_rollback_and_probe
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/inbox-zero/current/bin/inbox-zero /usr/local/bin/inbox-zero
  msg_ok "Updated ${APP} package"

  msg_info "Running Inbox Zero database migrations (prisma migrate deploy)"
  # Migrations run against the stopped new version with the database
  # still up: catch_errors stops only the app service, never the
  # bundled PostgreSQL unit.
  systemctl stop inbox-zero || true
  if ! inbox_zero_run_migrate; then
    # Migrations are forward-only: a failed deploy may have applied
    # some migrations. Rolling the code back is best-effort; the
    # migrated schema stays compatible with the previous version in
    # the normal additive case, and the probe below confirms it.
    msg_error "prisma migrate deploy failed on the updated package; rolling back"
    inbox_zero_rollback_and_probe
    exit 1
  fi
  msg_ok "Inbox Zero database migrations applied"

  msg_info "Restarting Service"
  if ! systemctl restart inbox-zero; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    inbox_zero_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Next.js boot error on a bad build). Probe the
  # upstream health route before reporting success; on failure roll
  # back, restart the previous version, and probe that too.
  if inbox_zero_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /api/health probe on the updated package; rolling back"
  inbox_zero_rollback_and_probe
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
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Inbox Zero dashboard (plain HTTP on the container address; the packaged Next.js server has no TLS listener configured):%s\n%s%s%s%s:18057%s\n%s%s Service secrets and settings: /opt/inbox-zero/inbox-zero.env (mode 0600); operator copy with the generated credentials: /root/inbox-zero-credentials.txt (mode 0600, root only, never printed here).%s\n%s%s Google OAuth/PubSub values and DEFAULT_LLM_PROVIDER are seeded as placeholders (GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, GOOGLE_PUBSUB_TOPIC_NAME); add your LLM provider key and replace them in the env file, then restart the service (systemctl restart inbox-zero) before connecting Gmail or Outlook. The generated database, auth, and email-encryption secrets are real and preserved across reinstalls.%s\n%s%s PostgreSQL 16 runs in this container (database and user inboxzero); the generated password lives only in the files above. The keg-local prisma migrate deploy has been applied; updates re-run it automatically.%s\n%s%s The service binds loopback 127.0.0.1:18057 by default (the tap formula service bind; HOSTNAME/PORT are operator-editable in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose the plain-HTTP bind raw to the internet.%s\n%s%s NEXT_PUBLIC_BASE_URL is written into the build placeholders on first start only (one-shot): changing the public origin afterwards requires reinstalling the package. Set var_inbox_zero_base_url before creating the container.%s\n%s%s Scheduled jobs do not run inside the web process (upstream compose cron loops are not bundled): with CRON_SECRET set in the env file, schedule /api/cron/scheduled-actions, /api/cron/automation-jobs, /api/resend/digest/all, /api/meeting-briefs, /api/follow-up-reminders, and /api/watch/all from your own scheduler, or those features silently stop. Redis/Upstash is optional and external; the BullMQ worker is not bundled (the default internal queue backend needs no worker).%s\n%s%s Licence: AGPLv3 with additional terms plus a separate Commercial Licence for apps/web/ee; review upstream terms before business use.%s\n%s%s Rollback: source /usr/local/lib/heretek/tap-pkg.func && tap_pkg_rollback inbox-zero && systemctl restart inbox-zero%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

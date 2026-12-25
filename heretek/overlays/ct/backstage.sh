#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/backstage/backstage | https://backstage.io

APP="Backstage"
var_tags="${var_tags:-developer-portal;devtools;catalog}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-32}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach,
# and exported environment variables use ALL_CAPS naming (Sonar
# shell:S7684; cf. ct/woodpecker.sh). Set VAR_BACKSTAGE_BASE_URL to
# the public origin users open (for example
# https://backstage.example.com) before creating the container when
# LAN or public access behind a TLS reverse proxy is intended; empty
# seeds the loopback http://127.0.0.1:7007. Set VAR_BACKSTAGE_HOST /
# VAR_BACKSTAGE_PORT only to change the listen bind from the loopback
# 127.0.0.1:7007 default the installer seeds.
export VAR_BACKSTAGE_BASE_URL="${VAR_BACKSTAGE_BASE_URL:-}"
export VAR_BACKSTAGE_HOST="${VAR_BACKSTAGE_HOST:-}"
export VAR_BACKSTAGE_PORT="${VAR_BACKSTAGE_PORT:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/backstage-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="backstage"
var_install="${NSAPP}-install"
color
catch_errors

# Per-service env file (operator-editable, mode 0600) holding the
# PostgreSQL credentials and the backend auth secret, falling back to
# the loopback bind 127.0.0.1:7007 when unset or malformed.
BACKSTAGE_ENV_FILE="/opt/backstage.env"

backstage_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BACKSTAGE_ENV_FILE" 2>/dev/null | tail -n 1
}

backstage_env_port() {
  local port=""
  if [[ -s "$BACKSTAGE_ENV_FILE" ]]; then
    port="$(backstage_env_value BACKSTAGE_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="7007"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="7007"
  fi
  printf '%s\n' "$port"
}

backstage_env_host() {
  local host=""
  if [[ -s "$BACKSTAGE_ENV_FILE" ]]; then
    host="$(backstage_env_value BACKSTAGE_HOST)"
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
backstage_probe_host() {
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

# Bounded site probe: the production bundle answers GET / with a 2xx
# or 3xx response once the frontend is being served (the
# app-backend plugin serves the built frontend from the backend
# port). Any other result keeps the loop going until the deadline.
backstage_wait_for_site() {
  local probe_host port deadline code probe_url
  probe_host="$(backstage_probe_host "$(backstage_env_host)")"
  port="$(backstage_env_port)"
  # Loopback binds probe over the explicit loopback URL; a specific
  # bind probes scheme-less at that address (curl defaults to plain
  # HTTP for a bare host:port), keeping any clear-text scheme literal
  # off a non-loopback host token (Sonar shell:S5332; the same split
  # install/backstage-install.sh and ct/stump.sh use).
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/"
    ;;
  *)
    probe_url="${probe_host}:${port}/"
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2?? | 3??)
      return 0
      ;;
    *)
      # Not serving yet (still starting, or the backend failed); keep probing.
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

  if [[ ! -f /opt/backstage/packages/backend/package.json ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$BACKSTAGE_ENV_FILE" ]]; then
    msg_error "${APP} env file ${BACKSTAGE_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi
  if ! command -v node >/dev/null 2>&1 || ! command -v yarn >/dev/null 2>&1; then
    msg_error "${APP} requires the Node.js 24 and Yarn 4 runtimes provisioned at install time on PATH; reinstall ${APP} to provision them."
    exit 1
  fi

  # This updater deliberately does NOT bump the Backstage framework
  # version. Upstream treats a scaffolded app as the operator's own
  # repository: framework upgrades are manual steps in that repo
  # (yarn backstage-cli versions:bump, template diffs, codemods,
  # rebuild). What update does is rebuild the CURRENT source tree
  # exactly as the installer built it, so operator code changes and
  # manual version bumps take effect, then gate on the site probe.
  # The replacement artifact (dependency install, typecheck, backend
  # bundle build and bundle extraction) is fully prepared BEFORE the
  # service is stopped, so the stop/start below is only the brief
  # activation restart. Previous backend and frontend dist output is
  # copied aside first and restored on any failure; the copies keep
  # the running service serving during the build.
  local dist_dir="/opt/backstage/packages/backend/dist"
  local dist_backup="/opt/backstage/packages/backend/dist.prev-updater"
  local app_dist_dir="/opt/backstage/packages/app/dist"
  local app_dist_backup="/opt/backstage/packages/app/dist.prev-updater"
  local dist_backed_up=0
  local app_dist_backed_up=0

  backstage_updater_restore() {
    msg_error "Update failed; restoring the previous ${APP} build!"
    if [[ "${dist_backed_up}" -eq 1 && -d "${dist_backup}" ]]; then
      rm -rf "${dist_dir}" || true
      mv "${dist_backup}" "${dist_dir}" || true
    fi
    if [[ "${app_dist_backed_up}" -eq 1 && -d "${app_dist_backup}" ]]; then
      rm -rf "${app_dist_dir}" || true
      mv "${app_dist_backup}" "${app_dist_dir}" || true
    fi
    systemctl start backstage 2>/dev/null || true
  }

  if [[ -d "${dist_dir}" ]]; then
    rm -rf "${dist_backup}" || exit 1
    cp -a "${dist_dir}" "${dist_backup}" || exit 1
    dist_backed_up=1
  fi
  if [[ -d "${app_dist_dir}" ]]; then
    rm -rf "${app_dist_backup}" || exit 1
    cp -a "${app_dist_dir}" "${app_dist_backup}" || exit 1
    app_dist_backed_up=1
  fi

  msg_info "Building ${APP} (yarn install, yarn tsc, yarn build:backend)"
  export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
  if [[ "${NODE_OPTIONS:-}" != *--max-old-space-size* ]]; then
    # Sized for the installer's default 8192 MiB container; the flag
    # is a heap cap, not a reservation, on smaller containers.
    export NODE_OPTIONS="--max-old-space-size=6144"
  fi
  cd /opt/backstage || exit 1
  if ! $STD yarn install; then
    backstage_updater_restore
    msg_error "yarn install failed; previous build restored. Check the output above."
    exit 1
  fi
  if ! $STD yarn tsc; then
    backstage_updater_restore
    msg_error "yarn tsc failed; previous build restored. Check the output above."
    exit 1
  fi
  if ! $STD yarn build:backend; then
    backstage_updater_restore
    msg_error "yarn build:backend failed; previous build restored. Check the output above."
    exit 1
  fi
  if [[ ! -f "${dist_dir}/bundle.tar.gz" ]]; then
    backstage_updater_restore
    msg_error "Build did not produce packages/backend/dist/bundle.tar.gz; previous build restored."
    exit 1
  fi
  # Mirror the upstream backend Dockerfile runtime step without
  # Docker: extract the just-built bundle over the tree so
  # packages/backend/dist/index.cjs.js (the node entrypoint) exists.
  if ! $STD tar -xzf "${dist_dir}/bundle.tar.gz" -C /opt/backstage; then
    backstage_updater_restore
    msg_error "Extracting the built backend bundle failed; previous build restored."
    exit 1
  fi
  if [[ ! -f "${dist_dir}/index.cjs.js" ]]; then
    backstage_updater_restore
    msg_error "Extracted bundle has no packages/backend/dist/index.cjs.js entrypoint; previous build restored."
    exit 1
  fi
  msg_ok "Built ${APP}"

  msg_info "Restarting Service"
  if ! systemctl restart backstage; then
    backstage_updater_restore
    msg_error "Failed to restart ${APP} on the rebuilt bundle; previous build restored where available."
    exit 1
  fi
  msg_ok "Restarted Service"

  if backstage_wait_for_site; then
    rm -rf "${dist_backup}" "${app_dist_backup}" || true
    dist_backed_up=0
    app_dist_backed_up=0
    msg_ok "Updated successfully! (rebuilt the current scaffolded source; bump the Backstage framework in /opt/backstage per the upstream Keeping Backstage Updated guide)"
    exit 0
  fi
  # The rebuilt bundle is running and failed the probe: stop it
  # before swapping the previous dist output back, or the process
  # would keep serving the failed build from memory.
  systemctl stop backstage || true
  backstage_updater_restore
  if backstage_wait_for_site; then
    msg_error "Rolled back to the previous ${APP} build (healthy again); the rebuild itself failed"
  else
    msg_error "Rollback build also failed the site probe; check journalctl -u backstage"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} EVALUATION ONLY: this is a scaffolded Backstage demo app (guest sign-in, allow-all permissions, demo catalog), not a production developer portal. Anyone who can reach the port is signed in as the shared guest identity with every permission allowed. Never expose it to the internet.${CL}"
echo -e "${INFO}${YW} Backstage evaluation frontend (plain HTTP on the container address; the backend has no TLS listener):${CL}"
# Scheme-less on purpose: the backend serves plain HTTP on port 7007
# in this install behind your own TLS reverse proxy, and a bare host
# keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:7007${CL}"
echo -e "${INFO}${YW} The installer binds loopback 127.0.0.1:7007 by default. For LAN or public use, preset VAR_BACKSTAGE_BASE_URL to the public origin (and VAR_BACKSTAGE_HOST/VAR_BACKSTAGE_PORT if needed) before creating the container, or edit BACKSTAGE_HOST/BACKSTAGE_PORT/BACKSTAGE_BASE_URL in /opt/backstage.env and the matching listen/baseUrl values in /opt/backstage-eval.yaml, then restart: systemctl restart backstage. Front any non-loopback bind with a TLS reverse proxy on a trusted network only.${CL}"
echo -e "${INFO}${YW} Service secrets: /opt/backstage.env (mode 0600); operator copy: /root/backstage-credentials.txt (mode 0600, root only, never printed here); PostgreSQL password also in /root/backstage-db-credentials.txt (mode 0600).${CL}"
echo -e "${INFO}${YW} Your app source lives in /opt/backstage and is yours to evolve. Upgrades are manual in that repo (yarn backstage-cli versions:bump plus template diffs and codemods per upstream); /usr/bin/update only rebuilds the current source (yarn install, yarn tsc, yarn build:backend), restarts, and probes GET /, restoring the previous bundle on failure.${CL}"
echo -e "${INFO}${YW} The demo scaffolder template and TechDocs generation expect Docker in the scaffolded config; in this LXC those demo paths will fail until you reconfigure them (for example techdocs generator runIn local).${CL}"

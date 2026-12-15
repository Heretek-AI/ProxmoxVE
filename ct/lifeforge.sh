#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Lifeforge-app/lifeforge

APP="LifeForge"
var_tags="${var_tags:-productivity;personal;notes}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/lifeforge-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="lifeforge"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/lifeforge/VERSION || ! -f /opt/lifeforge/env/.env.local ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_commit
  current_commit="$(cat /opt/lifeforge/VERSION)"
  [[ "$current_commit" =~ ^[0-9a-f]{40}$ ]] || {
    msg_error "Cannot read the installed ${APP} commit from /opt/lifeforge/VERSION; refusing to update blind."
    exit 1
  }

  # LifeForge (Lifeforge-app/lifeforge) publishes no release binaries
  # or Docker images on main; the documented Docker path still
  # describes the retired PocketBase backend. Releases are just branch
  # snapshots (pocketbase-final, legacy-final), so the honest "latest"
  # is the newest commit on upstream main. Resolve it (and reject
  # anything that is not a plain 40-hex SHA) before touching the
  # running service; log noise in the response (rtk compression) is
  # filtered by extracting only lines that are exactly a SHA.
  local latest_commit
  latest_commit="$(
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      'https://api.github.com/repos/Lifeforge-app/lifeforge/commits/main' |
      jq -r '.sha // empty' 2>/dev/null | grep -E '^[0-9a-f]{40}$' | head -n 1
  )"
  [[ "$latest_commit" =~ ^[0-9a-f]{40}$ ]] || {
    msg_error "Could not resolve the latest ${APP} commit from GitHub; leaving ${current_commit:0:12} unchanged."
    exit 1
  }

  if [[ "$latest_commit" == "$current_commit" ]]; then
    msg_ok "${APP} ${latest_commit:0:12} already installed; nothing to do."
    exit 0
  fi

  # Rollback: restore the previous commit tree and env pin, then
  # restart through the same units the installer created. The env file
  # is never modified by an update (secrets and the operator's
  # VITE_API_HOST/CORS values survive); this only restores the source
  # tree and rebuild artifact set. Guarded so an errexit abort cannot
  # strand the service stopped with the new commit half-deployed.
  rollback() {
    msg_error "${APP} ${latest_commit:0:12} failed; attempting to restore previous tree and restart."
    if [[ ! -d /opt/lifeforge.prev ]]; then
      msg_error "Previous tree /opt/lifeforge.prev is missing; manual recovery required - check journalctl -u lifeforge -u lifeforge-web."
      exit 1
    fi
    rm -rf /opt/lifeforge.cur
    if ! mv /opt/lifeforge /opt/lifeforge.cur || ! mv /opt/lifeforge.prev /opt/lifeforge; then
      msg_error "Restoring the previous tree failed; previous tree kept at /opt/lifeforge.prev and failed tree at /opt/lifeforge.cur - restore manually, then restart: systemctl restart lifeforge lifeforge-web"
      exit 1
    fi
    if ! systemctl start lifeforge-web lifeforge; then
      msg_error "Restored tree but services failed to restart; previous tree is live at /opt/lifeforge and failed tree kept at /opt/lifeforge.cur - check journalctl -u lifeforge -u lifeforge-web, then remove /opt/lifeforge.cur once running."
      exit 1
    fi
    msg_error "Previous ${APP} version restored and services restarted (check: journalctl -u lifeforge -u lifeforge-web). Failed tree kept at /opt/lifeforge.cur for inspection; remove it once verified."
    exit 1
  }

  # A failed previous rollback leaves .cur behind; refuse to start a
  # new update over it (the operator resolves recovery manually first).
  if [[ -e /opt/lifeforge.cur ]]; then
    msg_error "A previous ${APP} update left /opt/lifeforge.cur from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the service is serving from /opt/lifeforge, restore manually if needed, remove /opt/lifeforge.cur, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_commit:0:12} -> ${latest_commit:0:12}"
  msg_info "Stopping ${APP} Services"
  systemctl stop lifeforge-web lifeforge
  msg_ok "Stopped ${APP} Services"

  # Fetch the new sources into a staging tree while the service is
  # stopped, then swap trees: the previous tree is preserved at
  # /opt/lifeforge.prev until the new one is verified, so every failure
  # above the swap leaves the installed tree untouched and rollback()
  # can restore it.
  local stage
  stage="$(mktemp -d)"
  msg_info "Fetching ${APP} ${latest_commit:0:12} Sources"
  if ! git clone --filter=blob:none https://github.com/Lifeforge-app/lifeforge.git "${stage}/src" 2>/dev/null ||
    ! git -C "${stage}/src" checkout -q "${latest_commit}"; then
    msg_error "Fetching ${APP} sources failed; restarting the service unchanged."
    rm -rf "$stage"
    systemctl start lifeforge-web lifeforge || true
    exit 1
  fi
  msg_ok "Fetched ${APP} Sources"

  msg_info "Installing Dependencies and Building ${APP} (Patience)"
  if ! cp -a "${stage}/src/apps" "${stage}/src/packages" "${stage}/src/tools" \
    "${stage}/src/modules" "${stage}/src/locales" "${stage}/src/docs" \
    "${stage}/src/package.json" "${stage}/src/pnpm-lock.yaml" \
    "${stage}/src/pnpm-workspace.yaml" "${stage}/src/turbo.json" \
    "${stage}/src/tsconfig.json" "${stage}/src/tsconfig.eslint.json" \
    "${stage}/src/eslint.config.js" "${stage}/src/.npmrc" "${stage}/" 2>/dev/null ||
    ! (cd "${stage}" && $STD pnpm install --frozen-lockfile) ||
    ! (cd "${stage}" && $STD pnpm exec turbo build --filter=@lifeforge/server --filter=@lifeforge/client); then
    msg_error "Building ${APP} failed in staging; restarting the service unchanged."
    rm -rf "$stage"
    systemctl start lifeforge-web lifeforge || true
    exit 1
  fi
  msg_ok "Built ${APP}"

  # Preserve the operator env across the tree swap: it holds the
  # generated secrets and the LAN-address origins, and must never be
  # replaced by the staged tree (which has none).
  install -d -m 0755 "${stage}/env"
  cp /opt/lifeforge/env/.env.local "${stage}/env/.env.local"
  chmod 0600 "${stage}/env/.env.local"
  rm -rf "${stage}/src"

  msg_info "Swapping ${APP} Trees"
  rm -rf /opt/lifeforge.prev
  if ! mv /opt/lifeforge /opt/lifeforge.prev || ! mv "$stage" /opt/lifeforge; then
    msg_error "Tree swap failed; attempting rollback."
    rollback
  fi
  rmdir "$stage" 2>/dev/null || true
  msg_ok "Swapped ${APP} Trees"

  # The service user owns the runtime tree; keep the secrets file
  # readable only by root and that user (group lifeforge, mode 0640).
  chown -R lifeforge:lifeforge /opt/lifeforge
  chown root:lifeforge /opt/lifeforge/env/.env.local
  chmod 0640 /opt/lifeforge/env/.env.local

  msg_info "Provisioning Database Schema"
  if ! (cd /opt/lifeforge && $STD pnpm forge db push); then
    rollback
  fi
  msg_ok "Provisioned Database Schema"

  msg_info "Starting ${APP} Services"
  if ! systemctl start lifeforge-web lifeforge; then
    rollback
  fi

  # Bounded readiness: the API welcome route (unauthenticated, no DB
  # write) plus the web client serving the SPA. On timeout restore the
  # previous tree instead of claiming a broken update worked.
  local ready=0 deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --max-time 3 http://127.0.0.1:3636/ >/dev/null 2>&1 &&
      curl -fsS --max-time 3 http://127.0.0.1:4173/ >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_commit:0:12} did not become ready (check: journalctl -u lifeforge -u lifeforge-web -n 50)."
    rollback
  fi

  # Advance the version marker only now, after the verified start: a
  # failed update (rolled back above) must never leave VERSION claiming
  # the new commit is installed.
  printf '%s\n' "${latest_commit}" >/opt/lifeforge/VERSION
  chmod 0644 /opt/lifeforge/VERSION
  chown lifeforge:lifeforge /opt/lifeforge/VERSION
  rm -rf /opt/lifeforge.prev
  msg_ok "Started ${APP} Services"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /opt/lifeforge/env/.env.local (MASTER_KEY/JWT_SIGNING_KEY/DATABASE_URL, mode 0640 root:lifeforge) before updating; losing MASTER_KEY voids encrypted data. See the LifeForge catalogue entry."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4173${CL}"
echo -e "${INFO}${YW} API: http://${IP}:3636 (the web UI talks to it via VITE_API_HOST baked at build time; if the container IP changes, rebuild or update /opt/lifeforge/env/.env.local and restart both services).${CL}"
echo -e "${INFO}${YW} Config: /opt/lifeforge/env/.env.local holds MASTER_KEY, JWT_SIGNING_KEY and DATABASE_URL (mode 0640 root:lifeforge - back it up, losing MASTER_KEY voids encrypted data). First run: open the web UI and register the first account.${CL}"

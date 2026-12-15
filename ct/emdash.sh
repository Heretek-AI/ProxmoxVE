#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/emdash-cms/emdash

APP="EmDash CMS"
var_tags="${var_tags:-cms;astro;typescript}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-15}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/emdash-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="emdash"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  # Markers written by install/emdash-install.sh. The scaffolded site
  # lives in /opt/emdash/site (SQLite data in its data/ subdirectory,
  # per docs.emdashcms.com/deployment/nodejs); the installed framework
  # version is recorded in /opt/emdash/VERSION after a verified start.
  if [[ ! -f /opt/emdash/VERSION || ! -f /opt/emdash/site/package.json || ! -f /opt/emdash/site/dist/server/entry.mjs ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version
  current_version="$(cat /opt/emdash/VERSION)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/emdash/VERSION; refusing to update blind."
    exit 1
  }

  # Readiness probe shared by the install and update paths: EmDash
  # serves GET /_emdash/api/health (HTTP 200 with product and version)
  # once the Node server is up. It proves the process serves Astro
  # routes; it does not prove migrations or the plugin sandbox (see
  # the catalogue notes).
  emdash_ready() {
    curl -fsS --max-time 3 http://127.0.0.1:4321/_emdash/api/health >/dev/null 2>&1
  }

  # Node 24 is the runtime the installer provisions (EmDash 1.8.0
  # requires Node >=22.16; the Node.js deployment docs require
  # >=22.23.4). Re-provision before fetching anything.
  NODE_VERSION="24" setup_nodejs

  # Fetch-before-stop: resolve the newest EmDash framework version
  # from npm over https-only curl while the service is still running.
  # Anything unparseable fails closed with the install untouched.
  local latest_version
  latest_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://registry.npmjs.org/emdash/latest' |
    jq -r '.version // empty')"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Could not resolve the latest ${APP} version from npm; leaving ${current_version} unchanged."
    exit 1
  }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # Never move to an older release than the one installed (e.g. after
  # a manual pin). Compare dotted versions with sort -V; plain lexical
  # ordering breaks across releases.
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Stage the update in /opt/emdash/site-update while the service is
  # still running: copy the site tree without node_modules, build
  # output, runtime data, or the encryption-key .env, bump only the
  # emdash framework pin, install (npm verifies the registry tarball
  # integrity itself), and build. The live tree and its SQLite
  # database are not touched here, and any failure leaves the
  # running ${current_version} site untouched.
  local stage_dir="/opt/emdash/site-update"
  local rollback_dir="/opt/emdash/site-rollback"
  rm -rf "$stage_dir"
  install -d -m 0755 "$stage_dir"
  msg_info "Staging ${APP} ${latest_version}"
  if ! (cd /opt/emdash/site && tar --exclude='./node_modules' --exclude='./dist' --exclude='./data' --exclude='./uploads' --exclude='./.env' -cf - .) | tar -xf - -C "$stage_dir"; then
    msg_error "Copying the site tree into the staging directory failed; leaving ${current_version} unchanged."
    rm -rf "$stage_dir"
    exit 1
  fi
  if ! grep -q 'file:./data/emdash.db' "${stage_dir}/astro.config.mjs" 2>/dev/null; then
    msg_error "The staged astro.config.mjs does not point SQLite at ./data/emdash.db (the layout install/emdash-install.sh provisions); refusing to update a hand-modified config blind."
    rm -rf "$stage_dir"
    exit 1
  fi
  msg_info "Installing emdash@${latest_version} into the staging tree"
  if ! (cd "$stage_dir" && npm install "emdash@${latest_version}"); then
    msg_error "Installing emdash@${latest_version} into the staging tree failed; leaving ${current_version} unchanged."
    rm -rf "$stage_dir"
    exit 1
  fi
  msg_ok "Staged ${APP} ${latest_version} dependencies"
  msg_info "Building ${APP} ${latest_version}"
  if ! (cd "$stage_dir" && NODE_OPTIONS=--max-old-space-size=3072 npm run build); then
    msg_error "Building ${APP} ${latest_version} in the staging tree failed; leaving ${current_version} unchanged."
    rm -rf "$stage_dir"
    exit 1
  fi
  if [[ ! -f "${stage_dir}/dist/server/entry.mjs" ]]; then
    msg_error "Staged build did not produce dist/server/entry.mjs; leaving ${current_version} unchanged."
    rm -rf "$stage_dir"
    exit 1
  fi
  msg_ok "Built ${APP} ${latest_version}"

  # Rollback helper, usable once the swap below has begun: puts the
  # previous site tree (code, config, .env and data/) back and
  # restarts. The staged new tree is kept for inspection. Every start
  # in the update path is guarded through here: catch_errors sets
  # errexit, so a bare systemctl start failure would exit before any
  # rollback ran and leave the service stopped on the new version.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version}, then restarting."
    systemctl stop emdash >/dev/null 2>&1 || true
    if [[ ! -d "${rollback_dir}/dist/server" ]]; then
      msg_error "Previous site copy ${rollback_dir} is missing or incomplete; manual recovery required - restore /opt/emdash/site from backup, then run: systemctl start emdash."
      exit 1
    fi
    rm -rf /opt/emdash/site
    if ! mv "$rollback_dir" /opt/emdash/site 2>/dev/null; then
      msg_error "Restoring the ${current_version} site tree failed; manual recovery required - the previous tree is at ${rollback_dir}; move it to /opt/emdash/site, then run: systemctl start emdash."
      exit 1
    fi
    if ! systemctl start emdash >/dev/null 2>&1; then
      msg_error "Restored ${current_version} but the service failed to restart; check journalctl -u emdash, then start ${APP} manually."
      exit 1
    fi
    local restored=0 restore_deadline
    restore_deadline=$(($(date +%s) + 120))
    while (($(date +%s) < restore_deadline)); do
      if emdash_ready; then
        restored=1
        break
      fi
      sleep 3
    done
    if [[ "$restored" != "1" ]]; then
      msg_error "Restored ${current_version} but ${APP} did not become ready; check journalctl -u emdash -n 50 - the failed ${latest_version} tree was kept at ${stage_dir} for inspection."
      exit 1
    fi
    msg_error "Rolled back to ${current_version}; the failed ${latest_version} tree was kept at ${stage_dir} for inspection."
    exit 1
  }

  # Everything needed for the swap is fetched and built. Stop the
  # service, set the live tree aside as the rollback copy, and swap
  # the staged tree in carrying the live data/ directory and .env.
  msg_info "Stopping ${APP} Service"
  systemctl stop emdash
  msg_ok "Stopped ${APP} Service"

  rm -rf "$rollback_dir"
  msg_info "Swapping ${APP} site trees"
  mv /opt/emdash/site "$rollback_dir" || rollback
  mv "$stage_dir" /opt/emdash/site || rollback
  mv "${rollback_dir}/data" /opt/emdash/site/data || rollback
  cp -a "${rollback_dir}/.env" /opt/emdash/site/.env || rollback
  chown -R emdash:emdash /opt/emdash/site
  chmod 0600 /opt/emdash/site/.env
  msg_ok "Swapped ${APP} site trees"

  msg_info "Starting ${APP} Service"
  systemctl start emdash || rollback

  # Bounded readiness poll: the health endpoint must answer before
  # success is claimed. On timeout roll back rather than reporting a
  # broken update as working.
  local ready=0 deadline
  deadline=$(($(date +%s) + 120))
  while (($(date +%s) < deadline)); do
    if emdash_ready; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ "$ready" != "1" ]]; then
    msg_error "${APP} ${latest_version} did not become ready (check: journalctl -u emdash -n 50)."
    rollback
  fi

  # Advance the version marker only now, after the verified start: a
  # failed update (rolled back above) must never leave VERSION
  # claiming the new version is installed. The rollback copy is
  # dropped; data/ moved with the site, so nothing but code goes.
  printf '%s\n' "${latest_version}" >/opt/emdash/VERSION
  chmod 0644 /opt/emdash/VERSION 2>/dev/null || true
  rm -rf "$rollback_dir"
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  msg_custom "⚠️" "${YW}" "Back up /opt/emdash/site/data (SQLite database and media uploads) and /opt/emdash/site/.env (encryption key) before updating; see the EmDash catalogue entry."
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:4321${CL}"
echo -e "${INFO}${YW} Admin: http://${IP}:4321/_emdash/admin/ (complete the setup wizard; passkeys need HTTPS or an SSH tunnel - see catalogue notes)${CL}"

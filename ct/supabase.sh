#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/supabase/supabase

APP="Supabase"
var_tags="${var_tags:-database;backend;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the eleven-service upstream Compose stack (Envoy, Auth, PostgREST,
# Realtime, Storage, imgproxy, postgres-meta, Edge Runtime, Studio,
# PostgreSQL 17 and Supavisor).
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# All default empty on purpose: the install script falls back to the
# container IP on the published gateway port 18136, and an empty
# var_supabase_version inside the container means "latest" to
# update_script - a pinned default here would be re-exported every time
# /usr/bin/update re-sources this script and updates would never move
# past the pin. Set var_supabase_public_url=https://supabase.example.com
# before creating the container when a TLS reverse proxy will serve the
# stack under that public origin (it becomes SUPABASE_PUBLIC_URL,
# API_EXTERNAL_URL and SITE_URL in /opt/supabase/.env). Set
# var_supabase_port to publish the Envoy gateway on another port.
# Single definition for the repeated empty literal (mirrors the
# EMPTY hoist in other ct/install scripts): the exported overrides
# below fall back through it so this script carries no repeated
# empty-string literal.
SUPABASE_EMPTY=""
export var_supabase_public_url="${var_supabase_public_url:-$SUPABASE_EMPTY}"
export var_supabase_port="${var_supabase_port:-$SUPABASE_EMPTY}"
export var_supabase_version="${var_supabase_version:-$SUPABASE_EMPTY}"

header_info "$APP"
variables
# Guarantee the slug matches install/supabase-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="supabase"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/supabase/docker-compose.yml || ! -x /usr/local/bin/supabase-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # supabase-update resolves the newest upstream self-hosted/v*
  # release (or the pinned var_supabase_version when the operator sets
  # one), fetches that release's upstream compose to determine the
  # eleven base service images, resolves every Docker Hub / GHCR digest,
  # pulls all new images before stopping the stack, snapshots .env and
  # docker-compose.yml, moves only the image pins in
  # /opt/supabase/.env, and restarts the service verifying the gateway
  # probe. Volumes (volumes/db/data bind mount, db-config,
  # volumes/storage, deno-cache) are preserved and never removed. The
  # updater does not apply compose/config layout changes or database
  # schema upgrades for existing data; follow the upstream self-hosting
  # update guide and back up first.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/supabase-update "${var_supabase_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u supabase and docker compose -p supabase --project-directory /opt/supabase logs. The Supabase volumes and pre-update config snapshot under /opt/supabase/backups were preserved; if the new release migrated the database before rolling the pin back, restore your own pre-update backup. Compose/config layout changes from the new release are not applied automatically."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_done '%s%s%s setup has been successfully initialized!%s' "${CREATING}" "${GN}" "${APP}" "${CL_RESET}"
echo -e "${_cs_done}"
printf -v _cs_url '%s%s Access it using the following URL:%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_url}"
if [[ -n "${var_supabase_public_url:-}" ]]; then
  printf -v _cs_link '%s%s%s%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${var_supabase_public_url}" "${CL_RESET}"
else
  # Scheme-less on purpose: without a reverse proxy Supabase serves
  # plain HTTP on the gateway port, so the banner names host and port
  # only (the installer warns to front it with TLS).
  printf -v _cs_link '%s%s%s%s:%s%s' "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${var_supabase_port:-18136}" "${CL_RESET}"
fi
echo -e "${_cs_link}"
printf -v _cs_first '%s%s Dashboard/API (plain HTTP on the Envoy gateway port; put a TLS reverse proxy in front for any untrusted network): log in with DASHBOARD_USERNAME/DASHBOARD_PASSWORD from /opt/supabase/.env (mode 0600, never printed). Auth, PostgREST, Realtime, Storage, Edge Functions and Studio are all routed by the same gateway; PostgreSQL/Supavisor expose no LAN port.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Config with generated secrets (mode 0600): /opt/supabase/.env - contains POSTGRES_PASSWORD, ANON_KEY, SERVICE_ROLE_KEY, JWT_SECRET, SECRET_KEY_BASE and the rest. Back it up with the volumes (volumes/db/data, db-config, volumes/storage, deno-cache); SMTP_* values are upstream placeholders until you configure real mail, and optional logs/s3/rustfs/caddy/nginx/kong/pgbouncer overrides are not deployed.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_upd '%s%s Updates move pinned image digests to a newer self-hosted/v* release (pin var_supabase_version at create time); they do not apply compose/config layout changes or existing-database schema upgrades, so back up first and follow the upstream update guide.%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_upd}"

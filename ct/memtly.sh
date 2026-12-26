#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Memtly/Memtly.Community

APP="Memtly"
var_tags="${var_tags:-wedding;photos;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl
# for the single upstream Memtly container.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_memtly_publish optionally overrides /opt/memtly/.env's
# MEMTLY_PUBLISH host bind (default 127.0.0.1:5000 loopback; set to
# 5000 for deliberate direct LAN access over plain HTTP). Empty keeps
# the loopback default.
export var_memtly_publish="${var_memtly_publish:-}"
# It defaults empty on purpose: the install script falls back to the
# pinned Memtly 1.0.7.7 image, and an empty var_memtly_version inside
# the container means "latest" to update_script - a pinned default
# here would be re-exported every time /usr/bin/update re-sources
# this script and updates would never move past the pin. Set
# var_memtly_version to a specific upstream release (X.Y.Z or
# X.Y.Z.W) or "latest" before creating/updating when you want that
# release resolved instead.
export var_memtly_version="${var_memtly_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/memtly-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="memtly"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/memtly/docker-compose.yml || ! -x /usr/local/bin/memtly-update ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # memtly-update resolves the target Memtly release (or the pinned
  # var_memtly_version when the operator sets one) plus the Docker
  # Hub digest of the memtly/memtly image, pulls the new image
  # before touching the running container, stops it, snapshots
  # .env, the compose file and the SQLite database (memtly.db from
  # the memtly_config volume, copied from the stopped container),
  # moves only the version/digest pins in /opt/memtly/.env, restarts
  # the container on the MEMTLY_PUBLISH host port, and - only after
  # the new release answers ready - prunes the superseded image by
  # digest (never a blanket prune). A same-version update whose
  # recorded digest drifted from the registry is repaired in place.
  # On failure the previous pin is restored best-effort. The named
  # volumes (memtly_config, memtly_uploads, memtly_thumbnails,
  # memtly_custom_resources) are preserved across the update and are
  # never removed; the snapshot is retained for manual recovery,
  # never auto-restored.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/memtly-update "${var_memtly_version:-latest}"; then
    msg_error "Updating ${APP} failed; check journalctl -u memtly and docker compose -p memtly --project-directory /opt/memtly logs. The memtly_config, memtly_uploads, memtly_thumbnails and memtly_custom_resources volumes were preserved (never deleted); restore the SQLite database from the retained pre-update snapshot in /opt/memtly/backups if the new release migrated it before rolling the pin back manually."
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
printf -v _cs_first '%s%s First run: the seeded admin password was generated into /opt/memtly/.env (mode 0600, never printed by this installer) - read it there as root to sign in, then change it in the app. Memtly listens on port 5000 inside its container (hardcoded upstream; the host publish follows MEMTLY_PUBLISH in /opt/memtly/.env, loopback 127.0.0.1:5000 by default).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_first}"
printf -v _cs_conf '%s%s Exposure: the Docker publish binds loopback only by default (127.0.0.1:5000 in /opt/memtly/.env), so reach Memtly through a TLS reverse proxy on this container or an SSH tunnel. For direct LAN access set MEMTLY_PUBLISH=5000 in /opt/memtly/.env and restart the memtly service (%s:5000, plain HTTP - put a TLS terminator in front for untrusted networks).%s' "${INFO}" "${YW}" "${IP}" "${CL_RESET}"
echo -e "${_cs_conf}"
printf -v _cs_alias '%s%s Note: Memtly is the rebranded successor of WeddingShare (the dead WeddingShare 1.8.2 line is not installed; upstream warns Memtly is not directly upgradable from WeddingShare data).%s' "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_alias}"

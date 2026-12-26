#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090 # dynamic core boot source (CI excludes SC1090 for this pattern)
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/jaedync/crucible-strix-halo

APP="Crucible"
var_tags="${var_tags:-ai;llm;inference;rocm;strix-halo}"
var_cpu="${var_cpu:-16}"
var_ram="${var_ram:-98304}"
var_disk="${var_disk:-150}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"
var_nesting="${var_nesting:-1}"

# Only exported variables reach the install script through lxc-attach.
# var_crucible_version is an optional upstream release tag override
# (or "latest"); it defaults empty here on purpose so an empty value
# inside the container means "resolve the newest upstream release",
# and updates only move when the operator presets a tag or asks for
# latest. CRUCIBLE_MODEL, CRUCIBLE_HOST and CRUCIBLE_PORT likewise
# default empty here and are seeded by install/crucible-install.sh.
export var_crucible_version="${var_crucible_version:-}"
export CRUCIBLE_MODEL="${CRUCIBLE_MODEL:-}"
export CRUCIBLE_HOST="${CRUCIBLE_HOST:-}"
export CRUCIBLE_PORT="${CRUCIBLE_PORT:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/crucible-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="crucible"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/crucible-update || ! -s /opt/crucible/release.env || ! -s /opt/crucible/crucible.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # crucible-update resolves the requested upstream release (the
  # operator's var_crucible_version, CRUCIBLE_TAG, or the newest
  # upstream release when neither is set), downloads and
  # SHA256-verifies it before stopping anything, swaps the current
  # symlink and the /opt/crucible/release.env pin, restarts
  # crucible-llm, and probes the API on the configured port. On
  # failure after the swap it restores the previous release pin and
  # symlink, restarts, and probes again. Settings in
  # /opt/crucible/crucible.env are never touched by an update.
  msg_info "Updating ${APP}"
  if ! $STD /usr/local/bin/crucible-update "${var_crucible_version:-latest}"; then
    msg_error "Updating ${APP} failed; the previous release was rolled back where the swap had happened. Check journalctl -u crucible-llm and /opt/crucible/crucible.env. Preset var_crucible_version (or CRUCIBLE_TAG) to a specific upstream release tag to update to that release instead of the newest."
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
# Scheme-less on purpose: the API is plain HTTP on the container
# address (put a TLS terminator in front for untrusted networks), and
# a bare host keeps this banner free of any clear-text scheme literal.
echo -e "${INFO}${YW} OpenAI-compatible API (after the model download and load finish):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8790/v1${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/crucible/crucible.env${CL}"
echo -e "${INFO}${YW} Installed release: /opt/crucible/release.env. Updates via /usr/bin/update re-resolve the newest official upstream release, verify its SHA256SUMS before stopping anything, and roll back automatically if the new release does not become ready. Preset var_crucible_version to a specific upstream tag to pin an update.${CL}"

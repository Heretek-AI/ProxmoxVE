#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/originalankur/maptoposter

APP="MapToPoster"

# Pinned upstream commit. Upstream's only tag (v0.2, 2026-01-17) predates
# the lat-lon-parser dependency and other fixes on main, and upstream
# publishes no release assets, so the installer pins the main commit
# below and verifies `git rev-parse HEAD` against it after checkout.
# Keep in sync with install/maptoposter-install.sh; bump both together
# after re-verifying that --list-themes and a small poster render work.
MAPTOPOSTER_COMMIT="6d03069f34558494ccc7fc2a7de87df7a7543fd5"
var_tags="${var_tags:-design;maps;poster;osm}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-10}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# variables() derives NSAPP/var_install from APP by stripping spaces,
# which would not reliably yield the hyphenated installer slug; set it
# explicitly (pattern: ct/withings-sync.sh).
NSAPP="maptoposter"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/maptoposter/create_map_poster.py ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current
  current="$(runuser -u maptoposter -- env HOME=/home/maptoposter git -C /opt/maptoposter rev-parse HEAD 2>/dev/null || true)"
  if [[ "$current" == "$MAPTOPOSTER_COMMIT" ]]; then
    msg_ok "No update required. Already at ${MAPTOPOSTER_COMMIT}."
    exit
  fi

  msg_info "Updating ${APP} to ${MAPTOPOSTER_COMMIT}"
  # Fetch, then prove HEAD is the pin before touching the venv: a moved
  # upstream or a fetch of the wrong ref aborts the update instead of
  # silently installing whatever main happens to point at. The checkout
  # is sparse (themes/fonts plus root files only, as at install time),
  # so the generated posters/, the OSM cache/ and fonts/cache/ survive.
  if ! runuser -u maptoposter -- env HOME=/home/maptoposter git -C /opt/maptoposter fetch --depth 1 origin "$MAPTOPOSTER_COMMIT"; then
    msg_error "Failed to fetch pinned ${APP} commit ${MAPTOPOSTER_COMMIT} - aborting update"
    exit 1
  fi
  if ! runuser -u maptoposter -- env HOME=/home/maptoposter git -C /opt/maptoposter sparse-checkout set themes fonts; then
    msg_error "Failed to set sparse checkout for ${APP} - aborting update"
    exit 1
  fi
  if ! runuser -u maptoposter -- env HOME=/home/maptoposter git -C /opt/maptoposter checkout "$MAPTOPOSTER_COMMIT"; then
    msg_error "Failed to check out pinned ${APP} commit - aborting update"
    exit 1
  fi
  local checked
  checked="$(runuser -u maptoposter -- env HOME=/home/maptoposter git -C /opt/maptoposter rev-parse HEAD 2>/dev/null || true)"
  if [[ "$checked" != "$MAPTOPOSTER_COMMIT" ]]; then
    msg_error "Checked-out commit '${checked}' does not match the pin - aborting update"
    exit 1
  fi
  msg_ok "Checked out pinned commit"

  msg_info "Installing Updated Dependencies"
  if ! runuser -u maptoposter -- env HOME=/home/maptoposter /opt/maptoposter/venv/bin/pip install --quiet -r /opt/maptoposter/requirements.txt; then
    msg_error "Failed to install updated ${APP} dependencies - aborting update"
    exit 1
  fi
  msg_ok "Installed Updated Dependencies"

  if ! /usr/local/bin/maptoposter --list-themes >/dev/null; then
    msg_error "Updated ${APP} failed its --list-themes run check - aborting update"
    exit 1
  fi
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} No web interface, service or port - MapToPoster is an upstream CLI tool.${CL}"
echo -e "${INFO}${YW} Generate a poster from inside the container (SSH or pct enter), e.g.:${CL}"
echo -e "${TAB}${GATEWAY}maptoposter -c \"Paris\" -C \"France\" -t terracotta -d 12000${CL}"
echo -e "${INFO}${YW} List the bundled themes with: maptoposter --list-themes${CL}"
echo -e "${INFO}${YW} Posters are written to /opt/maptoposter/posters/ (PNG/SVG/PDF).${CL}"
echo -e "${INFO}${YW} Generation contacts Nominatim/OpenStreetMap over the network.${CL}"

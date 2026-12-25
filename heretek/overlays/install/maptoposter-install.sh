#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/originalankur/maptoposter

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream commit (main, 2026-03-01). Upstream's only tag (v0.2,
# 2026-01-17) predates the lat-lon-parser dependency and other fixes on
# main, and upstream publishes no release assets, so this installer
# clones blobless over HTTPS, fetches exactly this commit, and refuses
# to continue unless HEAD verifies against the pin after checkout.
# Keep in sync with ct/maptoposter.sh; bump both together after
# re-verifying --list-themes and a small poster render.
MAPTOPOSTER_COMMIT="6d03069f34558494ccc7fc2a7de87df7a7543fd5"
MAPTOPOSTER_REPO="https://github.com/originalankur/maptoposter.git"
APP_DIR="/opt/maptoposter"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  python3 \
  python3-venv
msg_ok "Installed Dependencies"

# The CLI renders posters into posters/, caches OpenStreetMap fetches in
# cache/ and optional Google Fonts downloads in fonts/cache/, all
# relative to the app directory (upstream resolves themes/, fonts/ and
# posters/ from the current working directory). A dedicated system user
# owns the tree; the /usr/local/bin/maptoposter wrapper below drops
# root invocations to this user, so `maptoposter ...` works the same
# over SSH as root or after `su - maptoposter`.
msg_info "Creating MapToPoster User"
if ! id maptoposter >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir /home/maptoposter --shell /bin/bash maptoposter
fi
msg_ok "Created MapToPoster User"

msg_info "Installing MapToPoster ${MAPTOPOSTER_COMMIT}"
mkdir -p "${APP_DIR}"
chown maptoposter "${APP_DIR}"
# Blobless + sparse clone: upstream's example poster PNGs under posters/
# are about 300 MB and are output, not code, so check out only the root
# files plus themes/ and fonts/ (about 3 MB). The posters/ directory is
# recreated empty below; a full clone would also pass, just slower.
runuser -u maptoposter -- env HOME=/home/maptoposter \
  git clone --depth 1 --filter=blob:none --no-checkout "${MAPTOPOSTER_REPO}" "${APP_DIR}"
if ! runuser -u maptoposter -- env HOME=/home/maptoposter \
  git -C "${APP_DIR}" fetch --depth 1 origin "${MAPTOPOSTER_COMMIT}"; then
  msg_error "Failed to fetch pinned MapToPoster commit ${MAPTOPOSTER_COMMIT}"
  exit 1
fi
runuser -u maptoposter -- env HOME=/home/maptoposter \
  git -C "${APP_DIR}" sparse-checkout init --cone
runuser -u maptoposter -- env HOME=/home/maptoposter \
  git -C "${APP_DIR}" sparse-checkout set themes fonts
if ! runuser -u maptoposter -- env HOME=/home/maptoposter \
  git -C "${APP_DIR}" checkout "${MAPTOPOSTER_COMMIT}"; then
  msg_error "Failed to check out pinned MapToPoster commit ${MAPTOPOSTER_COMMIT}"
  exit 1
fi
CHECKED_COMMIT="$(runuser -u maptoposter -- env HOME=/home/maptoposter \
  git -C "${APP_DIR}" rev-parse HEAD 2>/dev/null || true)"
if [[ "${CHECKED_COMMIT}" != "${MAPTOPOSTER_COMMIT}" ]]; then
  msg_error "Checked-out commit '${CHECKED_COMMIT}' does not match the pin ${MAPTOPOSTER_COMMIT}; refusing to continue."
  exit 1
fi
msg_ok "Installed MapToPoster source (pin verified)"

msg_info "Preparing MapToPoster Directories"
mkdir -p "${APP_DIR}/posters" "${APP_DIR}/cache" "${APP_DIR}/fonts/cache"
chown -R maptoposter "${APP_DIR}"
msg_ok "Prepared Directories"

# Upstream's documented pip path (README): python3 -m venv + pinned
# requirements.txt. The venv is created as the maptoposter user so the
# interpreter and site-packages stay writable by the account that runs
# the CLI, and no pip upgrade is fetched (Debian's bundled pip suffices
# for the pinned requirements).
msg_info "Creating Python Virtual Environment"
runuser -u maptoposter -- env HOME=/home/maptoposter \
  python3 -m venv "${APP_DIR}/venv"
msg_ok "Created Python Virtual Environment"

msg_info "Installing MapToPoster Dependencies"
runuser -u maptoposter -- env HOME=/home/maptoposter \
  "${APP_DIR}/venv/bin/pip" install --quiet -r "${APP_DIR}/requirements.txt"
msg_ok "Installed MapToPoster Dependencies"

# Upstream is a pure CLI (its README tells contributors not to submit a
# web/desktop UI): there is no service, port or config file to enable.
# This wrapper is the whole user interface - it pins the working
# directory upstream's relative themes/fonts/posters paths require,
# forces the headless Agg matplotlib backend (an LXC has no display),
# and drops root invocations to the maptoposter user.
msg_info "Creating MapToPoster Command"
cat >/usr/local/bin/maptoposter <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${EUID} -eq 0 ]] && id maptoposter >/dev/null 2>&1; then
  exec runuser -u maptoposter -- bash -c 'cd /opt/maptoposter && exec env MPLBACKEND=Agg HOME=/home/maptoposter /opt/maptoposter/venv/bin/python /opt/maptoposter/create_map_poster.py "$@"' maptoposter "$@"
fi
cd /opt/maptoposter
exec env MPLBACKEND=Agg /opt/maptoposter/venv/bin/python /opt/maptoposter/create_map_poster.py "$@"
EOF
chmod +x /usr/local/bin/maptoposter
msg_ok "Created MapToPoster Command"

# Refuse to report success on a checkout that cannot even list its
# themes: this proves the clone (sparse themes/fonts), the venv and
# the wrapper all work, without a network-dependent poster render
# (geocoding/OSM fetches happen per generation, not at install).
msg_info "Verifying MapToPoster Installation"
if [[ ! -f "${APP_DIR}/create_map_poster.py" || ! -f "${APP_DIR}/themes/terracotta.json" || ! -f "${APP_DIR}/fonts/Roboto-Regular.ttf" ]]; then
  msg_error "MapToPoster checkout is incomplete (missing create_map_poster.py, themes/ or fonts/); refusing to continue."
  exit 1
fi
if ! /usr/local/bin/maptoposter --list-themes >/dev/null; then
  msg_error "MapToPoster failed its --list-themes run check; refusing to continue."
  exit 1
fi
msg_ok "Verified MapToPoster Installation"

motd_ssh
customize
cleanup_lxc

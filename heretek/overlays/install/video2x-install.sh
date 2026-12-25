#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/k4yt3x/video2x

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Video2X is a C++ (6.x) command-line video upscaler / frame-interpolation
# tool. Upstream ships a universal Linux AppImage (Video2X-x86_64.AppImage)
# and a GHCR container image; there is no Debian package and no server or
# web UI. The AppImage is pinned below (version + SHA-256 verified against
# the release asset) and installed under /opt/video2x. The AppImage bundles
# the CLI (video2x) which resolves its vendored libraries and models
# relative to its own location ($ORIGIN RPATH), so the whole extracted tree
# is installed under /opt/video2x/app with /usr/local/bin/video2x symlinked
# to the CLI. Extraction uses --appimage-extract so no FUSE mount is needed
# inside an unprivileged container. libvulkan1 is the one host library the
# CLI needs that is not vendored (it talks to the system Vulkan loader).
VIDEO2X_VERSION="6.4.0"
VIDEO2X_APPIMAGE_URL="https://github.com/k4yt3x/video2x/releases/download/${VIDEO2X_VERSION}/Video2X-x86_64.AppImage"
VIDEO2X_APPIMAGE_SHA256="8238fc38325107f0a08a140d069baee3db80c5ac7470b0a516cc683183f5f92d"
VIDEO2X_HOME="/opt/video2x"
VIDEO2X_BIN_DIR="/usr/local/bin"
VIDEO2X_CONFIG_DIR="/etc/video2x"
VIDEO2X_CONFIG_FILE="${VIDEO2X_CONFIG_DIR}/video2x.env"
VIDEO2X_INPUT_DIR="/srv/video2x/input"
VIDEO2X_OUTPUT_DIR="/srv/video2x/output"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  coreutils \
  ffmpeg \
  libvulkan1 \
  xz-utils
msg_ok "Installed Dependencies"

msg_info "Installing Video2X ${VIDEO2X_VERSION}"
mkdir -p "${VIDEO2X_HOME}" "${VIDEO2X_BIN_DIR}" "${VIDEO2X_CONFIG_DIR}"
# Remove a previous install tree (update path) so stale files from an older
# AppImage layout cannot linger; the config file is preserved separately.
rm -rf "${VIDEO2X_HOME}/app"
rm -f "${VIDEO2X_BIN_DIR}/video2x"
INSTALL_TMP="$(mktemp -d)"
trap 'rm -rf "${INSTALL_TMP}"' EXIT
APPIMAGE_PATH="${INSTALL_TMP}/Video2X-x86_64.AppImage"
$STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  -o "${APPIMAGE_PATH}" "${VIDEO2X_APPIMAGE_URL}"
EXPECTED_SHA256="${VIDEO2X_APPIMAGE_SHA256}"
ACTUAL_SHA256="$(sha256sum "${APPIMAGE_PATH}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]]; then
  msg_error "Video2X AppImage checksum mismatch (expected ${EXPECTED_SHA256}, got ${ACTUAL_SHA256})"
  exit 1
fi
chmod +x "${APPIMAGE_PATH}"
# Extract without FUSE (unprivileged LXC has no /dev/fuse guarantee).
# --appimage-extract creates ./squashfs-root in the working directory.
EXTRACT_DIR="${INSTALL_TMP}/extract"
mkdir -p "${EXTRACT_DIR}"
if ! (cd "${EXTRACT_DIR}" && "${APPIMAGE_PATH}" --appimage-extract >/dev/null 2>&1); then
  msg_error "Video2X AppImage extraction failed"
  exit 1
fi
APP_ROOT="${EXTRACT_DIR}/squashfs-root"
if [[ ! -x "${APP_ROOT}/usr/bin/video2x" ]]; then
  msg_error "Video2X CLI binary not found in AppImage (expected usr/bin/video2x)"
  exit 1
fi
# Install the whole extracted tree: the CLI binary resolves its bundled
# libraries (libvideo2x.so, ffmpeg, ncnn backends) and models relative to
# its own location via RPATH ($ORIGIN/../lib), so copying the bare binary
# to /usr/local/bin would break it. /usr/local/bin/video2x is a symlink
# into the installed tree, which preserves $ORIGIN resolution.
rm -rf "${VIDEO2X_HOME}/app"
mkdir -p "${VIDEO2X_HOME}/app"
cp -a "${APP_ROOT}/." "${VIDEO2X_HOME}/app/"
ln -sf "${VIDEO2X_HOME}/app/usr/bin/video2x" "${VIDEO2X_BIN_DIR}/video2x"
chmod 755 "${VIDEO2X_HOME}/app/usr/bin/video2x"
printf '%s\n' "${VIDEO2X_VERSION}" >"${VIDEO2X_HOME}/VERSION"
printf '%s\n' "${VIDEO2X_APPIMAGE_SHA256}" >"${VIDEO2X_HOME}/APPIMAGE_SHA256"
# Keep a copy of this installer for /usr/bin/update (update_script re-runs it).
INSTALLER_SRC="${BASH_SOURCE[0]:-}"
if [[ -n "${INSTALLER_SRC}" ]] && [[ -f "${INSTALLER_SRC}" ]]; then
  cp -a "${INSTALLER_SRC}" "${VIDEO2X_HOME}/video2x-install.sh"
  chmod 755 "${VIDEO2X_HOME}/video2x-install.sh"
fi
msg_ok "Installed Video2X ${VIDEO2X_VERSION}"

msg_info "Seeding Video2X Configuration"
mkdir -p "${VIDEO2X_INPUT_DIR}" "${VIDEO2X_OUTPUT_DIR}"
if [[ ! -f "${VIDEO2X_CONFIG_FILE}" ]]; then
  cat >"${VIDEO2X_CONFIG_FILE}" <<'EOF'
# Video2X service configuration — edited by the operator, never overwritten
# by updates. Consumed by the video2x.service wrapper script.
#
# Set VIDEO2X_INPUT and VIDEO2X_OUTPUT to real files, then enable the
# service's per-job flow:
#   systemctl enable --now video2x   (or: systemctl start video2x)
# Leave the defaults below and the service exits cleanly with a notice
# (no job configured) instead of failing.

# Input video and output video paths (absolute paths recommended).
VIDEO2X_INPUT=""
VIDEO2X_OUTPUT=""

# Optional extra arguments appended verbatim to the video2x command line.
# Upstream defaults: processor realesrgan, scale 4,
# model realesr-animevideov3. Example:
# VIDEO2X_EXTRA_ARGS="-p realesrgan -s 4 --realesrgan-model realesr-animevideov3"
VIDEO2X_EXTRA_ARGS=""
EOF
  chmod 644 "${VIDEO2X_CONFIG_FILE}"
fi
msg_ok "Seeded Video2X Configuration"

msg_info "Installing Video2X Service"
cat >"${VIDEO2X_HOME}/video2x-run.sh" <<'EOS'
#!/usr/bin/env bash
set -u
CONFIG_FILE="/etc/video2x/video2x.env"
if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${CONFIG_FILE}"
fi
VIDEO2X_INPUT="${VIDEO2X_INPUT:-}"
VIDEO2X_OUTPUT="${VIDEO2X_OUTPUT:-}"
VIDEO2X_EXTRA_ARGS="${VIDEO2X_EXTRA_ARGS:-}"
if [[ -z "${VIDEO2X_INPUT}" ]] || [[ -z "${VIDEO2X_OUTPUT}" ]]; then
  echo "video2x.service: no job configured; set VIDEO2X_INPUT and VIDEO2X_OUTPUT in ${CONFIG_FILE}, then restart the service" >&2
  exit 0
fi
if [[ ! -f "${VIDEO2X_INPUT}" ]]; then
  echo "video2x.service: input not found: ${VIDEO2X_INPUT}" >&2
  exit 1
fi
mkdir -p "$(dirname "${VIDEO2X_OUTPUT}")"
# The CLI resolves its model files (models/realesrgan/*.param) relative to
# the current working directory, not the executable — so run from the app
# share directory where the bundled models/ tree lives.
cd /opt/video2x/app/usr/share/video2x || exit 1
# shellcheck disable=SC2086
exec /usr/local/bin/video2x -i "${VIDEO2X_INPUT}" -o "${VIDEO2X_OUTPUT}" ${VIDEO2X_EXTRA_ARGS}
EOS
chmod 755 "${VIDEO2X_HOME}/video2x-run.sh"

cat >/etc/systemd/system/video2x.service <<'EOF'
[Unit]
Description=Video2X video upscaler (config-driven one-shot job)
Documentation=https://github.com/k4yt3x/video2x https://docs.video2x.org/running/command-line.html
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/video2x/video2x-run.sh
TimeoutStartSec=0
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Installed Video2X Service (not enabled until a job is configured in ${VIDEO2X_CONFIG_FILE})"

msg_info "Validating Video2X Installation"
# cd into the share dir: the CLI resolves models/ relative to CWD (see the
# service wrapper), and --help/--version must exercise the same layout.
if ! (cd "${VIDEO2X_HOME}/app/usr/share/video2x" && /usr/local/bin/video2x --help >/dev/null 2>&1); then
  msg_error "Video2X CLI failed its --help smoke check; check: journalctl -u video2x"
  exit 1
fi
VERSION_LINE="$(cd "${VIDEO2X_HOME}/app/usr/share/video2x" && /usr/local/bin/video2x --version 2>/dev/null | head -n 1 || true)"
if [[ -n "${VERSION_LINE}" ]]; then
  msg_ok "Video2X CLI OK (${VERSION_LINE})"
else
  msg_ok "Video2X CLI OK"
fi

motd_ssh
customize
cleanup_lxc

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
msg_ok "Installed Video2X ${VIDEO2X_VERSION}"

# --- Updater ----------------------------------------------------------------
# video2x-update [latest | X.Y.Z]: standalone updater for /usr/bin/update.
# It must not source FUNCTIONS_FILE_PATH or this installer: install scripts
# are fed to the guest on stdin by the host launcher (BASH_SOURCE points at
# stdin, not a real file), so a stored copy of this installer never exists
# and would fail without the host-injected functions anyway. The updater is
# therefore written as a self-contained file here, exactly like the
# atuin/blinko updaters, and ct/video2x.sh delegates to it. An explicit
# version requires its pinned SHA-256 (VIDEO2X_UPDATE_SHA256_<version>) in
# an operator-edited /etc/video2x/video2x-update-pins file; 'latest' is
# resolved from the GitHub release API and verified against a pin as well
# unless VIDEO2X_UPDATE_ALLOW_UNPINNED=1. The operator config
# (/etc/video2x/video2x.env) and the staged service wrapper are untouched.
msg_info "Creating Video2X Updater"
cat <<'VUPDATE' >/usr/local/bin/video2x-update
#!/usr/bin/env bash
# Usage: video2x-update [latest | X.Y.Z]
set -euo pipefail
exec </dev/null
EMPTY=""
VIDEO2X_HOME="${VIDEO2X_HOME:-/opt/video2x}"
VIDEO2X_BIN_DIR="${VIDEO2X_BIN_DIR:-/usr/local/bin}"
LOCK_FILE="${VIDEO2X_UPDATE_LOCK_FILE:-/var/lock/video2x-update.lock}"
PINS_FILE="${VIDEO2X_UPDATE_PINS_FILE:-/etc/video2x/video2x-update-pins}"
DEFAULT_VERSION="6.4.0"
DEFAULT_SHA256="8238fc38325107f0a08a140d069baee3db80c5ac7470b0a516cc683183f5f92d"
requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 https://api.github.com/repos/k4yt3x/video2x/releases/latest | sed -n 's/^[[:space:]]*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  version="${tag#v}"
  if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: could not resolve the latest Video2X release tag" >&2
    exit 1
  fi
else
  version="${requested#v}"
  if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: invalid Video2X version: ${requested} (expect latest or X.Y.Z)" >&2
    exit 1
  fi
fi
# Resolve the expected SHA-256: the built-in pin for the default release,
# otherwise an operator pin file line VIDEO2X_UPDATE_SHA256_<X_Y_Z>=<sha>.
expected_sha="${EMPTY}"
if [[ "${version}" == "${DEFAULT_VERSION}" ]]; then
  expected_sha="${DEFAULT_SHA256}"
fi
pin_key="VIDEO2X_UPDATE_SHA256_$(printf '%s' "${version}" | tr '.' '_')"
pin_val="${EMPTY}"
if [[ -f "${PINS_FILE}" ]]; then
  pin_val="$(grep -E "^${pin_key}=" "${PINS_FILE}" 2>/dev/null | head -n 1 | cut -d= -f2- || true)"
fi
if [[ "${pin_val}" =~ ^[0-9a-f]{64}$ ]]; then
  expected_sha="${pin_val}"
fi
if [[ -z "${expected_sha}" && "${VIDEO2X_UPDATE_ALLOW_UNPINNED:-}" != "1" ]]; then
  echo "ERROR: no SHA-256 pin for Video2X ${version}; add ${pin_key}=<sha256> to ${PINS_FILE} or set VIDEO2X_UPDATE_ALLOW_UNPINNED=1" >&2
  exit 1
fi
current="${EMPTY}"
if [[ -f "${VIDEO2X_HOME}/VERSION" ]]; then
  current="$(tr -d '[:space:]' <"${VIDEO2X_HOME}/VERSION")"
fi
appimage_url="https://github.com/k4yt3x/video2x/releases/download/${version}/Video2X-x86_64.AppImage"
if [[ "${current}" == "${version}" && -n "${expected_sha}" ]]; then
  echo "Video2X ${version} already installed"
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "${tmpdir}"; exec 9>&- || true' EXIT
  exec 9>"${LOCK_FILE}"
  if ! flock -n 9; then
    echo "ERROR: another video2x-update is already running" >&2
    exit 1
  fi
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 -o "${tmpdir}/Video2X-x86_64.AppImage" "${appimage_url}"
  actual="$(sha256sum "${tmpdir}/Video2X-x86_64.AppImage" | awk '{print $1}')"
  if [[ "${actual}" != "${expected_sha}" ]]; then
    echo "ERROR: checksum mismatch for installed ${version}; refusing to proceed" >&2
    exit 1
  fi
  echo "Video2X ${version} verified (SHA-256 OK); nothing to change"
  exit 0
fi
exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
  echo "ERROR: another video2x-update is already running" >&2
  exit 1
fi
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"; exec 9>&- || true' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 -o "${tmpdir}/Video2X-x86_64.AppImage" "${appimage_url}"
actual="$(sha256sum "${tmpdir}/Video2X-x86_64.AppImage" | awk '{print $1}')"
if [[ -n "${expected_sha}" && "${actual}" != "${expected_sha}" ]]; then
  echo "ERROR: Video2X AppImage checksum mismatch (expected ${expected_sha}, got ${actual})" >&2
  exit 1
fi
chmod +x "${tmpdir}/Video2X-x86_64.AppImage"
extract_dir="${tmpdir}/extract"
mkdir -p "${extract_dir}"
if ! (cd "${extract_dir}" && "${tmpdir}/Video2X-x86_64.AppImage" --appimage-extract >/dev/null 2>&1); then
  echo "ERROR: Video2X AppImage extraction failed" >&2
  exit 1
fi
app_root="${extract_dir}/squashfs-root"
if [[ ! -x "${app_root}/usr/bin/video2x" ]]; then
  echo "ERROR: Video2X CLI binary not found in AppImage (expected usr/bin/video2x)" >&2
  exit 1
fi
if ! (cd "${app_root}/usr/share/video2x" && "${app_root}/usr/bin/video2x" --help >/dev/null 2>&1); then
  echo "ERROR: staged Video2X CLI failed its --help check; existing installation untouched" >&2
  exit 1
fi
stage_dir="$(mktemp -d "${VIDEO2X_HOME}/.app-stage.XXXXXX")"
trap 'rm -rf "${tmpdir}" "${stage_dir}"; exec 9>&- || true' EXIT
cp -a "${app_root}/." "${stage_dir}/"
chmod 755 "${stage_dir}/usr/bin/video2x"
was_active=0
if systemctl is-active --quiet video2x 2>/dev/null; then
  was_active=1
fi
if [[ "${was_active}" -eq 1 ]]; then
  systemctl stop video2x || true
fi
backup_dir="${EMPTY}"
if [[ -d "${VIDEO2X_HOME}/app" ]]; then
  backup_dir="$(mktemp -d "${VIDEO2X_HOME}/.app-backup.XXXXXX")"
  rmdir "${backup_dir}"
  mv "${VIDEO2X_HOME}/app" "${backup_dir}"
fi
if ! mv "${stage_dir}" "${VIDEO2X_HOME}/app"; then
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    mv "${backup_dir}" "${VIDEO2X_HOME}/app" || true
  fi
  if [[ "${was_active}" -eq 1 ]]; then
    systemctl start video2x 2>/dev/null || true
  fi
  echo "ERROR: failed to install the staged Video2X tree; previous version restored" >&2
  exit 1
fi
ln -sf "${VIDEO2X_HOME}/app/usr/bin/video2x" "${VIDEO2X_BIN_DIR}/video2x"
chmod 755 "${VIDEO2X_HOME}/app/usr/bin/video2x"
printf '%s\n' "${version}" >"${VIDEO2X_HOME}/VERSION"
if [[ -n "${expected_sha}" ]]; then
  printf '%s\n' "${expected_sha}" >"${VIDEO2X_HOME}/APPIMAGE_SHA256"
fi
if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
  rm -rf "${backup_dir}"
fi
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start video2x || true
fi
echo "Installed Video2X ${version}"
VUPDATE
chmod 755 /usr/local/bin/video2x-update
msg_ok "Created Video2X Updater"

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

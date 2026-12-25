#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/browser-use/web-ui

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/web-ui"
SRC_DIR="${APP_DIR}/src"
VENV_DIR="${APP_DIR}/.venv"
DATA_DIR="/var/lib/webui"
ENV_FILE="${APP_DIR}/.env"
BROWSERS_DIR="${APP_DIR}/ms-playwright"
UV_PYTHON_DIR="${APP_DIR}/uv-python"

# Pinned upstream release. browser-use/web-ui publishes no release
# assets and no checksum file (v3.0.0 is a source tag), so this
# installer fetches the tagged codeload tarball over HTTPS and, for
# the pinned release, verifies the SHA-256 recorded below (digest of
# the v3.0.0 tarball, recorded after downloading and hashing it).
# Any other tag is fetched HTTPS-only because upstream publishes no
# digest to verify it against. Override with var_webui_version
# (e.g. 3.0.0 or v3.0.0). Optional var_webui_ollama_endpoint (e.g.
# http://<ollama-container-ip>:11434) is seeded into .env so the UI
# can use an Ollama instance outside this container; it is a URL,
# not a secret. LLM API keys are never supplied to this installer:
# they are seeded as an empty template (mode 600) for the operator
# to fill in inside the container (see below).
WEBUI_VERSION="${var_webui_version:-3.0.0}"
WEBUI_VERSION="${WEBUI_VERSION#v}"
if [[ ! "${WEBUI_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_webui_version: ${WEBUI_VERSION} (expected X.Y.Z)"
  exit 1
fi
WEBUI_OLLAMA_ENDPOINT="${var_webui_ollama_endpoint:-}"
if [[ -n "${WEBUI_OLLAMA_ENDPOINT}" && ! "${WEBUI_OLLAMA_ENDPOINT}" =~ ^https?://[A-Za-z0-9._~:/?=*%#+-]+$ ]]; then
  msg_error "Invalid var_webui_ollama_endpoint: ${WEBUI_OLLAMA_ENDPOINT} (expected http(s)://host[:port][/path] with no spaces or shell metacharacters; edit /opt/web-ui/.env after install for anything else)"
  exit 1
fi

msg_info "Installing Dependencies"
# Playwright Chromium runtime libraries are installed by the updater
# helper (playwright install-deps) against the exact browser build
# it downloads; xvfb provides the virtual display upstream's Docker
# image serves on :99, without the VNC/noVNC viewer (see the service
# unit below).
$STD apt-get install -y \
  ca-certificates \
  curl \
  fontconfig \
  fonts-liberation \
  fonts-noto-color-emoji \
  git \
  jq \
  xvfb
msg_ok "Installed Dependencies"

msg_info "Installing uv"
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
if ! command -v uv >/dev/null 2>&1; then
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
    https://astral.sh/uv/install.sh | sh
  install -m 0755 "$HOME/.local/bin/uv" /usr/local/bin/uv
  install -m 0755 "$HOME/.local/bin/uvx" /usr/local/bin/uvx
fi
export UV_CACHE_DIR="${UV_CACHE_DIR:-/var/cache/uv}"
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-${UV_PYTHON_DIR}}"
msg_ok "Installed uv"

msg_info "Creating Web UI User and Directories"
if ! id webui >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "$DATA_DIR" --shell /usr/sbin/nologin webui
fi
# /opt/web-ui stays root-owned: the webui service user only reads and
# executes the source, venv and browser builds that root (the
# updater) manages. The service user owns its home (/var/lib/webui,
# browser profile and caches) and the app's tmp tree under the
# source directory (downloads, recordings, agent history).
install -d -m 0755 "$APP_DIR" "$BROWSERS_DIR" "$UV_PYTHON_DIR" /var/cache/uv
install -d -o webui -g webui -m 0750 "$DATA_DIR"
msg_ok "Created Web UI User and Directories"

msg_info "Creating Web UI Updater"
cat <<'EOF' >/usr/local/bin/web-ui-update
#!/usr/bin/env bash
# Downloads a browser-use/web-ui release tarball, builds a fresh
# Python 3.11 venv at /opt/web-ui/.venv.new plus the Playwright
# Chromium build it needs, and only then stops the service and swaps
# source and venv into place. Python 3.11 is upstream's documented
# version (README: uv venv --python 3.11) and the only line this
# codebase runs on: src imports distutils, removed in Python 3.12.
# /opt/web-ui/.env (LLM keys) is never read or rewritten here; the
# running service reads it through the src/.env symlink. Any
# failure after the swap restores the previous source and venv and
# restarts the service, so a failed update never leaves a broken
# release in place. Usage: web-ui-update [latest | vX.Y.Z | X.Y.Z]
set -uo pipefail

APP_DIR="/opt/web-ui"
SRC_DIR="${APP_DIR}/src"
VENV_DIR="${APP_DIR}/.venv"
VENV_NEW="${APP_DIR}/.venv.new"
ENV_FILE="${APP_DIR}/.env"
BROWSERS_DIR="${APP_DIR}/ms-playwright"
UV_PYTHON_DIR="${APP_DIR}/uv-python"
VERSION_FILE="${APP_DIR}/VERSION"
SERVICE="web-ui"
PORT="7788"

export PATH="/usr/local/bin:${PATH}"
export UV_CACHE_DIR="${UV_CACHE_DIR:-/var/cache/uv}"
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-${UV_PYTHON_DIR}}"
export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-${BROWSERS_DIR}}"

# Serialize concurrent updates: the staging swap (src.prev,
# .venv.prev) must not be overwritten by a second run.
exec 9>/run/web-ui-update.lock || {
  echo "ERROR: cannot open update lock /run/web-ui-update.lock" >&2
  exit 1
}
flock -n 9 || {
  echo "ERROR: another Web UI update is already running (lock /run/web-ui-update.lock held); aborting" >&2
  exit 1
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/browser-use/web-ui/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/browser-use/web-ui/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Web UI release tag: ${tag}" >&2
  exit 1
}
target_version="${tag#v}"

current_version=""
if [[ -f "${VERSION_FILE}" ]]; then
  current_version="$(tr -d '[:space:]' <"${VERSION_FILE}" || true)"
fi

if [[ "${current_version}" == "${target_version}" && -x "${VENV_DIR}/bin/python" && -f "${SRC_DIR}/webui.py" ]]; then
  echo "Web UI ${tag} already installed; nothing to do."
  exit 0
fi

# A downgrade can break the operator's .env contract and the venv
# built for a newer requirements.txt; refuse it like the other
# Heretek updaters. Install the older release by recreating the
# container with var_webui_version pinned.
if [[ "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
  [[ "$(printf '%s\n%s\n' "${current_version}" "${target_version}" | sort -V | tail -n 1)" != "${target_version}" ]]; then
  echo "ERROR: resolved Web UI ${target_version} is older than installed ${current_version}; refusing to downgrade" >&2
  exit 1
fi

# Pinned-release checksum, recorded in install/web-ui-install.sh for
# v3.0.0. Upstream publishes no checksum file; any other tag is
# fetched HTTPS-only and has no digest to verify against.
expected_sha256=""
if [[ "${target_version}" == "3.0.0" ]]; then
  expected_sha256="6553866ec3c514faa34770d175d50e7a6f685dd1854d94353d41a6e4f634be3c"
fi

tmpdir="$(mktemp -d)"
cleanup_tmp() {
  rm -rf "${tmpdir}"
}
trap cleanup_tmp EXIT

tarball="${tmpdir}/web-ui-${tag}.tar.gz"
echo "Downloading Web UI ${tag}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "https://github.com/browser-use/web-ui/archive/refs/tags/${tag}.tar.gz" -o "${tarball}" || {
  echo "ERROR: download of Web UI ${tag} failed; service left unchanged" >&2
  exit 1
}
if [[ -n "${expected_sha256}" ]]; then
  echo "${expected_sha256}  ${tarball}" | sha256sum -c --quiet - || {
    echo "ERROR: SHA-256 verification failed for web-ui-${tag}.tar.gz; service left unchanged" >&2
    exit 1
  }
  echo "Verified Web UI ${tag} checksum"
fi

mkdir -p "${tmpdir}/new"
tar xzf "${tarball}" -C "${tmpdir}/new" --strip-components=1 || {
  echo "ERROR: failed to extract web-ui-${tag}.tar.gz; service left unchanged" >&2
  exit 1
}
[[ -f "${tmpdir}/new/webui.py" && -f "${tmpdir}/new/requirements.txt" ]] || {
  echo "ERROR: extracted web-ui-${tag}.tar.gz is missing webui.py/requirements.txt; service left unchanged" >&2
  exit 1
}

# Build the replacement venv and browser before touching the running
# service: /opt/web-ui/.venv.new is a fresh Python 3.11 venv, and
# Playwright browsers land in the shared, revision-addressed
# ms-playwright directory (additive: the previous venv's chromium
# revision stays on disk, so a rollback needs no re-download).
mkdir -p "${APP_DIR}" "${BROWSERS_DIR}" "${UV_PYTHON_DIR}" "${UV_CACHE_DIR}"
echo "Building Web UI ${tag} Python 3.11 environment"
rm -rf "${VENV_NEW}"
uv venv --python 3.11 "${VENV_NEW}" || {
  echo "ERROR: uv venv creation failed for Web UI ${tag}; service left unchanged" >&2
  exit 1
}
uv pip install --python "${VENV_NEW}/bin/python" -r "${tmpdir}/new/requirements.txt" || {
  echo "ERROR: dependency install failed for Web UI ${tag}; service left unchanged" >&2
  rm -rf "${VENV_NEW}"
  exit 1
}
echo "Installing Chromium OS dependencies"
"${VENV_NEW}/bin/playwright" install-deps chromium || {
  echo "ERROR: Chromium dependency install failed for Web UI ${tag}; service left unchanged" >&2
  rm -rf "${VENV_NEW}"
  exit 1
}
echo "Downloading Chromium for Web UI ${tag}"
"${VENV_NEW}/bin/playwright" install chromium || {
  echo "ERROR: Chromium download failed for Web UI ${tag}; service left unchanged" >&2
  rm -rf "${VENV_NEW}"
  exit 1
}
chrome_bin="$(find "${BROWSERS_DIR}" -maxdepth 4 -path '*/chromium-*/chrome-linux64/chrome' -type f 2>/dev/null | head -n 1)"
[[ -n "${chrome_bin}" && -x "${chrome_bin}" ]] || {
  echo "ERROR: Chromium binary missing under ${BROWSERS_DIR} after install; service left unchanged" >&2
  rm -rf "${VENV_NEW}"
  exit 1
}
chmod -R a+rX "${BROWSERS_DIR}"
(cd "${tmpdir}/new" && "${VENV_NEW}/bin/python" -c "import webui") || {
  echo "ERROR: Web UI ${tag} does not import in the new venv; service left unchanged" >&2
  rm -rf "${VENV_NEW}"
  exit 1
}

# Resume state: restart the service after the swap only if it was
# enabled or running (a first install leaves it stopped here; the
# installer enables it after this helper returns).
should_run=0
if systemctl is-enabled --quiet "${SERVICE}" 2>/dev/null || systemctl is-active --quiet "${SERVICE}" 2>/dev/null; then
  should_run=1
fi

swap_started=0
rollback_done=0
prepare_tmp_dirs() {
  mkdir -p "${SRC_DIR}/tmp/downloads" "${SRC_DIR}/tmp/agent_history" \
    "${SRC_DIR}/tmp/record_videos" "${SRC_DIR}/tmp/traces"
  chown -R webui:webui "${SRC_DIR}/tmp"
  chmod 0750 "${SRC_DIR}/tmp"
}
wait_healthy() {
  local deadline=$((SECONDS + $1))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${PORT}/" 2>/dev/null || true)"
    case "${code}" in
    2* | 3*) return 0 ;;
    esac
    sleep 2
  done
  return 1
}
rollback_update() {
  [[ "${rollback_done}" -eq 1 ]] && return 0
  rollback_done=1
  echo "ERROR: Web UI ${tag} failed; restoring previous release" >&2
  systemctl stop "${SERVICE}" >/dev/null 2>&1 || true
  rm -rf "${SRC_DIR}" "${VENV_NEW}"
  if [[ -d "${SRC_DIR}.prev" ]]; then
    mv "${SRC_DIR}.prev" "${SRC_DIR}"
  fi
  if [[ -d "${VENV_DIR}.prev" ]]; then
    mv "${VENV_DIR}.prev" "${VENV_DIR}"
  fi
  if [[ -d "${SRC_DIR}" ]]; then
    ln -sf "../$(basename "${ENV_FILE}")" "${SRC_DIR}/.env"
    prepare_tmp_dirs
  fi
  if [[ "${should_run}" -eq 1 && -d "${SRC_DIR}" && -d "${VENV_DIR}" ]]; then
    systemctl start "${SERVICE}" >/dev/null 2>&1 || true
    if ! wait_healthy 60; then
      echo "ERROR: previous Web UI release restored but the service did not become healthy; check: journalctl -u ${SERVICE} -n 50" >&2
    fi
  fi
}
fail() {
  echo "ERROR: $1" >&2
  if [[ "${swap_started}" -eq 1 ]]; then
    rollback_update
  else
    rm -rf "${VENV_NEW}"
  fi
  exit 1
}

# From here on every failure rolls back to /opt/web-ui/src.prev and
# /opt/web-ui/.venv.prev (kept until the new release is proven) and
# restarts the previous service: an explicit stop is not recovered
# by Restart=on-failure, so a failed update must never leave the
# service stopped on a broken swap. .env is outside src/ and is
# never touched by the swap.
echo "Stopping ${SERVICE} service"
systemctl stop "${SERVICE}" || fail "stopping ${SERVICE} failed; previous release left in place"
swap_started=1

rm -rf "${SRC_DIR}.prev" "${VENV_DIR}.prev"
if [[ -d "${SRC_DIR}" ]]; then
  mv "${SRC_DIR}" "${SRC_DIR}.prev" || fail "preserving previous Web UI source failed"
fi
cp -a "${tmpdir}/new" "${SRC_DIR}" || fail "installing Web UI ${tag} source failed"
if [[ -d "${VENV_DIR}" ]]; then
  mv "${VENV_DIR}" "${VENV_DIR}.prev" || fail "preserving previous Web UI venv failed"
fi
mv "${VENV_NEW}" "${VENV_DIR}" || fail "installing Web UI ${tag} venv failed"
ln -sf "../$(basename "${ENV_FILE}")" "${SRC_DIR}/.env" || fail "linking ${ENV_FILE} into the source tree failed"
prepare_tmp_dirs || fail "creating Web UI tmp directories failed"
echo "Installed Web UI ${tag}"

if [[ "${should_run}" -eq 1 ]]; then
  echo "Starting ${SERVICE} service"
  systemctl start "${SERVICE}" || fail "starting ${SERVICE} after the swap failed"
  wait_healthy 90 || fail "Web UI ${tag} did not become healthy on port ${PORT} within 90 seconds (check: journalctl -u ${SERVICE} -n 50)"
fi

# Activation confirmed: only now record the release as installed
# and drop the preserved previous tree.
echo "${target_version}" >"${VERSION_FILE}"
rm -rf "${SRC_DIR}.prev" "${VENV_DIR}.prev"
echo "Web UI ${tag} is installed"
EOF
chmod +x /usr/local/bin/web-ui-update
msg_ok "Created Web UI Updater"

msg_info "Creating Web UI Service"
# IN_DOCKER=true is upstream browser-use's own switch
# (browser_use/browser/browser.py reads the IN_DOCKER env var):
# it adds CHROME_DOCKER_ARGS (--no-sandbox, --disable-dev-shm-usage,
# --no-xshm), which an unprivileged LXC needs because Chromium's
# setuid sandbox and a large /dev/shm are not available there.
# xvfb-run provides the virtual display (:99) upstream's Docker
# image serves, so the browser can run headed; no VNC/noVNC viewer
# is installed (upstream's 6080 viewer is a Docker-only extra).
cat <<'EOF' >/etc/systemd/system/web-ui.service
[Unit]
Description=Browser Use Web UI (Gradio browser agent)
Documentation=https://github.com/browser-use/web-ui
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=webui
Group=webui
Environment=HOME=/var/lib/webui
Environment=PLAYWRIGHT_BROWSERS_PATH=/opt/web-ui/ms-playwright
Environment=IN_DOCKER=true
WorkingDirectory=/opt/web-ui/src
ExecStart=/usr/bin/xvfb-run -a -s "-screen 0 1920x1080x24 -nolisten tcp -ac" /opt/web-ui/.venv/bin/python /opt/web-ui/src/webui.py --ip 0.0.0.0 --port 7788
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateDevices=true
LockPersonality=true
ReadWritePaths=/opt/web-ui/src/tmp /var/lib/webui

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created Web UI Service"

msg_info "Installing Browser Use Web UI ${WEBUI_VERSION}"
if ! $STD /usr/local/bin/web-ui-update "v${WEBUI_VERSION}"; then
  msg_error "Web UI ${WEBUI_VERSION} install failed. Check: journalctl -u web-ui -n 50"
  exit 1
fi
msg_ok "Installed Browser Use Web UI ${WEBUI_VERSION}"

msg_info "Creating Web UI Configuration"
# Seeded once from upstream's .env.example and never rewritten by
# updates: the operator's LLM endpoint URLs and API keys live here
# (mode 600, owned by the service user; the web-ui-update helper
# never touches it). load_dotenv() in webui.py reads it through the
# src/.env symlink the updater maintains.
if [[ ! -f "$ENV_FILE" ]]; then
  $STD install -o webui -g webui -m 0600 "${SRC_DIR}/.env.example" "$ENV_FILE"
  msg_ok "Created ${ENV_FILE} (mode 0600) from upstream template; add your LLM API keys there"
fi
if [[ -n "${WEBUI_OLLAMA_ENDPOINT}" ]]; then
  if grep -q '^OLLAMA_ENDPOINT=' "$ENV_FILE"; then
    sed -i "s|^OLLAMA_ENDPOINT=.*|OLLAMA_ENDPOINT=${WEBUI_OLLAMA_ENDPOINT}|" "$ENV_FILE"
  else
    echo "OLLAMA_ENDPOINT=${WEBUI_OLLAMA_ENDPOINT}" >>"$ENV_FILE"
  fi
  chown webui:webui "$ENV_FILE"
  chmod 0600 "$ENV_FILE"
  msg_info "Seeded OLLAMA_ENDPOINT=${WEBUI_OLLAMA_ENDPOINT} in ${ENV_FILE}"
fi
msg_ok "Created Web UI Configuration"

msg_info "Enabling and Starting Web UI Service"
$STD systemctl enable -q --now web-ui
msg_ok "Started Web UI Service"

msg_info "Waiting for Web UI to become healthy"
WEBUI_HEALTHY=""
WEBUI_HEALTH_DEADLINE=$((SECONDS + 90))
while ((SECONDS < WEBUI_HEALTH_DEADLINE)); do
  WEBUI_CODE="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:7788/" 2>/dev/null || true)"
  case "${WEBUI_CODE}" in
  2* | 3*) WEBUI_HEALTHY="yes" ;;
  *) ;;
  esac
  if [[ -n "${WEBUI_HEALTHY}" ]]; then
    break
  fi
  sleep 2
done
if [[ -z "${WEBUI_HEALTHY}" ]]; then
  msg_error "Web UI did not become healthy within 90 seconds. Check: journalctl -u web-ui"
  exit 1
fi
msg_ok "Web UI is healthy (Gradio on port 7788 over plain HTTP with no built-in authentication; keep it on a trusted LAN or behind an HTTPS reverse proxy, and add your LLM keys in ${ENV_FILE})"

motd_ssh
customize
cleanup_lxc

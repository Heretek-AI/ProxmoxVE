#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/exo-explore/exo

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/exo"
SRC_DIR="${APP_DIR}/src"
VENV_DIR="${APP_DIR}/.venv"
DATA_HOME="/var/lib/exo"
ENV_DIR="/etc/exo"
ENV_FILE="${ENV_DIR}/exo.env"

# Pinned upstream release. Upstream ships no Linux release assets (the
# v1.0.71 release asset is the macOS app .dmg) and no PyPI package, so
# this installs the tagged source tarball, builds the dashboard with
# npm and syncs the environment with uv, exactly as upstream's README
# ("Run from Source (Linux)") describes: uv sync --extra mlx-cpu creates
# the native .venv for the checkout. The venv is pinned to the fixed
# path /opt/exo/.venv (UV_PROJECT_ENVIRONMENT) so the source swap in
# ct/exo.sh update_script never relocates it (a venv is not relocatable:
# its console scripts embed the creation path). Upstream publishes no
# checksum file for the source tarball; the SHA-256 below is the
# codeload tarball digest for v1.0.71, recorded after downloading and
# hashing it. Override with var_exo_version (e.g. 1.0.72 or v1.0.72);
# non-pinned tags are fetched HTTPS-only because upstream publishes no
# digest to verify them against.
EXO_VERSION="${var_exo_version:-1.0.71}"
EXO_VERSION="${EXO_VERSION#v}"
if [[ ! "${EXO_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_exo_version: ${EXO_VERSION} (expected X.Y.Z)"
  exit 1
fi
EXO_SHA256=""
if [[ "${EXO_VERSION}" == "1.0.71" ]]; then
  EXO_SHA256="d6673fe5e23ddecbf3014e1cab03a6eb2af19428301ec628ab49838c9ee42c56"
fi

msg_info "Installing Dependencies"
# Per upstream README (Linux): uv, Node.js >= 18 (dashboard build) and a
# stable Rust toolchain (the exo-rs workspace member is built by
# uv sync). build-essential/pkg-config are the C-linker prerequisites
# of that Rust/Python native build; python3 is Debian 13's 3.13, which
# satisfies upstream's requires-python ==3.13.* (uv fetches a managed
# 3.13 interpreter if the system one is not usable).
$STD apt-get install -y \
  build-essential \
  ca-certificates \
  curl \
  git \
  jq \
  nodejs \
  npm \
  pkg-config \
  python3
msg_ok "Installed Dependencies"

msg_info "Installing uv"
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
if ! command -v uv >/dev/null 2>&1; then
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
    https://astral.sh/uv/install.sh | sh
  cp "$HOME/.local/bin/uv" /usr/local/bin/uv
  cp "$HOME/.local/bin/uvx" /usr/local/bin/uvx
fi
export UV_CACHE_DIR="${UV_CACHE_DIR:-/var/cache/uv}"
msg_ok "Installed uv"

msg_info "Installing Rust (stable, via rustup)"
export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v cargo >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 -sSf --retry 3 --connect-timeout 30 --max-time 300 \
    https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal
  export PATH="$HOME/.cargo/bin:$PATH"
fi
command -v cargo >/dev/null 2>&1 || {
  msg_error "cargo not found after rustup install; refusing to continue"
  exit 1
}
msg_ok "Installed Rust"

msg_info "Creating EXO User and Directories"
if ! id exo >/dev/null 2>&1; then
  $STD useradd --system --create-home --home-dir "$DATA_HOME" --shell /usr/sbin/nologin exo
fi
# /opt/exo stays root-owned: the exo service user only reads/executes
# the source, dashboard build and venv that root (the updater) manages.
install -d -m 0755 "$APP_DIR" "$ENV_DIR"
install -d -o exo -g exo -m 0750 "$DATA_HOME" \
  "${DATA_HOME}/.config/exo" \
  "${DATA_HOME}/.local/share/exo" \
  "${DATA_HOME}/.cache/exo"
msg_ok "Created EXO User and Directories"

msg_info "Downloading EXO ${EXO_VERSION}"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits
# for. Replacing it would break that reporting, so every failure
# branch below cleans up EXO_TMP explicitly (cf. install/mira-install.sh).
EXO_TMP="$(mktemp -d)"
EXO_TGZ="exo-v${EXO_VERSION}.tar.gz"
if ! $STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
  "https://github.com/exo-explore/exo/archive/refs/tags/v${EXO_VERSION}.tar.gz" -o "${EXO_TMP}/${EXO_TGZ}"; then
  msg_error "Download of EXO ${EXO_VERSION} failed; refusing to install"
  rm -rf "$EXO_TMP"
  exit 1
fi
msg_ok "Downloaded EXO ${EXO_VERSION}"
if [[ -n "$EXO_SHA256" ]]; then
  if ! echo "${EXO_SHA256}  ${EXO_TMP}/${EXO_TGZ}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum verification failed for ${EXO_TGZ}; refusing to install"
    rm -rf "$EXO_TMP"
    exit 1
  fi
  msg_ok "Verified EXO ${EXO_VERSION} checksum"
fi
mkdir -p "${EXO_TMP}/new"
if ! tar xzf "${EXO_TMP}/${EXO_TGZ}" -C "${EXO_TMP}/new" --strip-components=1 ||
  [[ ! -f "${EXO_TMP}/new/pyproject.toml" || ! -f "${EXO_TMP}/new/dashboard/package.json" ]]; then
  msg_error "Failed to extract ${EXO_TGZ}; refusing to install"
  rm -rf "$EXO_TMP"
  exit 1
fi
rm -rf "$SRC_DIR"
cp -a "${EXO_TMP}/new" "$SRC_DIR"
rm -rf "$EXO_TMP"
msg_ok "Installed EXO ${EXO_VERSION} source to ${SRC_DIR}"

msg_info "Building EXO Dashboard"
export PATH="/root/.cargo/bin:/usr/local/bin:$PATH"
if ! (cd "${SRC_DIR}/dashboard" && npm install --ignore-scripts --no-audit --no-fund && npm run build); then
  msg_error "Failed to build the EXO dashboard; refusing to install"
  exit 1
fi
msg_ok "Built EXO Dashboard"

msg_info "Installing EXO Python Environment"
if ! UV_PROJECT_ENVIRONMENT="$VENV_DIR" uv sync --project "$SRC_DIR" --extra mlx-cpu --no-build; then
  msg_error "uv sync failed for EXO ${EXO_VERSION}; refusing to install"
  exit 1
fi
runuser -u exo -- env HOME="$DATA_HOME" \
  XDG_CONFIG_HOME="${DATA_HOME}/.config" \
  XDG_DATA_HOME="${DATA_HOME}/.local/share" \
  XDG_CACHE_HOME="${DATA_HOME}/.cache" \
  "${VENV_DIR}/bin/exo" --version >/dev/null
msg_ok "Installed EXO Python Environment"

echo "$EXO_VERSION" >"${APP_DIR}/VERSION"

msg_info "Creating EXO Configuration"
# No secrets belong in this file (upstream's EXO_* variables carry no
# credentials); it ships root:exo 0640 and is written only when missing
# so operator edits survive a reinstall. All cluster nodes must run the
# same EXO version and the same EXO_ZENOH_NAMESPACE to discover each
# other (see frontend/public/json/exo.json notes).
if [[ ! -f "$ENV_FILE" ]]; then
  cat <<'EOF' >"$ENV_FILE"
# EXO node settings (systemd EnvironmentFile). No credentials belong here.
# Cluster isolation: give each separate cluster its own namespace, set
# identically on every node of that cluster:
#EXO_ZENOH_NAMESPACE=exo
# Run with only already-downloaded local models (no network fetches):
#EXO_OFFLINE=false
# Enable image model support:
#EXO_ENABLE_IMAGE_MODELS=false
# Additional writable model directories (first with enough free space
# is used), colon-separated; downloaded models still default to
# /var/lib/exo/.local/share/exo/models:
#EXO_MODELS_DIRS=
# Read-only directories holding pre-downloaded models (e.g. NFS),
# colon-separated; models there cannot be deleted by EXO:
#EXO_MODELS_READ_ONLY_DIRS=
# Default directory for model downloads and caches (always first):
#EXO_DEFAULT_MODELS_DIR=/var/lib/exo/.local/share/exo/models
EOF
  chown root:exo "$ENV_FILE"
  chmod 0640 "$ENV_FILE"
  msg_ok "Created EXO env file ${ENV_FILE} (mode 0640)"
fi

msg_info "Creating EXO Service"
cat <<EOF >/etc/systemd/system/exo.service
[Unit]
Description=EXO - local AI cluster node (dashboard and OpenAI-compatible API)
Documentation=https://github.com/exo-explore/exo
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=exo
Group=exo
Environment=HOME=${DATA_HOME}
Environment=XDG_CONFIG_HOME=${DATA_HOME}/.config
Environment=XDG_DATA_HOME=${DATA_HOME}/.local/share
Environment=XDG_CACHE_HOME=${DATA_HOME}/.cache
EnvironmentFile=-${ENV_FILE}
WorkingDirectory=${SRC_DIR}
ExecStart=${VENV_DIR}/bin/exo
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
ReadWritePaths=${DATA_HOME}

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created EXO Service"

msg_info "Enabling and Starting EXO Service"
$STD systemctl enable -q --now exo
msg_ok "Started EXO Service"

msg_info "Waiting for EXO to become healthy"
EXO_HEALTHY=""
EXO_HEALTH_DEADLINE=$((SECONDS + 60))
while ((SECONDS < EXO_HEALTH_DEADLINE)); do
  EXO_CODE="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:52415/" 2>/dev/null || true)"
  case "${EXO_CODE}" in
  2* | 3*) EXO_HEALTHY="yes" ;;
  *) ;;
  esac
  if [[ -n "${EXO_HEALTHY}" ]]; then
    break
  fi
  sleep 2
done
if [[ -z "${EXO_HEALTHY}" ]]; then
  msg_error "EXO did not become healthy within 60 seconds. Check: journalctl -u exo"
  exit 1
fi
msg_ok "EXO is healthy (dashboard/API on port 52415 over plain HTTP; keep it on a trusted LAN or behind an HTTPS reverse proxy)"

motd_ssh
customize
cleanup_lxc

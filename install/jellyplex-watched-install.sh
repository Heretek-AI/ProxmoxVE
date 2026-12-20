#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/luigi311/JellyPlex-Watched

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

JELLYPLEX_WATCHED_DEFAULT_VERSION="9.1.0"
JELLYPLEX_WATCHED_ROOT="/opt/jellyplex-watched"
JELLYPLEX_WATCHED_STATE_DIR="${JELLYPLEX_WATCHED_ROOT}/var/jellyplex-watched"
JELLYPLEX_WATCHED_CONFIG_FILE="${JELLYPLEX_WATCHED_STATE_DIR}/config.yaml"
JELLYPLEX_WATCHED_GITHUB_REPO="luigi311/JellyPlex-Watched"

jellyplex_watched_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

jellyplex_watched_seed_config() {
  local sample="$1"
  local config_dir="$2"
  local config_file="$3"

  install -d -m 0700 "$config_dir"
  if [[ -s "$config_file" ]]; then
    chmod 600 "$config_file"
    return 0
  fi
  if [[ ! -r "$sample" ]]; then
    msg_error "Sample config not found at ${sample}"
    return 1
  fi
  install -m 0600 "$sample" "$config_file"
  return 0
}

jellyplex_watched_wait_for_running() {
  local deadline pid
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if systemctl is-active --quiet jellyplex-watched; then
      pid="$(systemctl show -p MainPID --value jellyplex-watched 2>/dev/null || true)"
      if [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 0 )) && [[ -r "/proc/${pid}/cmdline" ]] \
        && tr '\0' ' ' <"/proc/${pid}/cmdline" | grep -aq "app/main.py" \
        && [[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]]; then
        sleep 3
        if systemctl is-active --quiet jellyplex-watched; then
          return 0
        fi
      fi
    fi
    sleep 2
  done
  journalctl -u jellyplex-watched -n 40 --no-pager >&2 || true
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  JELLYPLEX_WATCHED_VERSION="${JELLYPLEX_WATCHED_VERSION:-$JELLYPLEX_WATCHED_DEFAULT_VERSION}"
  if ! jellyplex_watched_version_valid "$JELLYPLEX_WATCHED_VERSION"; then
    msg_error "Invalid JELLYPLEX_WATCHED_VERSION '${JELLYPLEX_WATCHED_VERSION}'"
    exit 1
  fi
  JELLYPLEX_WATCHED_VERSION="${JELLYPLEX_WATCHED_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    zstd
  msg_ok "Installed System Dependencies"

  PYTHON_VERSION="3.13" setup_uv

  msg_info "Downloading JellyPlex-Watched ${JELLYPLEX_WATCHED_VERSION}"
  install -d -m 0755 "$JELLYPLEX_WATCHED_ROOT" "${JELLYPLEX_WATCHED_ROOT}/app" "${JELLYPLEX_WATCHED_ROOT}/bin"
  tmp_tar="$(mktemp /tmp/jellyplex-watched.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${JELLYPLEX_WATCHED_GITHUB_REPO}/archive/refs/tags/v${JELLYPLEX_WATCHED_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${JELLYPLEX_WATCHED_GITHUB_REPO}/archive/refs/tags/${JELLYPLEX_WATCHED_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${JELLYPLEX_WATCHED_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded JellyPlex-Watched ${JELLYPLEX_WATCHED_VERSION}"

  msg_info "Installing Python 3.13 Environment via uv"
  if [[ -f "${JELLYPLEX_WATCHED_ROOT}/app/uv.lock" ]]; then
    (
      cd "${JELLYPLEX_WATCHED_ROOT}/app"
      UV_PROJECT_ENVIRONMENT="${JELLYPLEX_WATCHED_ROOT}/.venv" $STD uv sync --locked --no-dev --python 3.13
    )
  else
    $STD uv venv --python 3.13 "${JELLYPLEX_WATCHED_ROOT}/.venv"
    $STD uv pip install --python "${JELLYPLEX_WATCHED_ROOT}/.venv/bin/python" "${JELLYPLEX_WATCHED_ROOT}/app"
  fi
  msg_ok "Installed Python Environment"

  msg_info "Seeding JellyPlex-Watched Configuration"
  JELLYPLEX_WATCHED_SAMPLE_FILE="${JELLYPLEX_WATCHED_ROOT}/app/sample.config.yaml"
  [[ -r "$JELLYPLEX_WATCHED_SAMPLE_FILE" ]] || JELLYPLEX_WATCHED_SAMPLE_FILE="${JELLYPLEX_WATCHED_ROOT}/app/config.yaml"
  if [[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]]; then
    jellyplex_watched_seed_config "$JELLYPLEX_WATCHED_SAMPLE_FILE" "$JELLYPLEX_WATCHED_STATE_DIR" "$JELLYPLEX_WATCHED_CONFIG_FILE"
    msg_ok "Existing ${JELLYPLEX_WATCHED_CONFIG_FILE} preserved; credentials not regenerated"
  else
    jellyplex_watched_seed_config "$JELLYPLEX_WATCHED_SAMPLE_FILE" "$JELLYPLEX_WATCHED_STATE_DIR" "$JELLYPLEX_WATCHED_CONFIG_FILE"
    if grep -qE 'PLEX_TOKEN_HERE|JELLYFIN_API_KEY_HERE|EMBY_API_KEY_HERE' "$JELLYPLEX_WATCHED_CONFIG_FILE"; then
      msg_ok "Seeded sample config to ${JELLYPLEX_WATCHED_CONFIG_FILE} (mode 0600)"
    else
      msg_ok "Seeded ${JELLYPLEX_WATCHED_CONFIG_FILE}"
    fi
  fi

  msg_info "Installing Launcher"
  cat >"${JELLYPLEX_WATCHED_ROOT}/bin/jellyplex-watched" <<EOF
#!/usr/bin/env bash
set -euo pipefail
JELLYPLEX_WATCHED_ROOT="${JELLYPLEX_WATCHED_ROOT}"
JELLYPLEX_WATCHED_CONFIG_DEFAULT="${JELLYPLEX_WATCHED_CONFIG_FILE}"
EOF
  cat >>"${JELLYPLEX_WATCHED_ROOT}/bin/jellyplex-watched" <<'EOF'
JELLYPLEX_WATCHED_PYTHON="${JELLYPLEX_WATCHED_ROOT}/.venv/bin/python"
if [[ ! -x "$JELLYPLEX_WATCHED_PYTHON" ]]; then
  echo "ERROR: JellyPlex-Watched launcher points at nonexistent Python runtime: $JELLYPLEX_WATCHED_PYTHON" >&2
  exit 1
fi
export YAML_FILE="${YAML_FILE:-$JELLYPLEX_WATCHED_CONFIG_DEFAULT}"
export PYTHONUNBUFFERED=1
JELLYPLEX_WATCHED_ENTRY="${JELLYPLEX_WATCHED_ROOT}/app/main.py"
if [[ ! -f "$JELLYPLEX_WATCHED_ENTRY" && -f "${JELLYPLEX_WATCHED_ROOT}/app/app/main.py" ]]; then
  JELLYPLEX_WATCHED_ENTRY="${JELLYPLEX_WATCHED_ROOT}/app/app/main.py"
fi
exec "$JELLYPLEX_WATCHED_PYTHON" "$JELLYPLEX_WATCHED_ENTRY" "$@"
EOF
  chmod 0755 "${JELLYPLEX_WATCHED_ROOT}/bin/jellyplex-watched"
  ln -sf "${JELLYPLEX_WATCHED_ROOT}/bin/jellyplex-watched" /usr/local/bin/jellyplex-watched
  printf '%s\n' "$JELLYPLEX_WATCHED_VERSION" > "${JELLYPLEX_WATCHED_ROOT}/version.txt"
  msg_ok "Installed Launcher"

  msg_info "Creating Service"
  cat <<EOF >/etc/systemd/system/jellyplex-watched.service
[Unit]
Description=JellyPlex-Watched Sync Daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${JELLYPLEX_WATCHED_STATE_DIR}
Environment=YAML_FILE=${JELLYPLEX_WATCHED_CONFIG_FILE}
ExecStart=/usr/local/bin/jellyplex-watched
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q jellyplex-watched
  systemctl restart jellyplex-watched
  msg_ok "Created Service"

  msg_info "Verifying JellyPlex-Watched Process"
  if ! jellyplex_watched_wait_for_running; then
    msg_error "JellyPlex-Watched did not pass the process probe within 120 seconds"
    exit 1
  fi
  msg_ok "JellyPlex-Watched is running (outbound sync daemon; no local socket bound)"

  motd_ssh
  customize
fi

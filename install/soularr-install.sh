#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mrusse/soularr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

SOULARR_DEFAULT_HOST="127.0.0.1"
SOULARR_DEFAULT_PORT="18047"
SOULARR_DEFAULT_VERSION="1.2.3"
SOULARR_ROOT="/opt/soularr"
SOULARR_ENV_FILE="${SOULARR_ROOT}/soularr.env"
SOULARR_VAR_DIR="${SOULARR_ROOT}/var/soularr"
SOULARR_CONFIG_FILE="${SOULARR_VAR_DIR}/config.ini"
SOULARR_SAMPLE_CONFIG="${SOULARR_ROOT}/app/config.ini"
SOULARR_GITHUB_REPO="mrusse/soularr"

soularr_host_valid() {
  local host="$1"
  case "$host" in
    localhost|::1|"[::1]") return 0 ;;
    *) ;;
  esac
  if [[ "$host" =~ ^127\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local IFS='.'
    local -a octets
    read -ra octets <<< "$host"
    local o
    for o in "${octets[@]}"; do
      [[ "$o" =~ ^(0|[1-9][0-9]*)$ ]] && (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
  fi
  return 1
}

soularr_port_valid() {
  local port="$1"
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 ))
}

soularr_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" != .* && "$version" != *..* ]] || return 1
  [[ "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

soularr_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$SOULARR_ENV_FILE" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    local lhs="${line%%=*}"
    lhs="${lhs%"${lhs##*[![:space:]]}"}"
    [[ "$lhs" == "$key" ]] || continue
    local val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    found="$val"
  done < "$SOULARR_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

soularr_config_host() {
  local val
  val="$(soularr_env_value "SOULARR_HOST" || true)"
  if [[ -n "$val" ]] && soularr_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${SOULARR_HOST:-$SOULARR_DEFAULT_HOST}"
  fi
}

soularr_config_port() {
  local val
  val="$(soularr_env_value "SOULARR_PORT" || true)"
  if [[ -n "$val" ]] && soularr_port_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${SOULARR_PORT:-$SOULARR_DEFAULT_PORT}"
  fi
}

soularr_probe_host() {
  local host="$1"
  case "$host" in
    localhost|"") printf '127.0.0.1\n' ;;
    ::1|"[::1]") printf '[::1]\n' ;;
    *) printf '%s\n' "$host" ;;
  esac
}

soularr_health_once() {
  local probe_url="$1"
  local code
  code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

soularr_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(soularr_config_host)"
  port="$(soularr_config_port)"
  probe_host="$(soularr_probe_host "$host")"
  probe_url="http://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if soularr_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

soularr_seed_env() {
  mkdir -p "$(dirname "$SOULARR_ENV_FILE")" "$SOULARR_VAR_DIR"
  chmod 700 "$SOULARR_VAR_DIR"
  if [[ -s "$SOULARR_ENV_FILE" ]]; then
    msg_info "Existing ${SOULARR_ENV_FILE} preserved"
  else
    (
      umask 077
      {
        printf '# Soularr service environment (systemd EnvironmentFile, mode 0600).\n'
        printf '# Apply edits with: systemctl restart soularr\n'
        printf '# Non-secret daemon settings only. Lidarr/Slskd API keys belong in\n'
        printf '# %s (mode 0600), never in this file.\n' "$SOULARR_CONFIG_FILE"
        printf 'SOULARR_HOST=%s\n' "$SOULARR_HOST"
        printf 'SOULARR_PORT=%s\n' "$SOULARR_PORT"
        printf 'SOULARR_VAR=%s\n' "$SOULARR_VAR_DIR"
        printf 'SCRIPT_INTERVAL=300\n'
        printf 'WEBUI_ENABLED=true\n'
      } >"$SOULARR_ENV_FILE"
    )
    msg_ok "Wrote ${SOULARR_ENV_FILE} (mode 0600)"
  fi
  chmod 600 "$SOULARR_ENV_FILE"
}

soularr_seed_config() {
  mkdir -p "$(dirname "$SOULARR_CONFIG_FILE")"
  chmod 700 "$(dirname "$SOULARR_CONFIG_FILE")"
  if [[ -s "$SOULARR_CONFIG_FILE" ]]; then
    msg_info "Existing ${SOULARR_CONFIG_FILE} preserved"
  else
    if [[ ! -s "$SOULARR_SAMPLE_CONFIG" ]]; then
      msg_error "Sample config not found at ${SOULARR_SAMPLE_CONFIG}; refusing to invent API-key configuration."
      return 1
    fi
    local tmp_config=""
    tmp_config="$(mktemp "${SOULARR_CONFIG_FILE}.tmp.XXXXXX")" || return 1
    if ! (
      umask 077
      cp "$SOULARR_SAMPLE_CONFIG" "$tmp_config" && chmod 600 "$tmp_config"
    ); then
      rm -f -- "$tmp_config"
      return 1
    fi
    if ! mv -f -- "$tmp_config" "$SOULARR_CONFIG_FILE"; then
      rm -f -- "$tmp_config"
      return 1
    fi
    msg_ok "Seeded ${SOULARR_CONFIG_FILE} (mode 0600)"
  fi
  chmod 600 "$SOULARR_CONFIG_FILE"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  SOULARR_HOST="${SOULARR_HOST:-${var_soularr_host:-$SOULARR_DEFAULT_HOST}}"
  SOULARR_PORT="${SOULARR_PORT:-${var_soularr_port:-$SOULARR_DEFAULT_PORT}}"
  SOULARR_VERSION="${SOULARR_VERSION:-$SOULARR_DEFAULT_VERSION}"

  if ! soularr_host_valid "$SOULARR_HOST"; then
    msg_error "Invalid SOULARR_HOST '${SOULARR_HOST}' (must be loopback 127.x, localhost, or ::1)"
    exit 1
  fi
  if ! soularr_port_valid "$SOULARR_PORT"; then
    msg_error "Invalid SOULARR_PORT '${SOULARR_PORT}'"
    exit 1
  fi
  if ! soularr_version_valid "$SOULARR_VERSION"; then
    msg_error "Invalid SOULARR_VERSION '${SOULARR_VERSION}'"
    exit 1
  fi
  SOULARR_VERSION="${SOULARR_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    jq \
    zstd
  msg_ok "Installed System Dependencies"

  PYTHON_VERSION="3.12" setup_uv

  msg_info "Downloading Soularr ${SOULARR_VERSION}"
  install -d -m 0755 "$SOULARR_ROOT" "${SOULARR_ROOT}/app" "${SOULARR_ROOT}/bin"
  tmp_tar="$(mktemp /tmp/soularr.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${SOULARR_GITHUB_REPO}/archive/refs/tags/v${SOULARR_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${SOULARR_GITHUB_REPO}/archive/refs/tags/${SOULARR_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${SOULARR_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded Soularr ${SOULARR_VERSION}"

  msg_info "Creating Python 3.12 Virtual Environment"
  $STD uv venv --python 3.12 "${SOULARR_ROOT}/.venv"
  $STD uv pip install --python "${SOULARR_ROOT}/.venv/bin/python" \
    -r "${SOULARR_ROOT}/app/requirements.txt" flask waitress
  msg_ok "Installed Python Dependencies"

  soularr_seed_env
  soularr_seed_config

  msg_info "Installing Soularr Launcher"
  cat >"${SOULARR_ROOT}/bin/soularr" <<EOF
#!/usr/bin/env bash
set -euo pipefail
SOULARR_ROOT="${SOULARR_ROOT}"
SOULARR_ENV_FILE="${SOULARR_ENV_FILE}"
SOULARR_DEFAULT_VAR="${SOULARR_VAR_DIR}"
EOF
  cat >>"${SOULARR_ROOT}/bin/soularr" <<'EOF'
if [[ -r "$SOULARR_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$SOULARR_ENV_FILE"
  set +a
fi

SOULARR_HOST="${SOULARR_HOST:-127.0.0.1}"
SOULARR_PORT="${SOULARR_PORT:-18047}"
SOULARR_VAR="${SOULARR_VAR:-$SOULARR_DEFAULT_VAR}"
SCRIPT_INTERVAL="${SCRIPT_INTERVAL:-300}"
WEBUI_ENABLED="${WEBUI_ENABLED:-true}"

case "$SOULARR_HOST" in
  localhost|::1|"[::1]"|127.*) ;;
  *)
    echo "ERROR: refusing non-loopback SOULARR_HOST=$SOULARR_HOST" >&2
    exit 1
    ;;
esac

install -d -m 0700 "$SOULARR_VAR" "${SOULARR_VAR}/logs"
export SOULARR_VAR
ln -sfn "${SOULARR_VAR}/config.ini" "${SOULARR_ROOT}/app/config.ini"
ln -sfn "${SOULARR_VAR}/logs" "${SOULARR_ROOT}/app/logs"

PY="${SOULARR_ROOT}/.venv/bin/python"
cd "${SOULARR_ROOT}/app"

if [[ "$WEBUI_ENABLED" == "true" && -f "${SOULARR_ROOT}/app/webui/webui.py" ]]; then
  "$PY" -u "${SOULARR_ROOT}/app/webui/webui.py" --var-dir "$SOULARR_VAR" --host "$SOULARR_HOST" --port "$SOULARR_PORT" &
  webui_pid=$!
  trap 'kill "$webui_pid" 2>/dev/null || true' EXIT INT TERM
  while true; do
    "$PY" -u "${SOULARR_ROOT}/app/soularr.py" || true
    sleep "$SCRIPT_INTERVAL" &
    wait $! || true
    if ! kill -0 "$webui_pid" 2>/dev/null; then
      wait "$webui_pid" || true
      exit 1
    fi
  done
else
  while true; do
    "$PY" -u "${SOULARR_ROOT}/app/soularr.py" || true
    sleep "$SCRIPT_INTERVAL" &
    wait $! || true
  done
fi
EOF
  chmod 0755 "${SOULARR_ROOT}/bin/soularr"
  ln -sf "${SOULARR_ROOT}/bin/soularr" /usr/local/bin/soularr
  printf '%s\n' "$SOULARR_VERSION" > "${SOULARR_ROOT}/version.txt"
  msg_ok "Installed Soularr Launcher"

  msg_info "Creating Service"
  cat <<EOF >/etc/systemd/system/soularr.service
[Unit]
Description=Soularr Daemon and WebUI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${SOULARR_ENV_FILE}
ExecStart=/usr/local/bin/soularr
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q soularr
  systemctl restart soularr
  msg_ok "Created Service"

  msg_info "Waiting for Soularr WebUI"
  if ! soularr_wait_for_health; then
    msg_error "Soularr failed health probe within 120s"
    exit 1
  fi
  msg_ok "Soularr is healthy"

  motd_ssh
  customize
fi

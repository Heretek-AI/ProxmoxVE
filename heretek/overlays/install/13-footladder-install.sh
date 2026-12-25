#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/wasi-master/13ft

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

THIRTEEN_FOOTLADDER_DEFAULT_HOST="127.0.0.1"
THIRTEEN_FOOTLADDER_DEFAULT_PORT="18156"
THIRTEEN_FOOTLADDER_DEFAULT_VERSION="0.5.0"
THIRTEEN_FOOTLADDER_ROOT="/opt/thirteen-footladder"
THIRTEEN_FOOTLADDER_ENV_FILE="${THIRTEEN_FOOTLADDER_ROOT}/thirteen-footladder.env"
THIRTEEN_FOOTLADDER_VAR_DIR="${THIRTEEN_FOOTLADDER_ROOT}/var"
THIRTEEN_FOOTLADDER_GITHUB_REPO="wasi-master/13ft"

thirteen_footladder_host_valid() {
  local host="$1"
  [[ -n "$host" && ! "$host" =~ [[:space:]] && ! "$host" =~ [/\\] ]]
}

thirteen_footladder_port_valid() {
  local name="$1" port="$2"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
    msg_error "${name} must be 1..65535 (got '${port}')"
    return 1
  }
}

thirteen_footladder_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

thirteen_footladder_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$THIRTEEN_FOOTLADDER_ENV_FILE" ]] || return 1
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
  done < "$THIRTEEN_FOOTLADDER_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

thirteen_footladder_env_host() {
  local val
  val="$(thirteen_footladder_env_value "THIRTEEN_FOOTLADDER_HOST" || true)"
  if [[ -n "$val" ]] && thirteen_footladder_host_valid "$val"; then
    printf '%s\n' "$val"
  else
    printf '%s\n' "${THIRTEEN_FOOTLADDER_HOST:-$THIRTEEN_FOOTLADDER_DEFAULT_HOST}"
  fi
}

thirteen_footladder_env_port() {
  local val
  val="$(thirteen_footladder_env_value "THIRTEEN_FOOTLADDER_PORT" || true)"
  if [[ "$val" =~ ^[0-9]{1,5}$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )); then
    printf '%s\n' "$((10#$val))"
  else
    printf '%s\n' "${THIRTEEN_FOOTLADDER_PORT:-$THIRTEEN_FOOTLADDER_DEFAULT_PORT}"
  fi
}

thirteen_footladder_probe_host() {
  local host="$1"
  case "$host" in
    0.0.0.0|127.0.0.1|localhost|""|::) printf '127.0.0.1\n' ;;
    \[*\]) printf '%s\n' "$host" ;;
    *:*) printf '[%s]\n' "$host" ;;
    *) printf '%s\n' "$host" ;;
  esac
}

thirteen_footladder_health_once() {
  local probe_url="$1"
  local body code
  body="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${body##*$'\n'}"
  [[ "$code" == "200" ]] || return 1
  grep -qi "13ft" <<< "${body%$'\n'*}"
}

thirteen_footladder_wait_for_health() {
  local host port probe_host probe_url deadline
  host="$(thirteen_footladder_env_host)"
  port="$(thirteen_footladder_env_port)"
  probe_host="$(thirteen_footladder_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    if thirteen_footladder_health_once "$probe_url"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  THIRTEEN_FOOTLADDER_HOST="${THIRTEEN_FOOTLADDER_HOST:-${var_thirteen_footladder_host:-$THIRTEEN_FOOTLADDER_DEFAULT_HOST}}"
  THIRTEEN_FOOTLADDER_PORT="${THIRTEEN_FOOTLADDER_PORT:-${var_thirteen_footladder_port:-$THIRTEEN_FOOTLADDER_DEFAULT_PORT}}"
  THIRTEEN_FOOTLADDER_VERSION="${THIRTEEN_FOOTLADDER_VERSION:-$THIRTEEN_FOOTLADDER_DEFAULT_VERSION}"

  if ! thirteen_footladder_host_valid "$THIRTEEN_FOOTLADDER_HOST"; then
    msg_error "Invalid THIRTEEN_FOOTLADDER_HOST '${THIRTEEN_FOOTLADDER_HOST}'"
    exit 1
  fi
  thirteen_footladder_port_valid "THIRTEEN_FOOTLADDER_PORT" "$THIRTEEN_FOOTLADDER_PORT" || exit 1
  if ! thirteen_footladder_version_valid "$THIRTEEN_FOOTLADDER_VERSION"; then
    msg_error "Invalid THIRTEEN_FOOTLADDER_VERSION '${THIRTEEN_FOOTLADDER_VERSION}'"
    exit 1
  fi
  THIRTEEN_FOOTLADDER_VERSION="${THIRTEEN_FOOTLADDER_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    jq \
    zstd
  msg_ok "Installed System Dependencies"

  PYTHON_VERSION="3.13" setup_uv

  msg_info "Downloading 13 Foot Ladder ${THIRTEEN_FOOTLADDER_VERSION}"
  install -d -m 0755 "$THIRTEEN_FOOTLADDER_ROOT" "${THIRTEEN_FOOTLADDER_ROOT}/app" "${THIRTEEN_FOOTLADDER_ROOT}/bin"
  install -d -m 0700 "$THIRTEEN_FOOTLADDER_VAR_DIR"
  tmp_tar="$(mktemp /tmp/13ft.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${THIRTEEN_FOOTLADDER_GITHUB_REPO}/archive/refs/tags/v${THIRTEEN_FOOTLADDER_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${THIRTEEN_FOOTLADDER_GITHUB_REPO}/archive/refs/tags/${THIRTEEN_FOOTLADDER_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${THIRTEEN_FOOTLADDER_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded 13 Foot Ladder ${THIRTEEN_FOOTLADDER_VERSION}"

  msg_info "Creating Python 3.13 Virtual Environment"
  $STD uv venv --python 3.13 "${THIRTEEN_FOOTLADDER_ROOT}/.venv"
  $STD uv pip install --python "${THIRTEEN_FOOTLADDER_ROOT}/.venv/bin/python" \
    -r "${THIRTEEN_FOOTLADDER_ROOT}/app/requirements.txt" gunicorn
  msg_ok "Installed Python Dependencies"

  msg_info "Seeding Environment Configuration"
  if [[ -f "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
    chmod 600 "$THIRTEEN_FOOTLADDER_ENV_FILE"
    msg_ok "Existing ${THIRTEEN_FOOTLADDER_ENV_FILE} preserved"
  else
    umask 077
    {
      printf '# 13 Foot Ladder service environment (mode 0600, no secrets).\n'
      printf 'THIRTEEN_FOOTLADDER_HOST=%s\n' "$THIRTEEN_FOOTLADDER_HOST"
      printf 'THIRTEEN_FOOTLADDER_PORT=%s\n' "$THIRTEEN_FOOTLADDER_PORT"
      printf 'THIRTEEN_FOOTLADDER_VAR=%s\n' "$THIRTEEN_FOOTLADDER_VAR_DIR"
      printf 'LOCALE=%s\n' "${LOCALE:-en}"
    } >"$THIRTEEN_FOOTLADDER_ENV_FILE"
    chmod 600 "$THIRTEEN_FOOTLADDER_ENV_FILE"
    msg_ok "Seeded ${THIRTEEN_FOOTLADDER_ENV_FILE}"
  fi

  msg_info "Installing Launcher"
  cat >"${THIRTEEN_FOOTLADDER_ROOT}/bin/thirteen-footladder" <<EOF
#!/usr/bin/env bash
set -euo pipefail
THIRTEEN_FOOTLADDER_ROOT="${THIRTEEN_FOOTLADDER_ROOT}"
THIRTEEN_FOOTLADDER_ENV_FILE="${THIRTEEN_FOOTLADDER_ENV_FILE}"
EOF
  cat >>"${THIRTEEN_FOOTLADDER_ROOT}/bin/thirteen-footladder" <<'EOF'
if [[ -r "$THIRTEEN_FOOTLADDER_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$THIRTEEN_FOOTLADDER_ENV_FILE"
  set +a
fi

host="${THIRTEEN_FOOTLADDER_HOST:-127.0.0.1}"
port="${THIRTEEN_FOOTLADDER_PORT:-18156}"
export LOCALE="${LOCALE:-en}"

cd "${THIRTEEN_FOOTLADDER_ROOT}/app/app"
exec "${THIRTEEN_FOOTLADDER_ROOT}/.venv/bin/python" -m gunicorn \
  --bind "${host}:${port}" \
  --worker-class gthread \
  --workers 1 \
  --threads 4 \
  --timeout 120 \
  portable:app
EOF
  chmod 0755 "${THIRTEEN_FOOTLADDER_ROOT}/bin/thirteen-footladder"
  ln -sf "${THIRTEEN_FOOTLADDER_ROOT}/bin/thirteen-footladder" /usr/local/bin/thirteen-footladder
  printf '%s\n' "$THIRTEEN_FOOTLADDER_VERSION" > "${THIRTEEN_FOOTLADDER_ROOT}/version.txt"
  msg_ok "Installed Launcher"

  msg_info "Creating Systemd Service"
  cat <<EOF >/etc/systemd/system/thirteen-footladder.service
[Unit]
Description=13 Foot Ladder (13ft) Web Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${THIRTEEN_FOOTLADDER_ENV_FILE}
ExecStart=/usr/local/bin/thirteen-footladder
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q thirteen-footladder
  systemctl restart thirteen-footladder
  msg_ok "Created Systemd Service"

  msg_info "Waiting for 13 Foot Ladder Web UI"
  if ! thirteen_footladder_wait_for_health; then
    msg_error "13 Foot Ladder failed GET / probe within 120s"
    exit 1
  fi
  msg_ok "13 Foot Ladder is healthy"

  motd_ssh
  customize
fi

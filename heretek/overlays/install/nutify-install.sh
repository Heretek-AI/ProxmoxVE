#!/usr/bin/env bash
# Copyright (c) 2021-2026 community-scripts ORG
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/DartSteven/Nutify

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

NUTIFY_DEFAULT_HOST="127.0.0.1"
NUTIFY_DEFAULT_PORT="18039"
NUTIFY_DEFAULT_VERSION="0.3.0"
NUTIFY_ROOT="/opt/nutify"
NUTIFY_ENV_FILE="${NUTIFY_ROOT}/nutify.env"
NUTIFY_VAR_DIR="${NUTIFY_ROOT}/var/nutify"
NUTIFY_GITHUB_REPO="DartSteven/Nutify"

nutify_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" && "$version" =~ ^v?[0-9]+(\.[0-9A-Za-z-]+)*$ ]]
}

nutify_env_value() {
  local key="$1"
  local line found=""
  [[ -r "$NUTIFY_ENV_FILE" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue
    local lhs="${line%%=*}"
    lhs="${lhs%"${lhs##*[![:space:]]}"}"
    lhs="${lhs#export }"
    lhs="${lhs#"${lhs%%[![:space:]]*}"}"
    [[ "$lhs" == "$key" ]] || continue
    local val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ "$val" != \"*\" && "$val" != \'*\' ]]; then
      val="${val%%[[:space:]]#*}"
      val="${val%"${val##*[![:space:]]}"}"
    fi
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "$val" == \"*\" ) || ( "$val" == \'*\' ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    found="$val"
  done < "$NUTIFY_ENV_FILE"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

nutify_settings_value() {
  local key="$1" var_dir setting_file val
  var_dir="$(nutify_env_value "NUTIFY_VAR" || true)"
  var_dir="${var_dir:-$NUTIFY_VAR_DIR}"
  setting_file="${var_dir}/app/config/settings.txt"
  [[ -r "$setting_file" ]] || return 1
  val="$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$setting_file" | tail -n 1)"
  val="${val%%$'\r'}"
  val="${val%%#*}"
  val="${val%"${val##*[![:space:]]}"}"
  [[ -n "$val" ]] || return 1
  printf '%s\n' "$val"
}

nutify_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost | "") printf '127.0.0.1\n' ;;
  ::) printf '127.0.0.1\n' ;;
  \[*\]) printf '%s\n' "$host" ;;
  *:*) printf '[%s]\n' "$host" ;;
  *) printf '%s\n' "$host" ;;
  esac
}

nutify_wait_for_health() {
  local host port probe_host probe_url code deadline
  local probe_scheme="${NUTIFY_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid NUTIFY_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  host="$(nutify_settings_value "SERVER_HOST" || true)"
  port="$(nutify_settings_value "SERVER_PORT" || true)"
  [[ -n "$host" ]] || host="${NUTIFY_HOST:-$NUTIFY_DEFAULT_HOST}"
  [[ -n "$port" ]] || port="${NUTIFY_PORT:-$NUTIFY_DEFAULT_PORT}"
  probe_host="$(nutify_probe_host "$host")"
  probe_url="${probe_scheme}://${probe_host}:${port}/"
  deadline=$((SECONDS + 120))
  while (( SECONDS < deadline )); do
    code="$(curl -sS --proto "=${probe_scheme}" --proto-redir "=${probe_scheme}" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
    if [[ "$code" =~ ^[23][0-9]{2}$ ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  NUTIFY_HOST="${NUTIFY_HOST:-${var_nutify_host:-$NUTIFY_DEFAULT_HOST}}"
  NUTIFY_PORT="${NUTIFY_PORT:-${var_nutify_port:-$NUTIFY_DEFAULT_PORT}}"
  NUTIFY_VERSION="${NUTIFY_VERSION:-$NUTIFY_DEFAULT_VERSION}"

  if ! nutify_version_valid "$NUTIFY_VERSION"; then
    msg_error "Invalid NUTIFY_VERSION '${NUTIFY_VERSION}'"
    exit 1
  fi
  NUTIFY_VERSION="${NUTIFY_VERSION#v}"

  msg_info "Installing System Dependencies"
  $STD apt update
  $STD apt install -y \
    ca-certificates \
    curl \
    jq \
    msmtp \
    nut-client \
    openssl \
    zstd
  msg_ok "Installed System Dependencies"

  NODE_VERSION="22" setup_nodejs
  PYTHON_VERSION="3.13" setup_uv

  msg_info "Downloading Nutify ${NUTIFY_VERSION}"
  install -d -m 0755 "$NUTIFY_ROOT" "${NUTIFY_ROOT}/app" "${NUTIFY_ROOT}/bin"
  install -d -m 0700 "$NUTIFY_VAR_DIR" "${NUTIFY_VAR_DIR}/instance" "${NUTIFY_VAR_DIR}/logs" "${NUTIFY_VAR_DIR}/config"
  tmp_tar="$(mktemp /tmp/nutify.XXXXXX.tar.gz)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
    "https://github.com/${NUTIFY_GITHUB_REPO}/archive/refs/tags/v${NUTIFY_VERSION}.tar.gz" -o "$tmp_tar" 2>/dev/null; then
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 60 \
      "https://github.com/${NUTIFY_GITHUB_REPO}/archive/refs/tags/${NUTIFY_VERSION}.tar.gz" -o "$tmp_tar"
  fi
  tar -xzf "$tmp_tar" -C "${NUTIFY_ROOT}/app" --strip-components=1
  rm -f "$tmp_tar"
  msg_ok "Downloaded Nutify ${NUTIFY_VERSION}"

  if [[ -d "${NUTIFY_ROOT}/app/nutify/frontend/app" ]]; then
    msg_info "Building Nutify Frontend"
    (
      cd "${NUTIFY_ROOT}/app/nutify/frontend/app"
      export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=2048}"
      $STD npm ci --no-audit --no-fund
      $STD npm run build
    )
    msg_ok "Built Nutify Frontend"
  fi

  msg_info "Creating Python 3.13 Virtual Environment"
  req_tmp="$(mktemp /tmp/nutify-req.XXXXXX.txt)"
  grep -vi '^kaleido==' "${NUTIFY_ROOT}/app/nutify/requirements.txt" >"$req_tmp"
  $STD uv venv --python 3.13 "${NUTIFY_ROOT}/.venv"
  $STD uv pip install --python "${NUTIFY_ROOT}/.venv/bin/python" -r "$req_tmp"
  rm -f "$req_tmp"
  msg_ok "Installed Python Dependencies"

  msg_info "Seeding Nutify Configuration"
  if [[ -f "$NUTIFY_ENV_FILE" ]]; then
    chmod 600 "$NUTIFY_ENV_FILE"
    msg_ok "Existing ${NUTIFY_ENV_FILE} preserved"
  else
    secret_key="$(openssl rand -hex 32)"
    umask 077
    cat >"$NUTIFY_ENV_FILE" <<EOF
NUTIFY_HOST=${NUTIFY_HOST}
NUTIFY_PORT=${NUTIFY_PORT}
NUTIFY_VAR=${NUTIFY_VAR_DIR}
SECRET_KEY=${secret_key}
EOF
    chmod 600 "$NUTIFY_ENV_FILE"
    msg_ok "Seeded ${NUTIFY_ENV_FILE}"
  fi

  if [[ ! -f "${NUTIFY_VAR_DIR}/config/settings.txt" ]]; then
    (
      umask 077
      if [[ -s "${NUTIFY_ROOT}/app/nutify/config/settings.txt" ]]; then
        cp -f "${NUTIFY_ROOT}/app/nutify/config/settings.txt" "${NUTIFY_VAR_DIR}/config/settings.txt"
        sed -i -E "s/^[[:space:]]*SERVER_HOST[[:space:]]*=.*/SERVER_HOST = ${NUTIFY_HOST}/; s/^[[:space:]]*SERVER_PORT[[:space:]]*=.*/SERVER_PORT = ${NUTIFY_PORT}/" \
          "${NUTIFY_VAR_DIR}/config/settings.txt"
      else
        cat >"${NUTIFY_VAR_DIR}/config/settings.txt" <<EOF
SERVER_HOST = ${NUTIFY_HOST}
SERVER_PORT = ${NUTIFY_PORT}
EOF
      fi
    )
    chmod 600 "${NUTIFY_VAR_DIR}/config/settings.txt"
  fi

  msg_info "Installing Nutify Launcher"
  cat >"${NUTIFY_ROOT}/bin/nutify" <<EOF
#!/usr/bin/env bash
set -euo pipefail
NUTIFY_ROOT="${NUTIFY_ROOT}"
NUTIFY_ENV_FILE="${NUTIFY_ENV_FILE}"
NUTIFY_DEFAULT_VAR="${NUTIFY_VAR_DIR}"
NUTIFY_DEFAULT_HOST="${NUTIFY_DEFAULT_HOST}"
NUTIFY_DEFAULT_PORT="${NUTIFY_DEFAULT_PORT}"
EOF
  cat >>"${NUTIFY_ROOT}/bin/nutify" <<'EOF'
if [[ -r "$NUTIFY_ENV_FILE" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$NUTIFY_ENV_FILE"
  set +a
fi

NUTIFY_VAR="${NUTIFY_VAR:-$NUTIFY_DEFAULT_VAR}"
NUTIFY_HOST="${NUTIFY_HOST:-$NUTIFY_DEFAULT_HOST}"
NUTIFY_PORT="${NUTIFY_PORT:-$NUTIFY_DEFAULT_PORT}"
export NUTIFY_VAR NUTIFY_HOST NUTIFY_PORT

install -d -m 0700 "$NUTIFY_VAR" "${NUTIFY_VAR}/app" "${NUTIFY_VAR}/instance" "${NUTIFY_VAR}/logs" "${NUTIFY_VAR}/config"
for item in "${NUTIFY_ROOT}/app/nutify/"*; do
  base="$(basename "$item")"
  case "$base" in
    instance|logs|config) ;;
    *)
      rm -rf "${NUTIFY_VAR}/app/${base}"
      cp -a "$item" "${NUTIFY_VAR}/app/${base}"
      ;;
  esac
done

ln -sfn "${NUTIFY_VAR}/instance" "${NUTIFY_VAR}/app/instance"
ln -sfn "${NUTIFY_VAR}/logs" "${NUTIFY_VAR}/app/logs"
ln -sfn "${NUTIFY_VAR}/config" "${NUTIFY_VAR}/app/config"

if [[ -s "${NUTIFY_ROOT}/app/nutify/config/settings_path.txt" && ! -e "${NUTIFY_VAR}/config/settings_path.txt" ]]; then
  cp -f "${NUTIFY_ROOT}/app/nutify/config/settings_path.txt" "${NUTIFY_VAR}/config/settings_path.txt"
  sed -i -E "s|^SSL_CERT[[:space:]]*=[[:space:]]*/app/ssl/|SSL_CERT = ${NUTIFY_VAR}/app/ssl/|; s|^SSL_KEY[[:space:]]*=[[:space:]]*/app/ssl/|SSL_KEY = ${NUTIFY_VAR}/app/ssl/|" \
    "${NUTIFY_VAR}/config/settings_path.txt" || true
fi

cd "${NUTIFY_VAR}/app"
exec "${NUTIFY_ROOT}/.venv/bin/python" "${NUTIFY_VAR}/app/app.py" "$@"
EOF
  chmod 0755 "${NUTIFY_ROOT}/bin/nutify"
  ln -sf "${NUTIFY_ROOT}/bin/nutify" /usr/local/bin/nutify
  printf '%s\n' "$NUTIFY_VERSION" > "${NUTIFY_ROOT}/version.txt"
  msg_ok "Installed Nutify Launcher"

  msg_info "Creating Service"
  cat <<EOF >/etc/systemd/system/nutify.service
[Unit]
Description=Nutify UPS Monitoring Web UI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${NUTIFY_ENV_FILE}
ExecStart=/usr/local/bin/nutify
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable -q nutify
  systemctl start nutify
  msg_ok "Created Service"

  msg_info "Waiting for Nutify Web UI"
  if ! nutify_wait_for_health; then
    msg_error "Nutify failed health probe on $(nutify_probe_host "${NUTIFY_HOST}"):${NUTIFY_PORT}"
    exit 1
  fi
  msg_ok "Nutify is healthy"

  motd_ssh
  customize
fi

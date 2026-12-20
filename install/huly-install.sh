#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/hcengineering/huly-selfhost

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Huly (hcengineering/huly-selfhost, EPL-2.0) ships as a 13-service Docker Compose
# stack (no single native binary exists upstream). This installer fetches the
# upstream release directly from GitHub, stages compose.yml and .huly.nginx
# under /opt/huly/releases/<tag>, provisions Docker Engine via setup_docker,
# seeds mode-0600 secrets once, and supervises the stack under systemd.
HULY_VERSION="${HULY_VERSION:-latest}"
HULY_HOST="${HULY_HOST:-${var_huly_host:-127.0.0.1}}"
HULY_PORT="${HULY_PORT:-${var_huly_port:-18119}}"
HULY_HOST_ADDRESS="${HULY_HOST_ADDRESS:-${var_huly_host_address:-}}"

HULY_STATE_DIR="/opt/huly"
HULY_RELEASES_DIR="${HULY_STATE_DIR}/releases"
HULY_CURRENT_LINK="${HULY_STATE_DIR}/current"
HULY_ENV_FILE="${HULY_STATE_DIR}/huly.env"
HULY_CREDS_FILE="/root/huly-credentials.txt"
HULY_VERSION_FILE="${HULY_STATE_DIR}/.installed_version"
HULY_LAUNCHER="/usr/local/bin/huly"

huly_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

huly_port_valid() {
  local name="$1" port="$2"
  case "$port" in
  '' | *[!0-9]*)
    msg_error "Invalid ${name} value: $port"
    return 1
    ;;
  *)
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

huly_host_address_valid() {
  local value="$1"
  if [[ "$value" == *..* ]]; then
    return 1
  fi
  [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]
}

if ! huly_port_valid HULY_PORT "$HULY_PORT"; then
  exit 1
fi
if ! huly_host_valid "$HULY_HOST"; then
  msg_error "Invalid HULY_HOST value: $HULY_HOST (expected 127.0.0.1, 0.0.0.0, localhost, or a dotted IPv4 bind)"
  exit 1
fi
if [[ "$HULY_VERSION" != "latest" && (! "$HULY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$HULY_VERSION" == *".."*) ]]; then
  msg_error "Invalid HULY_VERSION value: $HULY_VERSION"
  exit 1
fi
if [[ -z "$HULY_HOST_ADDRESS" ]]; then
  HULY_HOST_ADDRESS="localhost:${HULY_PORT}"
fi
if ! huly_host_address_valid "$HULY_HOST_ADDRESS"; then
  msg_error "Invalid HULY_HOST_ADDRESS value: $HULY_HOST_ADDRESS (expected bare host or host:port)"
  exit 1
fi

huly_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$HULY_ENV_FILE" 2>/dev/null | tail -n 1
}

huly_config_host() {
  local host=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    host="$(huly_env_value HTTP_BIND)"
  fi
  if ! huly_host_valid "$host"; then
    host="$HULY_HOST"
  fi
  if ! huly_host_valid "$host"; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

huly_config_port() {
  local port=""
  if [[ -s "$HULY_ENV_FILE" ]]; then
    port="$(huly_env_value HTTP_PORT)"
  fi
  if ! huly_port_valid HTTP_PORT "$port" 2>/dev/null; then
    port="$HULY_PORT"
  fi
  if ! huly_port_valid HTTP_PORT "$port" 2>/dev/null; then
    port="18119"
  fi
  printf '%s\n' "$port"
}

huly_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

huly_health_once() {
  local probe_url="$1" code
  code="$(curl -sS --proto '=http' --proto-redir '=http' \
    --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' \
    "$probe_url" 2>/dev/null || true)"
  case "$code" in
  2[0-9][0-9] | 3[0-9][0-9])
    return 0
    ;;
  *)
    return 1
    ;;
  esac
}

huly_wait_for_health() {
  local host port probe_host deadline probe_url
  local probe_scheme="http"
  host="$(huly_config_host)"
  port="$(huly_config_port)"
  probe_host="$(huly_probe_host "$host")"
  if [[ "$probe_host" == "127.0.0.1" ]]; then
    probe_url="http://127.0.0.1:${port}/"
  else
    probe_url="${probe_scheme}://${probe_host}:${port}/"
  fi
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    if huly_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

huly_resolve_tag() {
  if [[ "$HULY_VERSION" != "latest" ]]; then
    local raw_tag="${HULY_VERSION#v}"
    printf 'v%s\n' "$raw_tag"
    return 0
  fi
  local rel_json tag
  rel_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 5 --max-time 30 \
    "https://api.github.com/repos/hcengineering/huly-selfhost/tags?per_page=1")" || return 1
  tag="$(printf '%s\n' "$rel_json" | jq -r '.[0].name // empty')"
  if [[ -z "$tag" ]]; then
    return 1
  fi
  printf '%s\n' "$tag"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker Engine"
if ! setup_docker; then
  msg_error "Failed to install Docker Engine via setup_docker"
  exit 1
fi
if ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Compose v2 plugin is not available; refusing to enable Huly"
  exit 1
fi
msg_ok "Installed Docker Engine ($(docker --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Resolving Huly upstream release"
IMAGE_TAG="$(huly_resolve_tag)" || {
  msg_error "Failed to resolve latest Huly release tag from GitHub"
  exit 1
}
TARGET_VERSION="${IMAGE_TAG#v}"
msg_ok "Resolved Huly (${IMAGE_TAG})"

msg_info "Staging Huly release (${IMAGE_TAG})"
BUILD_TMP="$(mktemp -d)"
trap 'rm -rf "$BUILD_TMP"' EXIT
ARCHIVE_URL="https://github.com/hcengineering/huly-selfhost/archive/refs/tags/${IMAGE_TAG}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 180 \
  -o "${BUILD_TMP}/src.tar.gz" "$ARCHIVE_URL" || {
  msg_error "Failed to download Huly archive from ${ARCHIVE_URL}"
  exit 1
}
mkdir -p "${BUILD_TMP}/src"
tar --no-same-owner --strip-components=1 -xzf "${BUILD_TMP}/src.tar.gz" -C "${BUILD_TMP}/src"

if [[ ! -f "${BUILD_TMP}/src/compose.yml" ]] || [[ ! -f "${BUILD_TMP}/src/.huly.nginx" ]]; then
  msg_error "Huly release archive missing compose.yml or .huly.nginx"
  exit 1
fi

RELEASE_DIR="${HULY_RELEASES_DIR}/${TARGET_VERSION}"
rm -rf "${RELEASE_DIR}.staging"
mkdir -p "${RELEASE_DIR}.staging/share/huly"
cp -f "${BUILD_TMP}/src/compose.yml" "${BUILD_TMP}/src/.huly.nginx" "${RELEASE_DIR}.staging/share/huly/"
for opt_file in .template.huly.conf example-huly.conf setup.sh nginx.sh README.md MIGRATION.md LICENSE; do
  if [[ -f "${BUILD_TMP}/src/${opt_file}" ]]; then
    cp -f "${BUILD_TMP}/src/${opt_file}" "${RELEASE_DIR}.staging/share/huly/"
  fi
done
printf '%s\n' "$IMAGE_TAG" >"${RELEASE_DIR}.staging/.image_tag"
rm -rf "$RELEASE_DIR"
mv "${RELEASE_DIR}.staging" "$RELEASE_DIR"
ln -sfn "$RELEASE_DIR" "$HULY_CURRENT_LINK"
msg_ok "Staged Huly (${IMAGE_TAG})"

msg_info "Installing native Huly launcher"
_launcher_tmp="$(mktemp "${HULY_LAUNCHER}.XXXXXX")"
cat <<'EOF' >"$_launcher_tmp"
#!/usr/bin/env bash
set -euo pipefail

HULY_VAR_ROOT="${HULY_VAR:-/opt/huly}"
HULY_CURRENT="${HULY_VAR_ROOT}/current"
HULY_SHARE="${HULY_CURRENT}/share/huly"
HULY_ENV_FILE="${HULY_ENV_FILE:-${HULY_VAR_ROOT}/huly.env}"

case "$HULY_VAR_ROOT" in
/ | /home | /root | /usr | /etc | /var | /tmp)
  printf 'huly: refusing unsafe state root: %s\n' "$HULY_VAR_ROOT" >&2
  exit 1
  ;;
*)
  ;;
esac

huly_image_tag() {
  if [[ -s "${HULY_CURRENT}/.image_tag" ]]; then
    cat "${HULY_CURRENT}/.image_tag"
  else
    printf 'latest\n'
  fi
}

huly_prepare_runtime() {
  local file source dest tmp
  if [[ ! -d "$HULY_SHARE" ]]; then
    printf 'huly: staged assets missing at %s\n' "$HULY_SHARE" >&2
    return 1
  fi
  mkdir -p "$HULY_VAR_ROOT"
  for file in compose.yml .huly.nginx; do
    source="${HULY_SHARE}/${file}"
    dest="${HULY_VAR_ROOT}/${file}"
    if [[ ! -f "$source" ]]; then
      printf 'huly: staged asset missing: %s\n' "$source" >&2
      return 1
    fi
    if [[ -d "$dest" ]]; then
      printf 'huly: state path is a directory, not a file: %s\n' "$dest" >&2
      return 1
    fi
    if [[ -f "$dest" ]] && cmp -s "$source" "$dest"; then
      continue
    fi
    tmp="${dest}.tmp.$$"
    cp -f "$source" "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$dest"
  done
}

huly_require_docker() {
  command -v docker >/dev/null 2>&1 || {
    printf 'huly: docker CLI not found on PATH\n' >&2
    return 1
  }
  docker compose version >/dev/null 2>&1 || {
    printf 'huly: Docker Compose v2 plugin not available\n' >&2
    return 1
  }
  docker info >/dev/null 2>&1 || {
    printf 'huly: Docker daemon not reachable\n' >&2
    return 1
  }
}

huly_compose() {
  local tag
  tag="$(huly_image_tag)"
  export HULY_VERSION="$tag"
  cd "$HULY_VAR_ROOT"
  local -a compose_files=(-f "${HULY_VAR_ROOT}/compose.yml")
  if [[ -f "${HULY_VAR_ROOT}/compose.override.yml" ]]; then
    compose_files+=(-f "${HULY_VAR_ROOT}/compose.override.yml")
  fi
  exec docker compose --env-file "$HULY_ENV_FILE" "${compose_files[@]}" "$@"
}

case "${1:-}" in
--version)
  printf 'huly %s (upstream hcengineering/huly-selfhost, docker compose)\n' "$(huly_image_tag)"
  exit 0
  ;;
-h | --help)
  printf 'Usage: huly [init|up|start|stop|restart|down|ps|logs|pull|config|compose ...]\n'
  exit 0
  ;;
init)
  huly_prepare_runtime
  printf 'huly: prepared runtime assets in %s (%s)\n' "$HULY_VAR_ROOT" "$(huly_image_tag)"
  exit 0
  ;;
"" | up)
  if [[ "${1:-}" == "up" ]]; then
    shift
  fi
  huly_prepare_runtime
  huly_require_docker
  huly_compose up "$@"
  ;;
start)
  shift
  huly_prepare_runtime
  huly_require_docker
  huly_compose up -d "$@"
  ;;
stop | restart | down | ps | logs | pull | config)
  cmd="$1"
  shift
  huly_prepare_runtime
  huly_require_docker
  huly_compose "$cmd" "$@"
  ;;
compose)
  shift
  huly_prepare_runtime
  huly_require_docker
  huly_compose "$@"
  ;;
*)
  printf 'huly: unknown command: %s\n' "$1" >&2
  exit 2
  ;;
esac
EOF
chmod 0755 "$_launcher_tmp"
mv -fT "$_launcher_tmp" "$HULY_LAUNCHER"
msg_ok "Installed native Huly launcher"

msg_info "Seeding Huly service environment"
if [[ -s "$HULY_ENV_FILE" ]]; then
  msg_info "Existing ${HULY_ENV_FILE} preserved; secrets not regenerated"
else
  huly_secret="$(openssl rand -hex 32)"
  huly_cr_password="$(openssl rand -hex 32)"
  huly_rp_password="$(openssl rand -hex 32)"
  mkdir -p "$HULY_STATE_DIR"
  (
    umask 077
    {
      printf '# Huly per-instance environment (Docker Compose --env-file, mode 0600).\n'
      printf '# Generated once at install time; edit deliberately and restart.\n'
      printf '# SECRET, CR_USER_PASSWORD and REDPANDA_ADMIN_PWD protect all\n'
      printf '# application state; preserve this file with the Docker volumes.\n'
      printf 'DOCKER_NAME=huly_v7\n'
      printf 'HOST_ADDRESS=%s\n' "$HULY_HOST_ADDRESS"
      printf 'SECURE=\n'
      printf 'HTTP_BIND=%s\n' "$HULY_HOST"
      printf 'HTTP_PORT=%s\n' "$HULY_PORT"
      printf 'TITLE=Huly Self Host\n'
      printf 'DEFAULT_LANGUAGE=en\n'
      printf 'LAST_NAME_FIRST=true\n'
      printf 'CR_DATABASE=defaultdb\n'
      printf 'CR_USERNAME=selfhost\n'
      printf 'CR_USER_PASSWORD=%s\n' "$huly_cr_password"
      printf 'CR_DB_URL=postgres://selfhost:%s@cockroach:26257/defaultdb\n' "$huly_cr_password"
      printf 'REDPANDA_ADMIN_USER=superadmin\n'
      printf 'REDPANDA_ADMIN_PWD=%s\n' "$huly_rp_password"
      printf 'VOLUME_ELASTIC_PATH=\n'
      printf 'VOLUME_FILES_PATH=\n'
      printf 'VOLUME_CR_DATA_PATH=\n'
      printf 'VOLUME_CR_CERTS_PATH=\n'
      printf 'VOLUME_REDPANDA_PATH=\n'
      printf 'SECRET=%s\n' "$huly_secret"
    } >"$HULY_ENV_FILE"
  )
  unset huly_secret huly_cr_password huly_rp_password
  msg_ok "Generated Huly secrets into ${HULY_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$HULY_ENV_FILE"

if [[ ! -s "$HULY_CREDS_FILE" ]]; then
  ops_cr_password="$(huly_env_value CR_USER_PASSWORD)"
  ops_rp_password="$(huly_env_value REDPANDA_ADMIN_PWD)"
  ops_secret="$(huly_env_value SECRET)"
  ops_db_url="$(huly_env_value CR_DB_URL)"
  ops_host="$(huly_config_host)"
  ops_port="$(huly_config_port)"
  ops_host_address="$(huly_env_value HOST_ADDRESS)"
  (
    umask 077
    {
      printf '# Huly operator credentials (generated at install time, mode 0600).\n'
      printf '# Keep this file private: anyone who can read it can administer this instance.\n'
      printf 'HOST_ADDRESS=%s\n' "$ops_host_address"
      printf 'HTTP_BIND=%s\n' "$ops_host"
      printf 'HTTP_PORT=%s\n' "$ops_port"
      printf 'CR_DB_URL=%s\n' "$ops_db_url"
      printf 'CR_USER_PASSWORD=%s\n' "$ops_cr_password"
      printf 'REDPANDA_ADMIN_PWD=%s\n' "$ops_rp_password"
      printf 'SECRET=%s\n' "$ops_secret"
    } >"$HULY_CREDS_FILE"
  )
  unset ops_cr_password ops_rp_password ops_secret ops_db_url ops_host ops_port ops_host_address
  msg_ok "Wrote operator credentials to ${HULY_CREDS_FILE} (mode 0600, never printed)"
fi
chmod 600 "$HULY_CREDS_FILE"

msg_info "Preparing Huly runtime files and pulling upstream images"
if ! HULY_VAR="$HULY_STATE_DIR" HULY_ENV_FILE="$HULY_ENV_FILE" /usr/local/bin/huly init; then
  msg_error "huly init failed while materializing compose.yml/.huly.nginx"
  exit 1
fi
if ! HULY_VAR="$HULY_STATE_DIR" HULY_ENV_FILE="$HULY_ENV_FILE" /usr/local/bin/huly pull; then
  msg_error "Failed to pull Huly container images (${IMAGE_TAG})"
  exit 1
fi
msg_ok "Prepared Huly runtime files and images"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/huly.service
[Unit]
Description=Huly all-in-one team workspace (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target docker.service

[Service]
Type=simple
Environment=HULY_VAR=/opt/huly
Environment=HULY_ENV_FILE=/opt/huly/huly.env
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/huly up
ExecStop=/usr/local/bin/huly down --remove-orphans
WorkingDirectory=/opt/huly
Restart=on-failure
RestartSec=10
TimeoutStopSec=120
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q huly
systemctl restart huly
msg_ok "Created Service"

msg_info "Waiting for Huly health probe"
if ! huly_wait_for_health; then
  msg_error "Huly did not pass the HTTP / probe within 600 seconds on $(huly_config_host):$(huly_config_port). Check: journalctl -u huly"
  exit 1
fi
printf '%s\n' "$TARGET_VERSION" >"$HULY_VERSION_FILE"
msg_ok "Huly health probe passed"

motd_ssh
customize
cleanup_lxc

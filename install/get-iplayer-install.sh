#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/get-iplayer/get_iplayer

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

GETIPLAYER_REPO="get-iplayer/get_iplayer"
GETIPLAYER_VERSION="${GETIPLAYER_VERSION:-latest}"
GETIPLAYER_HOST="${GETIPLAYER_HOST:-${var_get_iplayer_host:-127.0.0.1}}"
GETIPLAYER_PORT="${GETIPLAYER_PORT:-${var_get_iplayer_port:-18051}}"
GETIPLAYER_BASE_URL="${GETIPLAYER_BASE_URL:-${var_get_iplayer_base_url:-}}"
GETIPLAYER_ENV_FILE="/opt/get-iplayer/get-iplayer.env"
GETIPLAYER_VAR_DIR="/opt/get-iplayer/var/get-iplayer"
GETIPLAYER_RECORDINGS_DIR="${GETIPLAYER_VAR_DIR}/recordings"
GETIPLAYER_APP_DIR="/opt/get-iplayer/app"
GETIPLAYER_VERSION_FILE="/opt/get-iplayer/version"

get_iplayer_host_valid() {
  local host="$1" o1 o2 o3 o4 oct
  [[ "$host" == "localhost" ]] && return 0
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for oct in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$oct > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

get_iplayer_port_valid() {
  local port="$1"
  if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]]; then
    return 1
  fi
  ((port >= 1 && port <= 65535))
}

get_iplayer_base_url_valid() {
  local url="$1"
  [[ -z "$url" ]] && return 0
  [[ "$url" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]{1,5})?/?$ ]]
}

if ! get_iplayer_host_valid "$GETIPLAYER_HOST"; then
  msg_error "Invalid GETIPLAYER_HOST value: $GETIPLAYER_HOST (expected 127.0.0.1, 0.0.0.0, localhost, or IPv4)"
  exit 1
fi
if ! get_iplayer_port_valid "$GETIPLAYER_PORT"; then
  msg_error "Invalid GETIPLAYER_PORT value: $GETIPLAYER_PORT (expected integer 1-65535 without leading zero)"
  exit 1
fi
if ! get_iplayer_base_url_valid "$GETIPLAYER_BASE_URL"; then
  msg_error "Invalid GETIPLAYER_BASE_URL value: $GETIPLAYER_BASE_URL (expected bare http(s) origin)"
  exit 1
fi
if [[ "$GETIPLAYER_VERSION" != "latest" && (! "$GETIPLAYER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GETIPLAYER_VERSION" == *".."*) ]]; then
  msg_error "Invalid GETIPLAYER_VERSION value: $GETIPLAYER_VERSION"
  exit 1
fi

get_iplayer_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GETIPLAYER_ENV_FILE" 2>/dev/null | tail -n 1
}

get_iplayer_env_host() {
  local host=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    host="$(get_iplayer_env_value GETIPLAYER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GETIPLAYER_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

get_iplayer_env_port() {
  local port=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    port="$(get_iplayer_env_value GETIPLAYER_PORT)"
  fi
  if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]]; then
    port="$GETIPLAYER_PORT"
  elif ((port < 1 || port > 65535)); then
    port="$GETIPLAYER_PORT"
  fi
  printf '%s\n' "$port"
}

get_iplayer_probe_url() {
  local host port probe_host
  host="$(get_iplayer_env_host)"
  port="$(get_iplayer_env_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    probe_host="127.0.0.1"
    ;;
  *)
    probe_host="$host"
    ;;
  esac
  case "$probe_host" in
  127.0.0.1)
    printf 'http://127.0.0.1:%s/\n' "$port"
    ;;
  *)
    printf '%s:%s/\n' "$probe_host" "$port"
    ;;
  esac
}

get_iplayer_wait_for_health() {
  local deadline probe_url code
  probe_url="$(get_iplayer_probe_url)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

get_iplayer_seed_env() {
  local env_file="$1" host="$2" port="$3" base_url="${4:-}"
  mkdir -p "$(dirname "$env_file")"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file"
    return 0
  fi
  (
    umask 077
    {
      printf '# Get_iPlayer Web PVR Manager environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Apply edits with: systemctl restart get-iplayer\n'
      printf 'GETIPLAYER_HOST=%s\n' "$host"
      printf 'GETIPLAYER_PORT=%s\n' "$port"
      if [[ -n "$base_url" ]]; then
        printf 'GETIPLAYER_BASE_URL=%s\n' "$base_url"
      else
        printf '# GETIPLAYER_BASE_URL=https://get-iplayer.example.com/\n'
      fi
    } >"$env_file"
  )
  chmod 600 "$env_file"
}

get_iplayer_perl_modules_ok() {
  local perl_bin="${1:-perl}"
  [[ -x "$perl_bin" || -n "$(command -v "$perl_bin" 2>/dev/null)" ]] || return 1
  "$perl_bin" -MLWP::UserAgent -MLWP::Protocol::https -MXML::LibXML -MCGI -MMojolicious -e '1;' >/dev/null 2>&1
}

write_get_iplayer_wrappers() {
  cat >/usr/local/bin/get-iplayer <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
exec perl /opt/get-iplayer/app/get_iplayer "$@"
EOS
  chmod 755 /usr/local/bin/get-iplayer

  cat >/usr/local/bin/get-iplayer-web <<'EOS'
#!/usr/bin/env bash
set -euo pipefail

host="${GETIPLAYER_HOST:-127.0.0.1}"
port="${GETIPLAYER_PORT:-18051}"
if [[ ! "$port" =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then
  printf 'get-iplayer-web: invalid GETIPLAYER_PORT: %s\n' "$port" >&2
  exit 1
fi
args=(
  --listen "$host"
  --port "$port"
  --getiplayer /opt/get-iplayer/app/get_iplayer
  --ffmpeg ffmpeg
)
if [[ -n "${GETIPLAYER_BASE_URL:-}" ]]; then
  args+=(--baseurl "$GETIPLAYER_BASE_URL")
fi
exec perl /opt/get-iplayer/app/get_iplayer.cgi "${args[@]}" "$@"
EOS
  chmod 755 /usr/local/bin/get-iplayer-web
}

msg_info "Installing Dependencies"
$STD apt install -y \
  atomicparsley \
  ca-certificates \
  curl \
  ffmpeg \
  jq \
  libcgi-pm-perl \
  libio-socket-ssl-perl \
  liblwp-protocol-https-perl \
  libmojolicious-perl \
  libnet-ssleay-perl \
  libwww-perl \
  libxml-libxml-perl \
  perl \
  tar
msg_ok "Installed Dependencies"

msg_info "Verifying Perl CPAN module closure"
if ! get_iplayer_perl_modules_ok perl; then
  msg_error "Required Perl modules (LWP::Protocol::https, XML::LibXML, CGI, Mojolicious) failed to load."
  exit 1
fi
msg_ok "Verified Perl CPAN modules"

msg_info "Fetching Get_iPlayer from GitHub"
if [[ "$GETIPLAYER_VERSION" == "latest" ]]; then
  release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${GETIPLAYER_REPO}/releases/latest")"
  release_tag="$(jq -r '.tag_name // empty' <<<"$release_json")"
  GETIPLAYER_VERSION="${release_tag#v}"
  tarball_url="$(jq -r '.tarball_url // empty' <<<"$release_json")"
else
  tarball_url="https://github.com/${GETIPLAYER_REPO}/archive/refs/tags/v${GETIPLAYER_VERSION}.tar.gz"
fi
if [[ -z "$GETIPLAYER_VERSION" || -z "$tarball_url" ]]; then
  msg_error "Failed to resolve Get_iPlayer release metadata from GitHub."
  exit 1
fi

build_work="$(mktemp -d)"
archive="${build_work}/get-iplayer.tar.gz"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
  rm -rf "$build_work"
  msg_error "Failed to download Get_iPlayer ${GETIPLAYER_VERSION} archive."
  exit 1
fi
rm -rf "$GETIPLAYER_APP_DIR"
mkdir -p "$GETIPLAYER_APP_DIR"
tar -xzf "$archive" -C "$GETIPLAYER_APP_DIR" --strip-components=1
rm -rf "$build_work"
if [[ ! -f "${GETIPLAYER_APP_DIR}/get_iplayer" || ! -f "${GETIPLAYER_APP_DIR}/get_iplayer.cgi" ]]; then
  msg_error "Get_iPlayer archive is missing get_iplayer or get_iplayer.cgi."
  exit 1
fi
chmod 755 "${GETIPLAYER_APP_DIR}/get_iplayer" "${GETIPLAYER_APP_DIR}/get_iplayer.cgi"
chmod -R a+rX "$GETIPLAYER_APP_DIR"
write_get_iplayer_wrappers
printf '%s\n' "$GETIPLAYER_VERSION" >"$GETIPLAYER_VERSION_FILE"
msg_ok "Installed Get_iPlayer ${GETIPLAYER_VERSION}"

msg_info "Creating Get_iPlayer state and recordings directories"
mkdir -p "$GETIPLAYER_VAR_DIR" "$GETIPLAYER_RECORDINGS_DIR"
chmod 700 "$GETIPLAYER_VAR_DIR" "$GETIPLAYER_RECORDINGS_DIR"
msg_ok "Created state directories"

msg_info "Seeding Get_iPlayer service environment"
if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
  msg_info "Existing ${GETIPLAYER_ENV_FILE} preserved; operator bind/base-URL settings not overwritten"
else
  get_iplayer_seed_env "$GETIPLAYER_ENV_FILE" "$GETIPLAYER_HOST" "$GETIPLAYER_PORT" "$GETIPLAYER_BASE_URL"
  msg_ok "Seeded ${GETIPLAYER_ENV_FILE} (mode 0600)"
fi
get_iplayer_seed_env "$GETIPLAYER_ENV_FILE" "$GETIPLAYER_HOST" "$GETIPLAYER_PORT" "$GETIPLAYER_BASE_URL"
chmod 600 "$GETIPLAYER_ENV_FILE"

get_iplayer_version_probe="$(get-iplayer -V 2>&1 || true)"
if [[ "$get_iplayer_version_probe" != *"get_iplayer"* ]]; then
  msg_error "Get_iPlayer CLI version probe failed: ${get_iplayer_version_probe:-no output}"
  exit 1
fi
msg_info "Get_iPlayer CLI: $(printf '%s' "$get_iplayer_version_probe" | head -n 1)"
unset get_iplayer_version_probe

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/get-iplayer.service
[Unit]
Description=Get_iPlayer Web PVR Manager
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${GETIPLAYER_ENV_FILE}
Environment=HOME=${GETIPLAYER_VAR_DIR}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/get-iplayer-web
WorkingDirectory=${GETIPLAYER_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q get-iplayer
systemctl restart get-iplayer
msg_ok "Created Service"

msg_info "Waiting for Get_iPlayer Web PVR Manager probe"
if ! get_iplayer_wait_for_health; then
  msg_error "Get_iPlayer did not pass the Web PVR Manager probe within 120 seconds on $(get_iplayer_env_host):$(get_iplayer_env_port). Check: journalctl -u get-iplayer"
  exit 1
fi
msg_ok "Get_iPlayer Web PVR Manager probe passed"

case "$(get_iplayer_env_host)" in
127.* | localhost)
  msg_info "Note: Get_iPlayer Web PVR Manager binds loopback ($(get_iplayer_env_host):$(get_iplayer_env_port)) in plain HTTP. Upstream warns it has no authentication and can start downloads and stream recordings. Front it with an authenticated TLS reverse proxy before any wider access."
  ;;
*)
  msg_info "Warning: Get_iPlayer Web PVR Manager binds $(get_iplayer_env_host):$(get_iplayer_env_port) in plain HTTP with no authentication. Do not expose it raw to the internet; front it with an authenticated TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ -n "$(get_iplayer_env_value GETIPLAYER_BASE_URL)" ]]; then
  msg_info "Note: GETIPLAYER_BASE_URL is set, so the launcher passes it to get_iplayer.cgi as --baseurl."
else
  msg_info "Note: GETIPLAYER_BASE_URL is unset for direct local use. Behind an HTTPS reverse proxy set GETIPLAYER_BASE_URL=https://your-proxy-host/ in ${GETIPLAYER_ENV_FILE} and restart: systemctl restart get-iplayer."
fi
msg_info "Note: get-iplayer --pvr runs the saved queue once; schedule with cron/systemd timer using HOME=${GETIPLAYER_VAR_DIR}. Recordings go to ${GETIPLAYER_RECORDINGS_DIR} when set in Web PVR defaults. Downloads outside the UK are normally geo-blocked by the BBC. Licensed GPL-3.0-or-later."

motd_ssh
customize
cleanup_lxc

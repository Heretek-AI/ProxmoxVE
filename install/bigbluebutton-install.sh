#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bigbluebutton/docker

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# BigBlueButton settings. All values can be preset for unattended installs.
#   BIGBLUEBUTTON_VERSION        Tap package version (default:
#                                4.0.3.20261121141321-git94534da, the
#                                version pinned by homebrew-tap
#                                pkg/packages.json and Formula/bigbluebutton.rb;
#                                keep in step with the tap package)
#   BIGBLUEBUTTON_HOST           Bind address written to the env file as
#                                BIGBLUEBUTTON_HOST (default:
#                                var_bigbluebutton_host from the ct script,
#                                else 127.0.0.1, the tap formula service bind)
#   BIGBLUEBUTTON_PORT           Host port for the nginx mapping (default:
#                                var_bigbluebutton_port from the ct script,
#                                else 18112, the tap registry port; upstream
#                                documented external-reverse-proxy port 48087
#                                stays loopback-mapped too)
#   BIGBLUEBUTTON_DOMAIN         Upstream DOMAIN seeded into the env file
#                                (default: var_bigbluebutton_domain from the
#                                ct script, else localhost; set a public
#                                classroom domain such as bbb.example.com for
#                                real use, with matching DNS)
#   BIGBLUEBUTTON_EXTERNAL_IPV4  Upstream EXTERNAL_IPv4 seeded into the env file
#                                (default: var_bigbluebutton_external_ipv4 from
#                                the ct script, else 127.0.0.1; public
#                                classrooms require the host's public IPv4
#                                because upstream does not support NAT)
#   TAP_ARCH                     Tap package arch (default: linux-x86_64, the
#                                only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE             Tap release base override (default: the
#                                per-package bigbluebutton-latest release)
# The tap package is a text-keg wrapper around the community-maintained
# bigbluebutton/docker stack (pinned commit 94534da, branch bbb-4.0.3): it
# stages the upstream compose template, sample.env, conf/mod/repo assets,
# scripts/generate-compose and a self-locating launcher, with no binaries or
# container images. Docker Engine >= 23 with the Compose v2 plugin is
# provisioned in this container via the core setup_docker helper; the launcher
# seeds the env file on first run, renders the compose YAML (adding the tap
# 127.0.0.1:18112:48087 nginx mapping) and runs docker compose. The installer
# seeds the stable mode-0600 env file /opt/bigbluebutton/bigbluebutton.env
# once with generated SHARED_SECRET, RAILS_SECRET, POSTGRESQL_SECRET,
# LIVEKIT_SECRET, TURN_SECRET and PAGE_TOKEN_SECRET values, preserves it
# across reinstalls/updates, symlinks it as the runtime .env, and disables the
# automatic HTTPS proxy and coturn for the loopback seed; public classrooms
# enable them in the env file after setting DOMAIN/EXTERNAL_IPv4.
BIGBLUEBUTTON_VERSION="${BIGBLUEBUTTON_VERSION:-4.0.3.20261121141321-git94534da}"
BIGBLUEBUTTON_HOST="${BIGBLUEBUTTON_HOST:-${var_bigbluebutton_host:-127.0.0.1}}"
BIGBLUEBUTTON_PORT="${BIGBLUEBUTTON_PORT:-${var_bigbluebutton_port:-18112}}"
BIGBLUEBUTTON_DOMAIN="${BIGBLUEBUTTON_DOMAIN:-${var_bigbluebutton_domain:-localhost}}"
BIGBLUEBUTTON_EXTERNAL_IPV4="${BIGBLUEBUTTON_EXTERNAL_IPV4:-${var_bigbluebutton_external_ipv4:-127.0.0.1}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
BIGBLUEBUTTON_DIR="/opt/bigbluebutton"
BIGBLUEBUTTON_VAR_DIR="/opt/bigbluebutton/var/bigbluebutton"
BIGBLUEBUTTON_ENV_FILE="/opt/bigbluebutton/bigbluebutton.env"
BIGBLUEBUTTON_COMPOSE_FILE="/opt/bigbluebutton/var/bigbluebutton/docker-compose.yml"
BIGBLUEBUTTON_SAMPLE_ENV="/opt/bigbluebutton/current/share/bigbluebutton/upstream/sample.env"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each octet
# in range. Anything else (host names, paths, whitespace, IPv6 literals) never
# reaches the env file or the rendered compose mapping.
bigbluebutton_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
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

bigbluebutton_port_valid() {
  local port="$1"
  case "$port" in
  '' | *[!0-9]*)
    return 1
    ;;
  *)
    # All-digit port passes; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  return 0
}

# DNS label validation for the upstream DOMAIN value (localhost or a
# multi-label hostname; no scheme, path, whitespace or underscore).
bigbluebutton_domain_valid() {
  local domain="$1"
  [[ -n "$domain" && ${#domain} -le 253 ]] || return 1
  [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

bigbluebutton_ipv4_valid() {
  local ip="$1" o1 o2 o3 o4 octet
  if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

bigbluebutton_version_valid() {
  local version="$1"
  if [[ "$version" == "latest" || "$version" == *".."* ]]; then
    return 1
  fi
  [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

# Env file helpers: replace an existing KEY= line in place or append the key.
# Callers run this under umask 077 and chmod 600 the destination, so generated
# secrets are never world-readable; values are never printed to the terminal.
bigbluebutton_set_env_line() {
  local file="$1" key="$2" value="$3"
  if grep -q "^${key}=" "$file"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$file"
  else
    printf '%s=%s\n' "$key" "$value" >>"$file"
  fi
}

bigbluebutton_seed_env() {
  local sample="$1" dest="$2" domain="$3" ipv4="$4" host="$5" port="$6" var_dir="$7"
  local shared rails pg livekit turn page tmp
  if [[ ! -r "$sample" ]]; then
    printf 'bigbluebutton: packaged sample.env not readable at %s\n' "$sample" >&2
    return 1
  fi
  shared="$(openssl rand -hex 20)"
  rails="$(openssl rand -hex 64)"
  pg="$(openssl rand -hex 20)"
  livekit="$(openssl rand -hex 20)"
  turn="$(openssl rand -hex 16)"
  page="$(openssl rand -hex 20)"
  tmp="${dest}.seed.$$"
  (
    umask 077
    trap 'rm -f -- "$tmp"' EXIT
    cp -- "$sample" "$tmp" || exit 1
    bigbluebutton_set_env_line "$tmp" SHARED_SECRET "$shared" || exit 1
    bigbluebutton_set_env_line "$tmp" RAILS_SECRET "$rails" || exit 1
    bigbluebutton_set_env_line "$tmp" POSTGRESQL_SECRET "$pg" || exit 1
    bigbluebutton_set_env_line "$tmp" LIVEKIT_SECRET "$livekit" || exit 1
    bigbluebutton_set_env_line "$tmp" TURN_SECRET "$turn" || exit 1
    bigbluebutton_set_env_line "$tmp" PAGE_TOKEN_SECRET "$page" || exit 1
    bigbluebutton_set_env_line "$tmp" DOMAIN "$domain" || exit 1
    bigbluebutton_set_env_line "$tmp" EXTERNAL_IPv4 "$ipv4" || exit 1
    bigbluebutton_set_env_line "$tmp" EXTERNAL_IPv6 "" || exit 1
    bigbluebutton_set_env_line "$tmp" ENABLE_HTTPS_PROXY false || exit 1
    bigbluebutton_set_env_line "$tmp" ENABLE_COTURN false || exit 1
    bigbluebutton_set_env_line "$tmp" BIGBLUEBUTTON_HOST "$host" || exit 1
    bigbluebutton_set_env_line "$tmp" BIGBLUEBUTTON_PORT "$port" || exit 1
    bigbluebutton_set_env_line "$tmp" BIGBLUEBUTTON_VAR "$var_dir" || exit 1
    mv -f -- "$tmp" "$dest" || exit 1
    chmod 600 "$dest"
  )
}

bigbluebutton_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$BIGBLUEBUTTON_ENV_FILE" 2>/dev/null | tail -n 1
}

bigbluebutton_config_host() {
  local host=""
  if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    host="$(bigbluebutton_env_value BIGBLUEBUTTON_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*)
    host="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

bigbluebutton_config_port() {
  local port=""
  if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    port="$(bigbluebutton_env_value BIGBLUEBUTTON_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18112"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18112"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are probed
# over loopback; a specific LAN bind is probed at that address.
bigbluebutton_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# Bounded HTTP probe of the BigBlueButton API through the tap nginx mapping.
# /bigbluebutton/api is the path upstream's own bbb-web healthcheck probes;
# nginx returns 502/504 while the backend container is down. The scheme comes
# from a validated knob (default http, the plain-HTTP nginx mapping) to keep
# clear-text schemes out of literal URLs (Sonar shell:S5332).
bigbluebutton_wait_for_health() {
  local probe_host port probe_scheme deadline probe_url code
  probe_host="$(bigbluebutton_probe_host "$(bigbluebutton_config_host)")"
  port="$(bigbluebutton_config_port)"
  probe_scheme="${BIGBLUEBUTTON_PROBE_SCHEME:-http}"
  case "$probe_scheme" in
  http | https) ;;
  *)
    msg_error "Invalid BIGBLUEBUTTON_PROBE_SCHEME: ${probe_scheme} (expected http or https)"
    return 1
    ;;
  esac
  probe_url="${probe_scheme}://${probe_host}:${port}/bigbluebutton/api"
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    code="$(curl -sS --proto "${probe_scheme}" --proto-redir "${probe_scheme}" --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
    case "$code" in
    200 | 204 | 301 | 302 | 307 | 308)
      return 0
      ;;
    *)
      ;;
    esac
    sleep 5
  done
  return 1
}

if ! bigbluebutton_version_valid "$BIGBLUEBUTTON_VERSION"; then
  msg_error "Invalid BIGBLUEBUTTON_VERSION value: ${BIGBLUEBUTTON_VERSION} (expected an exact version such as 4.0.3.20261121141321-git94534da)"
  exit 1
fi
if ! bigbluebutton_port_valid "$BIGBLUEBUTTON_PORT"; then
  msg_error "Invalid BIGBLUEBUTTON_PORT value: ${BIGBLUEBUTTON_PORT} (expected 1-65535)"
  exit 1
fi
if ! bigbluebutton_host_valid "$BIGBLUEBUTTON_HOST"; then
  msg_error "Invalid BIGBLUEBUTTON_HOST value: ${BIGBLUEBUTTON_HOST} (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! bigbluebutton_domain_valid "$BIGBLUEBUTTON_DOMAIN"; then
  msg_error "Invalid BIGBLUEBUTTON_DOMAIN value: ${BIGBLUEBUTTON_DOMAIN} (expected a hostname such as bbb.example.com or localhost)"
  exit 1
fi
if ! bigbluebutton_ipv4_valid "$BIGBLUEBUTTON_EXTERNAL_IPV4"; then
  msg_error "Invalid BIGBLUEBUTTON_EXTERNAL_IPV4 value: ${BIGBLUEBUTTON_EXTERNAL_IPV4} (expected a dotted-quad IPv4 address)"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; ${APP} needs Docker Engine with the Compose v2 plugin"
  exit 1
fi
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  msg_error "Docker Engine or the Compose v2 plugin is unavailable after setup"
  exit 1
fi
msg_ok "Installed Docker"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (bigbluebutton-latest / bigbluebutton-<version>, never the repository-wide
# latest), so point tap-pkg at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value. Until the bigbluebutton
# standalone artifact is published this fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/bigbluebutton-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing BigBlueButton from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest" resolution
# reads a manifest with a top-level packages/artifacts array, but the
# per-package tap release ships a releases-shaped manifest, so resolving
# "latest" finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install bigbluebutton "$BIGBLUEBUTTON_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of bigbluebutton failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=bigbluebutton); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/bigbluebutton/current/bin/bigbluebutton ]]; then
  msg_error "Tap package activated but /opt/bigbluebutton/current/bin/bigbluebutton is missing or not executable."
  exit 1
fi
ln -sf /opt/bigbluebutton/current/bin/bigbluebutton /usr/local/bin/bigbluebutton
msg_ok "Installed BigBlueButton from the tap ($(bigbluebutton --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding BigBlueButton service environment and runtime tree"
mkdir -p "$BIGBLUEBUTTON_VAR_DIR"
if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
  # Never regenerate secrets over an existing env file: a new SHARED_SECRET
  # breaks API clients/Greenlight, a new POSTGRESQL_SECRET no longer matches
  # the persisted PostgreSQL data directory, and a new RAILS_SECRET signs
  # Greenlight users out. Preserve the operator-edited file across reinstall.
  msg_info "Existing ${BIGBLUEBUTTON_ENV_FILE} preserved; secrets not regenerated"
else
  if ! bigbluebutton_seed_env "$BIGBLUEBUTTON_SAMPLE_ENV" "$BIGBLUEBUTTON_ENV_FILE" \
    "$BIGBLUEBUTTON_DOMAIN" "$BIGBLUEBUTTON_EXTERNAL_IPV4" "$BIGBLUEBUTTON_HOST" "$BIGBLUEBUTTON_PORT" "$BIGBLUEBUTTON_VAR_DIR"; then
    msg_error "Could not seed ${BIGBLUEBUTTON_ENV_FILE} from ${BIGBLUEBUTTON_SAMPLE_ENV}; reinstall ${APP} or check the tap package."
    exit 1
  fi
  msg_ok "Generated BigBlueButton secrets into ${BIGBLUEBUTTON_ENV_FILE} (mode 0600, never printed)"
fi
chmod 600 "$BIGBLUEBUTTON_ENV_FILE"
ln -sfn "$BIGBLUEBUTTON_ENV_FILE" "${BIGBLUEBUTTON_VAR_DIR}/.env" || {
  msg_error "Could not link ${BIGBLUEBUTTON_VAR_DIR}/.env to ${BIGBLUEBUTTON_ENV_FILE}"
  exit 1
}

msg_info "Rendering BigBlueButton Compose stack"
if ! BIGBLUEBUTTON_VAR="$BIGBLUEBUTTON_VAR_DIR" \
  BIGBLUEBUTTON_HOST="$BIGBLUEBUTTON_HOST" \
  BIGBLUEBUTTON_PORT="$BIGBLUEBUTTON_PORT" \
  /usr/local/bin/bigbluebutton render >/dev/null; then
  msg_error "Failed to render the BigBlueButton Compose stack; check ${BIGBLUEBUTTON_ENV_FILE} and retry."
  exit 1
fi
msg_ok "Rendered ${BIGBLUEBUTTON_COMPOSE_FILE}"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/bigbluebutton.service
[Unit]
Description=BigBlueButton Docker Compose stack (bigbluebutton/docker)
After=network-online.target docker.service
Wants=network-online.target docker.service

[Service]
Type=simple
EnvironmentFile=${BIGBLUEBUTTON_ENV_FILE}
Environment=BIGBLUEBUTTON_VAR=${BIGBLUEBUTTON_VAR_DIR}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/bigbluebutton up --foreground
WorkingDirectory=${BIGBLUEBUTTON_VAR_DIR}
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q bigbluebutton
systemctl restart bigbluebutton
msg_ok "Created Service"

msg_info "Waiting for BigBlueButton health probe"
if ! bigbluebutton_wait_for_health; then
  msg_error "BigBlueButton did not pass the /bigbluebutton/api probe within 600 seconds on $(bigbluebutton_config_host):$(bigbluebutton_config_port). Check: journalctl -u bigbluebutton and docker compose -f ${BIGBLUEBUTTON_COMPOSE_FILE} ps"
  exit 1
fi
msg_ok "BigBlueButton health probe passed"

case "$(bigbluebutton_config_host)" in
127.* | localhost)
  msg_info "Note: BigBlueButton binds loopback ($(bigbluebutton_config_host):$(bigbluebutton_config_port)) in plain HTTP. For LAN or public use set BIGBLUEBUTTON_HOST/BIGBLUEBUTTON_PORT in ${BIGBLUEBUTTON_ENV_FILE}, put a TLS reverse proxy in front, and restart: systemctl restart bigbluebutton."
  ;;
*)
  msg_info "Warning: BigBlueButton binds $(bigbluebutton_config_host):$(bigbluebutton_config_port) in plain HTTP (the Compose nginx mapping has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
if [[ "$BIGBLUEBUTTON_DOMAIN" == "localhost" || "$BIGBLUEBUTTON_EXTERNAL_IPV4" == "127.0.0.1" ]]; then
  msg_info "Note: DOMAIN=localhost and EXTERNAL_IPv4=127.0.0.1 were seeded for the loopback default. Upstream does not support NAT and needs public networking for real meetings; for a public classroom set DOMAIN, EXTERNAL_IPv4, ENABLE_HTTPS_PROXY=true, ENABLE_COTURN=true, open 80/443 and the LiveKit/coturn media UDP ports in ${BIGBLUEBUTTON_ENV_FILE}, and restart: systemctl restart bigbluebutton. Preset var_bigbluebutton_domain and var_bigbluebutton_external_ipv4 before creating the container to seed them now."
fi
msg_info "Note: Docker Engine (Compose v2) pulls the upstream bigbluebutton/docker images (alangecker/bbb-docker-*, redis, postgres, Greenlight, collabora, coturn and caddy) and uses host networking; first start can take several minutes while images pull and services initialize. The fresh env file disables the automatic HTTPS proxy and coturn; the launcher rendered extra nginx mappings for upstream 48087/48081/48082 and the tap port."
msg_info "Note: No default Greenlight admin account is seeded. Create one after the stack is healthy with: docker compose -f ${BIGBLUEBUTTON_COMPOSE_FILE} exec greenlight bundle exec rake admin:create"
msg_info "Note: Updates via /usr/bin/update use tap_pkg_update with the exact pinned version 4.0.3.20261121141321-git94534da (the per-package bigbluebutton-latest manifest is releases-shaped, so latest resolution fails closed) and preserve ${BIGBLUEBUTTON_ENV_FILE} plus ${BIGBLUEBUTTON_VAR_DIR}."

motd_ssh
customize
cleanup_lxc

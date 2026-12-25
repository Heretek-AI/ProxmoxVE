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
#   BIGBLUEBUTTON_VERSION        Commit SHA, branch, or "latest" on
#                                bigbluebutton/docker (default:
#                                var_bigbluebutton_version from the ct
#                                script, else latest on branch bbb-4.0.3)
#   BIGBLUEBUTTON_HOST           Bind address written to the env file as
#                                BIGBLUEBUTTON_HOST (default:
#                                var_bigbluebutton_host from the ct script,
#                                else 127.0.0.1)
#   BIGBLUEBUTTON_PORT           Host port for the nginx mapping (default:
#                                var_bigbluebutton_port from the ct script,
#                                else 18112; upstream documented
#                                external-reverse-proxy port 48087 stays
#                                loopback-mapped too)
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
# Installs the community-maintained bigbluebutton/docker stack directly from
# GitHub (branch bbb-4.0.3). Docker Engine >= 23 with the Compose v2 plugin is
# provisioned via setup_docker; the launcher seeds the stable mode-0600 env
# file /opt/bigbluebutton/bigbluebutton.env once with generated secrets
# (preserving it across reinstalls and updates), renders docker-compose.yml
# with the 127.0.0.1:18112:48087 nginx mapping, and runs docker compose under
# systemd. Automatic HTTPS proxy and coturn are disabled in the fresh loopback
# seed; public classrooms enable them after setting DOMAIN/EXTERNAL_IPv4.
BIGBLUEBUTTON_VERSION="${BIGBLUEBUTTON_VERSION:-${var_bigbluebutton_version:-latest}}"
BIGBLUEBUTTON_HOST="${BIGBLUEBUTTON_HOST:-${var_bigbluebutton_host:-127.0.0.1}}"
BIGBLUEBUTTON_PORT="${BIGBLUEBUTTON_PORT:-${var_bigbluebutton_port:-18112}}"
BIGBLUEBUTTON_DOMAIN="${BIGBLUEBUTTON_DOMAIN:-${var_bigbluebutton_domain:-localhost}}"
BIGBLUEBUTTON_EXTERNAL_IPV4="${BIGBLUEBUTTON_EXTERNAL_IPV4:-${var_bigbluebutton_external_ipv4:-127.0.0.1}}"
BIGBLUEBUTTON_BRANCH="bbb-4.0.3"
BIGBLUEBUTTON_FALLBACK_COMMIT="94534da7abf67bd47835d21e154e45ad56be60a8"
BIGBLUEBUTTON_FALLBACK_SHA256="ca9a737cab42ce810deb9bfe594322eca9fc0e8330aa6870924010609e2cd0b5"
BIGBLUEBUTTON_DIR="/opt/bigbluebutton"
BIGBLUEBUTTON_UPSTREAM_DIR="/opt/bigbluebutton/upstream"
BIGBLUEBUTTON_VAR_DIR="/opt/bigbluebutton/var/bigbluebutton"
BIGBLUEBUTTON_ENV_FILE="/opt/bigbluebutton/bigbluebutton.env"
BIGBLUEBUTTON_COMPOSE_FILE="/opt/bigbluebutton/var/bigbluebutton/docker-compose.yml"
BIGBLUEBUTTON_SAMPLE_ENV="/opt/bigbluebutton/upstream/sample.env"
BIGBLUEBUTTON_VERSION_FILE="/opt/bigbluebutton/.version"

# HTTPS-only curl options shared by every external download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each octet
# in range. Anything else never reaches the env file or rendered compose.
bigbluebutton_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *) ;;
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
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  return 0
}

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
  if [[ -z "$version" || "$version" == *".."* ]]; then
    return 1
  fi
  [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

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
    printf 'bigbluebutton: upstream sample.env not readable at %s\n' "$sample" >&2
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
  *) ;;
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
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18112"
  fi
  printf '%s\n' "$port"
}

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
    *) ;;
    esac
    sleep 5
  done
  return 1
}

if ! bigbluebutton_version_valid "$BIGBLUEBUTTON_VERSION"; then
  msg_error "Invalid BIGBLUEBUTTON_VERSION value: ${BIGBLUEBUTTON_VERSION}"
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
  gawk \
  jq \
  openssl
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

msg_info "Downloading BigBlueButton Docker stack from bigbluebutton/docker"
bbb_ref="$BIGBLUEBUTTON_VERSION"
if [[ "$BIGBLUEBUTTON_VERSION" == "latest" ]]; then
  bbb_branch_ref="$BIGBLUEBUTTON_BRANCH"
else
  bbb_branch_ref="$BIGBLUEBUTTON_VERSION"
fi
if [[ ! "$bbb_ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
  bbb_ref="$(curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/bigbluebutton/docker/commits/${bbb_branch_ref}" | jq -r '.sha // empty' || true)"
  if [[ -z "$bbb_ref" ]]; then
    if [[ "$BIGBLUEBUTTON_VERSION" == "latest" ]]; then
      bbb_ref="$BIGBLUEBUTTON_FALLBACK_COMMIT"
    else
      msg_error "Failed to resolve bigbluebutton/docker ref ${BIGBLUEBUTTON_VERSION} to a commit."
      exit 1
    fi
  fi
fi
unset bbb_branch_ref
bbb_tmpdir="$(mktemp -d)"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --connect-timeout 10 --max-time 120 \
  -o "${bbb_tmpdir}/bbb.tar.gz" "https://github.com/bigbluebutton/docker/archive/${bbb_ref}.tar.gz"; then
  rm -rf "$bbb_tmpdir"
  msg_error "Failed to download bigbluebutton/docker (${bbb_ref})."
  exit 1
fi
if [[ "$bbb_ref" == "$BIGBLUEBUTTON_FALLBACK_COMMIT" ]]; then
  bbb_got_sha="$(sha256sum "${bbb_tmpdir}/bbb.tar.gz" | awk '{print $1}')"
  if [[ "$bbb_got_sha" != "$BIGBLUEBUTTON_FALLBACK_SHA256" ]]; then
    rm -rf "$bbb_tmpdir"
    msg_error "SHA256 mismatch for bigbluebutton/docker ${bbb_ref}."
    exit 1
  fi
  unset bbb_got_sha
fi
mkdir -p "${bbb_tmpdir}/extracted"
if ! tar -xzf "${bbb_tmpdir}/bbb.tar.gz" --strip-components=1 -C "${bbb_tmpdir}/extracted"; then
  rm -rf "$bbb_tmpdir"
  msg_error "Failed to extract bigbluebutton/docker archive."
  exit 1
fi
if [[ ! -f "${bbb_tmpdir}/extracted/docker-compose.tmpl.yml" || ! -f "${bbb_tmpdir}/extracted/sample.env" ]]; then
  rm -rf "$bbb_tmpdir"
  msg_error "Downloaded bigbluebutton/docker archive is missing docker-compose.tmpl.yml or sample.env."
  exit 1
fi
install -d -m 0755 "$BIGBLUEBUTTON_DIR"
rm -rf "$BIGBLUEBUTTON_UPSTREAM_DIR"
mv "${bbb_tmpdir}/extracted" "$BIGBLUEBUTTON_UPSTREAM_DIR"
rm -rf "$bbb_tmpdir"
printf '%s\n' "$bbb_ref" >"$BIGBLUEBUTTON_VERSION_FILE"
unset bbb_tmpdir
msg_ok "Downloaded BigBlueButton Docker stack (${bbb_ref:0:12})"

msg_info "Installing native BigBlueButton launcher"
cat <<'LAUNCHER' >/usr/local/bin/bigbluebutton
#!/usr/bin/env bash
set -euo pipefail

BIGBLUEBUTTON_SHARE_DIR="${BIGBLUEBUTTON_SHARE_DIR:-/opt/bigbluebutton/upstream}"
BIGBLUEBUTTON_VAR="${BIGBLUEBUTTON_VAR:-/opt/bigbluebutton/var/bigbluebutton}"
BIGBLUEBUTTON_ENV_FILE="${BIGBLUEBUTTON_ENV_FILE:-/opt/bigbluebutton/bigbluebutton.env}"
BIGBLUEBUTTON_COMPOSE_FILE="$BIGBLUEBUTTON_VAR/docker-compose.yml"
BIGBLUEBUTTON_VERSION_FILE="/opt/bigbluebutton/.version"
BIGBLUEBUTTON_HOST_DEFAULT="127.0.0.1"
BIGBLUEBUTTON_PORT_DEFAULT="18112"

bigbluebutton_usage() {
  cat <<'USAGE'
Usage: bigbluebutton [command]

  (no command) / up   start the Docker Compose stack (detached; `up --foreground` attaches)
  up --foreground     run `docker compose up --no-build` in the foreground (systemd)
  down                stop and remove the stack containers (data/.env are kept)
  ps | status         show stack containers
  logs [service...]   show logs (docker compose logs arguments)
  render              seed config if needed and render docker-compose.yml; print its path
  config              render, then print `docker compose config`
  version | --version print installed upstream commit
  help | --help       print this help
USAGE
}

bigbluebutton_env_get() {
  local file="$1" key="$2"
  [[ -r "$file" ]] || return 0
  sed -n "s/^${key}=//p" "$file" 2>/dev/null | tail -n 1
}

bigbluebutton_is_true() {
  case "${1:-}" in
  true | TRUE | True | 1 | yes | YES | Yes | on | ON | On) return 0 ;;
  *) return 1 ;;
  esac
}

bigbluebutton_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost) return 0 ;;
  *) ;;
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
  '' | *[!0-9]*) return 1 ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  return 0
}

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

bigbluebutton_random_hex() {
  local bytes="$1"
  od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
}

bigbluebutton_set_env_line() {
  local file="$1" key="$2" value="$3"
  if grep -q "^${key}=" "$file"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$file"
  else
    printf '%s=%s\n' "$key" "$value" >>"$file"
  fi
}

bigbluebutton_load_host_port() {
  local env_host env_port
  env_host="$(bigbluebutton_env_get "$BIGBLUEBUTTON_ENV_FILE" BIGBLUEBUTTON_HOST || true)"
  env_port="$(bigbluebutton_env_get "$BIGBLUEBUTTON_ENV_FILE" BIGBLUEBUTTON_PORT || true)"
  BIGBLUEBUTTON_HOST="${BIGBLUEBUTTON_HOST:-${env_host:-$BIGBLUEBUTTON_HOST_DEFAULT}}"
  BIGBLUEBUTTON_PORT="${BIGBLUEBUTTON_PORT:-${env_port:-$BIGBLUEBUTTON_PORT_DEFAULT}}"
}

bigbluebutton_seed_env() {
  local sample="$1" dest="$2" domain="$3" ipv4="$4" host="$5" port="$6"
  local shared rails pg livekit turn page tmp
  shared="$(bigbluebutton_random_hex 20)"
  rails="$(bigbluebutton_random_hex 64)"
  pg="$(bigbluebutton_random_hex 20)"
  livekit="$(bigbluebutton_random_hex 20)"
  turn="$(bigbluebutton_random_hex 16)"
  page="$(bigbluebutton_random_hex 20)"
  tmp="$dest.seed.$$"
  (
    umask 077
    trap 'rm -f -- "$tmp"' EXIT
    cp -- "$sample" "$tmp"
    bigbluebutton_set_env_line "$tmp" SHARED_SECRET "$shared"
    bigbluebutton_set_env_line "$tmp" RAILS_SECRET "$rails"
    bigbluebutton_set_env_line "$tmp" POSTGRESQL_SECRET "$pg"
    bigbluebutton_set_env_line "$tmp" LIVEKIT_SECRET "$livekit"
    bigbluebutton_set_env_line "$tmp" TURN_SECRET "$turn"
    bigbluebutton_set_env_line "$tmp" PAGE_TOKEN_SECRET "$page"
    bigbluebutton_set_env_line "$tmp" DOMAIN "$domain"
    bigbluebutton_set_env_line "$tmp" EXTERNAL_IPv4 "$ipv4"
    bigbluebutton_set_env_line "$tmp" ENABLE_HTTPS_PROXY false
    bigbluebutton_set_env_line "$tmp" ENABLE_COTURN false
    bigbluebutton_set_env_line "$tmp" BIGBLUEBUTTON_HOST "$host"
    bigbluebutton_set_env_line "$tmp" BIGBLUEBUTTON_PORT "$port"
    mv -f -- "$tmp" "$dest"
    chmod 600 "$dest"
  )
}

bigbluebutton_install_tree() {
  local src="$1" dest="$2" path rel
  [[ -d "$src" ]] || return 0
  mkdir -p "$dest"
  while IFS= read -r -d '' path; do
    rel="${path#"$src"/}"
    if [[ -d "$path" ]]; then
      mkdir -p "$dest/$rel"
    else
      mkdir -p "$(dirname -- "$dest/$rel")"
      if [[ ! -e "$dest/$rel" ]]; then
        cp -a -- "$path" "$dest/$rel"
      fi
    fi
  done < <(find "$src" -mindepth 1 -print0)
}

bigbluebutton_prepare_runtime() {
  local share="$BIGBLUEBUTTON_SHARE_DIR" var="$BIGBLUEBUTTON_VAR"
  if ! bigbluebutton_host_valid "$BIGBLUEBUTTON_HOST"; then
    printf 'bigbluebutton: invalid BIGBLUEBUTTON_HOST: %s\n' "$BIGBLUEBUTTON_HOST" >&2
    return 1
  fi
  if ! bigbluebutton_port_valid "$BIGBLUEBUTTON_PORT"; then
    printf 'bigbluebutton: invalid BIGBLUEBUTTON_PORT: %s\n' "$BIGBLUEBUTTON_PORT" >&2
    return 1
  fi
  if [[ -z "$var" ]]; then
    printf 'bigbluebutton: BIGBLUEBUTTON_VAR must not be empty\n' >&2
    return 1
  fi
  if [[ ! -f "$share/docker-compose.tmpl.yml" || ! -f "$share/sample.env" ]]; then
    printf 'bigbluebutton: upstream assets missing under %s\n' "$share" >&2
    return 1
  fi
  local domain="" ipv4=""
  if [[ ! -e "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    domain="${BIGBLUEBUTTON_DOMAIN:-localhost}"
    ipv4="${BIGBLUEBUTTON_EXTERNAL_IPV4:-127.0.0.1}"
    if ! bigbluebutton_domain_valid "$domain"; then
      printf 'bigbluebutton: invalid BIGBLUEBUTTON_DOMAIN: %s\n' "$domain" >&2
      return 1
    fi
    if ! bigbluebutton_ipv4_valid "$ipv4"; then
      printf 'bigbluebutton: invalid BIGBLUEBUTTON_EXTERNAL_IPV4: %s\n' "$ipv4" >&2
      return 1
    fi
  fi
  mkdir -p "$var"
  if [[ ! -e "$BIGBLUEBUTTON_ENV_FILE" ]]; then
    bigbluebutton_seed_env "$share/sample.env" "$BIGBLUEBUTTON_ENV_FILE" \
      "$domain" "$ipv4" "$BIGBLUEBUTTON_HOST" "$BIGBLUEBUTTON_PORT"
  fi
  chmod 600 "$BIGBLUEBUTTON_ENV_FILE"
  bigbluebutton_install_tree "$share/mod" "$var/mod"
  bigbluebutton_install_tree "$share/repos" "$var/repos"
  mkdir -p "$var/conf/sip_profiles" "$var/conf/plugins" "$var/data"
  if [[ ! -e "$var/conf/bbb-html5.yml" ]]; then
    cat >"$var/conf/bbb-html5.yml" <<'HTML5CONF'
# this file equals the /etc/bigbluebutton/bbb-html5.yml file referenced in the docs
public:
  app:
    appName: BigBlueButton HTML5 Client (docker)
HTML5CONF
  fi
  if [[ ! -e "$var/conf/bbb-web.properties" ]]; then
    cat >"$var/conf/bbb-web.properties" <<'WEBCONF'
# this file equals the /etc/bigbluebutton/bbb-web.properties file referenced in the docs

#pluginManifests=[{"url": "http://<your-URL>/manifest.json"}]
WEBCONF
  fi
  if [[ ! -e "$var/conf/sip_profiles/example.xml" && -f "$share/conf/sip_profiles/example.xml" ]]; then
    cp -a -- "$share/conf/sip_profiles/example.xml" "$var/conf/sip_profiles/example.xml"
  fi
  mkdir -p "$var/.cache/go" "$var/.cache/go-build" "$var/.cache/meteor" "$var/.cache/npm"
}

bigbluebutton_render_compose() {
  local template="$BIGBLUEBUTTON_SHARE_DIR/docker-compose.tmpl.yml"
  local tags_file="$BIGBLUEBUTTON_SHARE_DIR/repos/tags"
  local generate_compose="$BIGBLUEBUTTON_SHARE_DIR/scripts/generate-compose"
  local env_file="$BIGBLUEBUTTON_ENV_FILE" output="$BIGBLUEBUTTON_COMPOSE_FILE"
  local tag_bbb tag_webhooks tag_playback tag_webrtc_sfu tag_webrtc_recorder bbb_build_tag
  local ignore_tls="false" key val tmp
  if [[ ! -f "$template" || ! -f "$tags_file" || ! -f "$generate_compose" ]]; then
    printf 'bigbluebutton: compose template or tag records missing under %s\n' "$BIGBLUEBUTTON_SHARE_DIR" >&2
    return 1
  fi
  tag_bbb="$(awk '$1 == "repos/bigbluebutton" { print $2; exit }' "$tags_file")"
  tag_webhooks="$(awk '$1 == "repos/bbb-webhooks" { print $2; exit }' "$tags_file")"
  tag_playback="$(awk '$1 == "repos/bbb-playback" { print $2; exit }' "$tags_file")"
  tag_webrtc_sfu="$(awk '$1 == "repos/bbb-webrtc-sfu" { print $2; exit }' "$tags_file")"
  tag_webrtc_recorder="$(awk '$1 == "repos/bbb-webrtc-recorder" { print $2; exit }' "$tags_file")"
  bbb_build_tag="$(sed -n 's/^BBB_BUILD_TAG=//p' "$generate_compose" | tail -n 1)"
  for val in "$tag_bbb" "$tag_webhooks" "$tag_playback" "$tag_webrtc_sfu" "$tag_webrtc_recorder" "$bbb_build_tag"; do
    if [[ -z "$val" ]]; then
      printf 'bigbluebutton: could not resolve upstream image tags from records\n' >&2
      return 1
    fi
  done
  for key in DOMAIN EXTERNAL_IPv4 LIVEKIT_SECRET; do
    val="$(bigbluebutton_env_get "$env_file" "$key" || true)"
    if [[ -z "$val" ]]; then
      printf 'bigbluebutton: %s is empty in %s; fix the env file before starting\n' "$key" "$env_file" >&2
      return 1
    fi
  done
  if [[ "$(bigbluebutton_env_get "$env_file" SHARED_SECRET || true)" == "SuperSecret" ||
    "$(bigbluebutton_env_get "$env_file" POSTGRESQL_SECRET || true)" == "SuperPostgresSecret" ||
    "$(bigbluebutton_env_get "$env_file" LIVEKIT_SECRET || true)" == "SuperLivekitSecret" ]]; then
    printf 'bigbluebutton: refusing upstream sample placeholder secrets in %s\n' "$env_file" >&2
    return 1
  fi
  for key in DEV_MODE IGNORE_TLS_CERT_ERRORS ENABLE_SIP_DIALIN ENABLE_COLLABORA ENABLE_RECORDING ENABLE_WEBHOOKS ENABLE_HTTPS_PROXY ENABLE_COTURN ENABLE_GREENLIGHT ENABLE_PROMETHEUS_EXPORTER ENABLE_PROMETHEUS_EXPORTER_OPTIMIZATION; do
    val="$(bigbluebutton_env_get "$env_file" "$key" || true)"
    if bigbluebutton_is_true "$val"; then val=true; else val=false; fi
    export "$key=$val"
  done
  if [[ "$DEV_MODE" == true || "$IGNORE_TLS_CERT_ERRORS" == true ]]; then
    ignore_tls="true"
  fi
  export TAG_BBB="$tag_bbb" TAG_WEBHOOKS="$tag_webhooks" TAG_PLAYBACK="$tag_playback"
  export TAG_WEBRTC_SFU="$tag_webrtc_sfu" TAG_WEBRTC_RECORDER="$tag_webrtc_recorder"
  export BBB_BUILD_TAG="$bbb_build_tag"
  tmp="$output.tmp.$$"
  if ! awk -v host="$BIGBLUEBUTTON_HOST" -v port="$BIGBLUEBUTTON_PORT" \
    -v ignore_tls="$ignore_tls" '
    function env_true(name,   v) {
      v = tolower(ENVIRON[name])
      return (v == "true" || v == "1" || v == "yes" || v == "on")
    }
    function active_now(   i) {
      for (i = 1; i <= depth; i++) {
        if (in_else[i] ? cond[i] : !cond[i]) return 0
      }
      return 1
    }
    BEGIN { depth = 0; port_added = 0 }
    {
      line = $0
      sub(/\{\{\/\*.*\*\/\}\}/, "", line)
      trimmed = line
      sub(/^[ \t]+/, "", trimmed)
      sub(/[ \t]+$/, "", trimmed)
      if (trimmed == "") { next }
      if (trimmed ~ /^\{\{\/\*/) { next }
      if (trimmed ~ /^\{\{[ \t]*\$ignore_tls_cert_errors[ \t]*:=/) { next }
      if (trimmed ~ /^\{\{[ \t]*if[ \t]+isTrue[ \t]+\.Env\./) {
        key = trimmed
        sub(/^\{\{[ \t]*if[ \t]+isTrue[ \t]+\.Env\./, "", key)
        sub(/[ \t]*\}\}$/, "", key)
        depth++
        cond[depth] = env_true(key)
        in_else[depth] = 0
        next
      }
      if (trimmed ~ /^\{\{[ \t]*if[ \t]+\$ignore_tls_cert_errors[ \t]*\}\}$/) {
        depth++
        cond[depth] = (tolower(ignore_tls) == "true")
        in_else[depth] = 0
        next
      }
      if (trimmed ~ /^\{\{[ \t]*else[ \t]*\}\}$/) {
        if (depth > 0) in_else[depth] = 1
        next
      }
      if (trimmed ~ /^\{\{[ \t]*end[ \t]*\}\}$/) {
        if (depth > 0) depth--
        next
      }
      if (!active_now()) { next }
      while (match(line, /\{\{[ \t]*\$ignore_tls_cert_errors[ \t]*\}\}/)) {
        line = substr(line, 1, RSTART - 1) ignore_tls substr(line, RSTART + RLENGTH)
      }
      while (match(line, /\{\{[ \t]*\.Env\.[A-Za-z0-9_]+[ \t]*\}\}/)) {
        tok = substr(line, RSTART, RLENGTH)
        key = tok
        sub(/^\{\{[ \t]*\.Env\./, "", key)
        sub(/[ \t]*\}\}$/, "", key)
        line = substr(line, 1, RSTART - 1) ENVIRON[key] substr(line, RSTART + RLENGTH)
      }
      if (line ~ /^[ \t]*- "127\.0\.0\.1:48087:48087"[ \t]*$/) {
        indent = line
        sub(/-.*$/, "", indent)
        print line
        print indent "- \"" host ":" port ":48087\""
        port_added++
        next
      }
      print line
    }
    END {
      if (port_added != 1) {
        print "bigbluebutton: expected exactly one upstream nginx 48087 port line; rendered " port_added > "/dev/stderr"
        exit 2
      }
    }
  ' "$template" >"$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  mv -f -- "$tmp" "$output"
  chmod 644 "$output"
}

bigbluebutton_require_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    printf 'bigbluebutton: docker is required on PATH (Docker Engine >= 23 with the Compose v2 plugin)\n' >&2
    return 1
  fi
  if ! docker compose version >/dev/null 2>&1; then
    printf 'bigbluebutton: docker compose v2 plugin is required\n' >&2
    return 1
  fi
}

bigbluebutton_compose() {
  (
    cd "$BIGBLUEBUTTON_VAR"
    BIGBLUEBUTTON_HOST="$BIGBLUEBUTTON_HOST" BIGBLUEBUTTON_PORT="$BIGBLUEBUTTON_PORT" \
      docker compose --env-file "$BIGBLUEBUTTON_ENV_FILE" \
      -f "$BIGBLUEBUTTON_COMPOSE_FILE" "$@"
  )
}

bigbluebutton_prepare_and_render() {
  bigbluebutton_load_host_port
  bigbluebutton_prepare_runtime
  bigbluebutton_render_compose
}

command_name="${1:-up}"
if (($# > 0)); then
  shift
fi

case "$command_name" in
-h | --help | help)
  bigbluebutton_usage
  ;;
--version | version)
  ver="$(cat "$BIGBLUEBUTTON_VERSION_FILE" 2>/dev/null || printf 'unknown')"
  printf 'bigbluebutton (upstream bigbluebutton/docker bbb-4.0.3, ref %s)\n' "$ver"
  ;;
render | generate-compose)
  bigbluebutton_prepare_and_render
  printf '%s\n' "$BIGBLUEBUTTON_COMPOSE_FILE"
  ;;
up)
  foreground=0
  while (($#)); do
    case "$1" in
    --foreground | -f) foreground=1 ;;
    --detach | -d) foreground=0 ;;
    -h | --help)
      bigbluebutton_usage
      exit 0
      ;;
    *)
      printf 'bigbluebutton: unknown up argument: %s\n' "$1" >&2
      exit 2
      ;;
    esac
    shift
  done
  bigbluebutton_load_host_port
  bigbluebutton_require_docker
  bigbluebutton_prepare_runtime
  bigbluebutton_render_compose
  if ((foreground)); then
    bigbluebutton_compose up --no-build
  else
    bigbluebutton_compose up -d --no-build
  fi
  ;;
down)
  if [[ ! -f "$BIGBLUEBUTTON_COMPOSE_FILE" ]]; then
    printf 'bigbluebutton: no rendered stack at %s; nothing to stop\n' "$BIGBLUEBUTTON_COMPOSE_FILE" >&2
    exit 0
  fi
  bigbluebutton_load_host_port
  bigbluebutton_require_docker
  bigbluebutton_compose down --remove-orphans
  ;;
ps | status)
  bigbluebutton_load_host_port
  bigbluebutton_require_docker
  bigbluebutton_compose ps "$@"
  ;;
logs)
  bigbluebutton_load_host_port
  bigbluebutton_require_docker
  bigbluebutton_compose logs "$@"
  ;;
config)
  bigbluebutton_load_host_port
  bigbluebutton_prepare_runtime
  bigbluebutton_render_compose
  bigbluebutton_require_docker
  bigbluebutton_compose config "$@"
  ;;
*)
  printf 'bigbluebutton: unknown command: %s (try --help)\n' "$command_name" >&2
  exit 2
  ;;
esac
LAUNCHER
chmod 0755 /usr/local/bin/bigbluebutton
msg_ok "Installed native BigBlueButton launcher ($(/usr/local/bin/bigbluebutton --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding BigBlueButton service environment and runtime tree"
mkdir -p "$BIGBLUEBUTTON_VAR_DIR"
if [[ -s "$BIGBLUEBUTTON_ENV_FILE" ]]; then
  msg_info "Existing ${BIGBLUEBUTTON_ENV_FILE} preserved; secrets not regenerated"
else
  if ! bigbluebutton_seed_env "$BIGBLUEBUTTON_SAMPLE_ENV" "$BIGBLUEBUTTON_ENV_FILE" \
    "$BIGBLUEBUTTON_DOMAIN" "$BIGBLUEBUTTON_EXTERNAL_IPV4" "$BIGBLUEBUTTON_HOST" "$BIGBLUEBUTTON_PORT" "$BIGBLUEBUTTON_VAR_DIR"; then
    msg_error "Could not seed ${BIGBLUEBUTTON_ENV_FILE} from ${BIGBLUEBUTTON_SAMPLE_ENV}."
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
  msg_info "Note: DOMAIN=localhost and EXTERNAL_IPv4=127.0.0.1 were seeded for the loopback default. Upstream does not support NAT and needs public networking for real meetings; for a public classroom set DOMAIN, EXTERNAL_IPv4, ENABLE_HTTPS_PROXY=true, ENABLE_COTURN=true, open 80/443 and the LiveKit/coturn media UDP ports in ${BIGBLUEBUTTON_ENV_FILE}, and restart: systemctl restart bigbluebutton."
fi
msg_info "Note: Docker Engine (Compose v2) pulls the upstream bigbluebutton/docker images and uses host networking; first start can take several minutes while images pull and services initialize."
msg_info "Note: No default Greenlight admin account is seeded. Create one after the stack is healthy with: docker compose -f ${BIGBLUEBUTTON_COMPOSE_FILE} exec greenlight bundle exec rake admin:create"
msg_info "Note: Updates via /usr/bin/update pull the latest bigbluebutton/docker bbb-4.0.3 assets natively, preserve ${BIGBLUEBUTTON_ENV_FILE} plus ${BIGBLUEBUTTON_VAR_DIR}, and roll back on probe failure."

motd_ssh
customize
cleanup_lxc

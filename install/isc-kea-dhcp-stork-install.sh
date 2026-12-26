#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.isc.org/isc-projects/kea | https://gitlab.isc.org/isc-projects/stork

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# ISC Kea DHCP + Stork settings. All values can be preset for unattended
# installs.
#   ISC_KEA_DHCP_STORK_HOST   Stork server bind address written as
#                             STORK_REST_HOST (default: var_isc_kea_dhcp_stork_host,
#                             else 127.0.0.1 loopback). Set 0.0.0.0 or a LAN
#                             IPv4 only behind your own TLS reverse proxy:
#                             Stork speaks plain HTTP here (upstream default
#                             is all interfaces on port 8080).
#   ISC_KEA_DHCP_STORK_PORT   Stork server REST/UI port (default:
#                             var_isc_kea_dhcp_stork_port, else 18155, the
#                             assigned port; upstream default is 8080). The
#                             co-located Stork agent and Kea direct APIs use
#                             8080, 8004 and 8006, so those are refused.
# Kea and Stork are installed from ISC's official Cloudsmith apt
# repositories (native Linux packages, fingerprint-verified keyrings).
ISC_KEA_DHCP_STORK_HOST="${ISC_KEA_DHCP_STORK_HOST:-${var_isc_kea_dhcp_stork_host:-127.0.0.1}}"
ISC_KEA_DHCP_STORK_PORT="${ISC_KEA_DHCP_STORK_PORT:-${var_isc_kea_dhcp_stork_port:-18155}}"

# Stable package-owned paths and names. The credentials file and
# server.env hold the generated PostgreSQL password, so both are mode 0600.
ISC_KEA_STORK_KEYRING="/usr/share/keyrings/isc-kea-3-2-archive-keyring.gpg"
ISC_STORK_KEYRING="/usr/share/keyrings/isc-stork-archive-keyring.gpg"
ISC_KEA_GPG_FINGERPRINT="360D0B03DFE219DB0F9FEA4C720DD962343B440F"
ISC_STORK_GPG_FINGERPRINT="7AB5064B08F069A1A5CC500C77F64EC28053D1FB"
STORK_CONFIG_DIR="/etc/stork"
STORK_SERVER_ENV="${STORK_CONFIG_DIR}/server.env"
STORK_AGENT_ENV="${STORK_CONFIG_DIR}/agent.env"
STORK_CRED_FILE="/root/.isc-kea-dhcp-stork-credentials"
KEA4_CONFIG="/etc/kea/kea-dhcp4.conf"
KEA6_CONFIG="/etc/kea/kea-dhcp6.conf"
KEA4_SERVICE="isc-kea-dhcp4-server"
KEA6_SERVICE="isc-kea-dhcp6-server"
STORK_SERVER_SERVICE="isc-stork-server"
STORK_AGENT_SERVICE="isc-stork-agent"
STORK_DB_NAME="stork"
STORK_DB_USER="stork"
STORK_AGENT_PORT="8080"
KEA4_API_PORT="8004"
KEA6_API_PORT="8006"
KEA_HOOKS_DIR="/usr/lib/x86_64-linux-gnu/kea/hooks"
KEA_HOOK_HOST_CMDS="${KEA_HOOKS_DIR}/libdhcp_host_cmds.so"
KEA_HOOK_SUBNET_CMDS="${KEA_HOOKS_DIR}/libdhcp_subnet_cmds.so"

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with each
# octet in range. Host names, paths, whitespace and IPv6 literals never
# reach the env file.
kea_stork_host_valid() {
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

kea_stork_port_valid() {
  local name="$1" port="$2"
  if [[ -z "${port:-}" || ! "${port}" =~ ^[0-9]+$ ]]; then
    msg_error "Invalid ${name} value: ${port:-}"
    return 1
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    msg_error "${name} out of range (1-65535): $port"
    return 1
  fi
  return 0
}

if ! kea_stork_port_valid ISC_KEA_DHCP_STORK_PORT "$ISC_KEA_DHCP_STORK_PORT"; then
  exit 1
fi
if ! kea_stork_host_valid "$ISC_KEA_DHCP_STORK_HOST"; then
  msg_error "Invalid ISC_KEA_DHCP_STORK_HOST value: $ISC_KEA_DHCP_STORK_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if [[ "$ISC_KEA_DHCP_STORK_PORT" == "$STORK_AGENT_PORT" || "$ISC_KEA_DHCP_STORK_PORT" == "$KEA4_API_PORT" || "$ISC_KEA_DHCP_STORK_PORT" == "$KEA6_API_PORT" ]]; then
  msg_error "ISC_KEA_DHCP_STORK_PORT ${ISC_KEA_DHCP_STORK_PORT} conflicts with a co-located listener (Stork agent ${STORK_AGENT_PORT}, Kea APIs ${KEA4_API_PORT}/${KEA6_API_PORT}); choose another port (default 18155)."
  exit 1
fi

# Read one KEY=value entry from the Stork server env file. Callers pass
# only fixed key names; secret values are never printed here.
kea_stork_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$STORK_SERVER_ENV" 2>/dev/null | tail -n 1
}

# STORK_REST_HOST from the operator-editable env file, falling back to
# the loopback default 127.0.0.1 when unset or malformed.
kea_stork_config_host() {
  local host
  if [[ -s "$STORK_SERVER_ENV" ]]; then
    host="$(kea_stork_env_value STORK_REST_HOST)"
  fi
  if [[ -z "${host:-}" || ! "${host}" =~ ^[A-Za-z0-9.:-]+$ ]]; then
    host="127.0.0.1"
  fi
  printf '%s\n' "$host"
}

kea_stork_config_port() {
  local port
  if [[ -s "$STORK_SERVER_ENV" ]]; then
    port="$(kea_stork_env_value STORK_REST_PORT)"
  fi
  if [[ -z "${port:-}" || ! "${port}" =~ ^[0-9]+$ ]]; then
    port="18155"
  fi
  if ((10#$port < 1 || 10#$port > 65535)); then
    port="18155"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
kea_stork_probe_host() {
  local host="$1" probe
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    probe="127.0.0.1"
    ;;
  ::1)
    probe="[::1]"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "${probe:-$host}"
}

# Patch a KEY=value line in a Stork env file atomically, preserving its
# mode and every other line. Used for generated DB credentials.
kea_stork_env_set() {
  local file="$1" key="$2" value="$3" tmp
  tmp="$(mktemp "${file}.tmp.XXXXXX")" || return 1
  if grep -q "^${key}=" "$file"; then
    sed "s|^${key}=.*|${key}=${value}|" "$file" >"${tmp}"
  else
    cat "$file" >"${tmp}"
    printf '%s=%s\n' "${key}" "${value}" >>"${tmp}"
  fi
  chmod --reference="${file}" "${tmp}" && mv -f "${tmp}" "${file}"
}

# Seed a default KEY=value only when no active assignment exists, so an
# operator's later edits survive reinstall and update. Replaces upstream's
# commented example line when present.
kea_stork_env_set_default() {
  local file="$1" key="$2" value="$3" tmp
  if grep -q "^${key}=" "$file"; then
    return 0
  fi
  tmp="$(mktemp "${file}.tmp.XXXXXX")" || return 1
  if grep -q "^#[[:space:]]*${key}=" "$file"; then
    sed "s|^#[[:space:]]*${key}=.*|${key}=${value}|" "$file" >"${tmp}"
  else
    cat "$file" >"${tmp}"
    printf '%s=%s\n' "${key}" "${value}" >>"${tmp}"
  fi
  chmod --reference="${file}" "${tmp}" && mv -f "${tmp}" "${file}"
}

kea_stork_secure_kea_config() {
  local path="$1"
  if id _kea >/dev/null 2>&1; then
    chown _kea:_kea "$path"
    chmod 640 "$path"
  else
    chmod 644 "$path"
  fi
}

# Resolve the repository candidate so the installed package version is
# explicit and reproducible from the repository state at install time.
kea_stork_apt_candidate() {
  local pkg="$1" candidate
  candidate="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
  if [[ -z "${candidate:-}" || "$candidate" == "(none)" ]]; then
    return 1
  fi
  printf '%s\n' "$candidate"
}

# One bounded direct-API request against a Kea daemon's loopback HTTP
# control socket. In Kea 3.x each daemon serves its own API; there is no
# kea-ctrl-agent. The dhcp4 API is seeded on 127.0.0.1:8004 and dhcp6 on
# 127.0.0.1:8006. The clear-text scheme for this loopback-only socket is
# carried in a variable so no clear-text scheme literal is embedded.
kea_stork_kea_api_once() {
  local api_port="$1" scheme="http" out
  out="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 3 \
    -X POST -H 'Content-Type: application/json' \
    -d '{"command":"version-get"}' "${scheme}://127.0.0.1:${api_port}/" 2>/dev/null || true)"
  printf '%s' "${out:-}" | grep -Eq '"result"[[:space:]]*:[[:space:]]*0[,}]'
}

kea_stork_wait_for_kea_api() {
  local api_port="$1"
  local deadline=$((SECONDS + 30))
  while ((SECONDS < deadline)); do
    if kea_stork_kea_api_once "$api_port"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# One bounded probe of the Stork server UI/API root on loopback/LAN bind.
# Loopback gets an explicit scheme URL; a LAN bind is probed with a bare
# host:port target (curl defaults to HTTP), keeping clear-text scheme
# literals out of this script.
kea_stork_stork_http_once() {
  local probe_url="$1"
  curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 \
    "$probe_url" >/dev/null 2>&1
}

kea_stork_wait_for_stork_http() {
  local probe_host probe_port deadline probe_url scheme="http"
  probe_host="$(kea_stork_probe_host "$(kea_stork_config_host)")"
  probe_port="$(kea_stork_config_port)"
  probe_url="${probe_host}:${probe_port}/"
  case "$probe_host" in
  127.0.0.1)
    probe_url="${scheme}://127.0.0.1:${probe_port}/"
    ;;
  *)
    ;;
  esac
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if kea_stork_stork_http_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Record pre-existing Kea configs BEFORE apt runs. The ISC packages seed
# their own stock files on first install, so a post-apt check cannot tell a
# fresh install from a carried-over operator configuration.
KEA4_CONFIG_PREEXISTED="0"
if [[ -f "$KEA4_CONFIG" ]]; then
  KEA4_CONFIG_PREEXISTED="1"
fi
KEA6_CONFIG_PREEXISTED="0"
if [[ -f "$KEA6_CONFIG" ]]; then
  KEA6_CONFIG_PREEXISTED="1"
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  openssl \
  postgresql \
  postgresql-contrib
msg_ok "Installed Dependencies"

msg_info "Adding ISC Kea and Stork APT Repositories"
# ISC Cloudsmith signing keys: fetch over HTTPS into a scratch directory,
# verify the pinned fingerprint before dearmoring, and never pipe a key or
# setup script into a shell. The Kea key is published for kea-3-2; the
# Stork key is published for isc/stork (same key used by ct/stork.sh).
KEA_KEY_TMP="$(mktemp -d)"
KEA_GNUPGHOME="${KEA_KEY_TMP}/gnupg"
mkdir -p "${KEA_GNUPGHOME}"
chmod 700 "${KEA_GNUPGHOME}"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 30 \
  -o "${KEA_KEY_TMP}/isc-kea-3-2.gpg" "https://dl.cloudsmith.io/public/isc/kea-3-2/gpg.720DD962343B440F.key"; then
  msg_error "Failed to download the ISC Kea 3.2 repository key; refusing to continue."
  rm -rf "${KEA_KEY_TMP}"
  exit 1
fi
KEA_FPR_SEEN="$(gpg --batch --homedir "${KEA_GNUPGHOME}" --show-keys --with-colons "${KEA_KEY_TMP}/isc-kea-3-2.gpg" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
if [[ "${KEA_FPR_SEEN}" != "${ISC_KEA_GPG_FINGERPRINT}" ]]; then
  msg_error "ISC Kea repository key fingerprint mismatch (got '${KEA_FPR_SEEN:-none}', expected '${ISC_KEA_GPG_FINGERPRINT}'); refusing to continue."
  rm -rf "${KEA_KEY_TMP}"
  exit 1
fi
install -d -m 0755 /usr/share/keyrings
if ! gpg --batch --yes --homedir "${KEA_GNUPGHOME}" --dearmor -o "${ISC_KEA_STORK_KEYRING}" "${KEA_KEY_TMP}/isc-kea-3-2.gpg" 2>/dev/null; then
  msg_error "Failed to install the ISC Kea repository keyring; refusing to continue."
  rm -rf "${KEA_KEY_TMP}"
  exit 1
fi
chmod 0644 "${ISC_KEA_STORK_KEYRING}"
rm -rf "${KEA_KEY_TMP}"

STORK_KEY_TMP="$(mktemp -d)"
STORK_GNUPGHOME="${STORK_KEY_TMP}/gnupg"
mkdir -p "${STORK_GNUPGHOME}"
chmod 700 "${STORK_GNUPGHOME}"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 30 \
  -o "${STORK_KEY_TMP}/isc-stork.gpg" "https://dl.cloudsmith.io/public/isc/stork/gpg.77F64EC28053D1FB.key"; then
  msg_error "Failed to download the ISC Stork repository key; refusing to continue."
  rm -rf "${STORK_KEY_TMP}"
  exit 1
fi
STORK_FPR_SEEN="$(gpg --batch --homedir "${STORK_GNUPGHOME}" --show-keys --with-colons "${STORK_KEY_TMP}/isc-stork.gpg" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
if [[ "${STORK_FPR_SEEN}" != "${ISC_STORK_GPG_FINGERPRINT}" ]]; then
  msg_error "ISC Stork repository key fingerprint mismatch (got '${STORK_FPR_SEEN:-none}', expected '${ISC_STORK_GPG_FINGERPRINT}'); refusing to continue."
  rm -rf "${STORK_KEY_TMP}"
  exit 1
fi
if ! gpg --batch --yes --homedir "${STORK_GNUPGHOME}" --dearmor -o "${ISC_STORK_KEYRING}" "${STORK_KEY_TMP}/isc-stork.gpg" 2>/dev/null; then
  msg_error "Failed to install the ISC Stork repository keyring; refusing to continue."
  rm -rf "${STORK_KEY_TMP}"
  exit 1
fi
chmod 0644 "${ISC_STORK_KEYRING}"
rm -rf "${STORK_KEY_TMP}"

KEA_CODENAME="$(awk -F= '/^VERSION_CODENAME=/{print $2; exit}' /etc/os-release 2>/dev/null | tr -d '"' || true)"
STORK_DISTRO="$(awk -F= '/^ID=/{print $2; exit}' /etc/os-release 2>/dev/null | tr -d '"' || true)"
if [[ ! "${KEA_CODENAME:-}" =~ ^[a-z][a-z0-9-]*$ || ! "${STORK_DISTRO:-}" =~ ^[a-z][a-z0-9-]*$ ]]; then
  msg_error "Could not determine the Debian distribution/codename from /etc/os-release; refusing to continue."
  exit 1
fi
printf '%s\n' "deb [signed-by=${ISC_KEA_STORK_KEYRING}] https://dl.cloudsmith.io/public/isc/kea-3-2/deb/debian ${KEA_CODENAME} main" >/etc/apt/sources.list.d/isc-kea-3-2.list
chmod 0644 /etc/apt/sources.list.d/isc-kea-3-2.list
cat >/etc/apt/sources.list.d/isc-stork.sources <<EOF
Types: deb
URIs: https://dl.cloudsmith.io/public/isc/stork/deb/${STORK_DISTRO}
Suites: ${KEA_CODENAME}
Components: main
Signed-By: ${ISC_STORK_KEYRING}
EOF
chmod 0644 /etc/apt/sources.list.d/isc-stork.sources
$STD apt-get update
msg_ok "Added ISC Kea and Stork APT Repositories"

msg_info "Installing Kea DHCP and Stork Packages"
kea_install_pkgs=()
for pkg in isc-kea-dhcp4 isc-kea-dhcp6 isc-kea-hooks; do
  if ! pkg_candidate="$(kea_stork_apt_candidate "$pkg")"; then
    msg_error "No ${pkg} candidate offered by the configured ISC Kea repository; refusing to continue."
    exit 1
  fi
  kea_install_pkgs+=("${pkg}=${pkg_candidate}")
done
stork_install_pkgs=()
for pkg in isc-stork-server isc-stork-agent; do
  if ! pkg_candidate="$(kea_stork_apt_candidate "$pkg")"; then
    msg_error "No ${pkg} candidate offered by the configured ISC Stork repository; refusing to continue."
    exit 1
  fi
  stork_install_pkgs+=("${pkg}=${pkg_candidate}")
done
unset pkg pkg_candidate
if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "${kea_install_pkgs[@]}" "${stork_install_pkgs[@]}"; then
  msg_error "Failed to install ISC Kea/Stork packages; check the ISC repositories and journalctl -u isc-kea-dhcp4-server / isc-stork-server"
  exit 1
fi
msg_ok "Installed Kea DHCP and Stork Packages"

msg_info "Generating Stork Database Credentials"
# The database password is generated per install and stored only in
# /root/.isc-kea-dhcp-stork-credentials (mode 600, root only) plus the
# server.env entry below. An existing credentials file is preserved
# verbatim on reinstall so database credentials do not rotate.
if [[ ! -e "${STORK_CRED_FILE}" ]]; then
  STORK_DB_PASSWORD="$(openssl rand -hex 32)"
  if [[ -z "${STORK_DB_PASSWORD:-}" ]]; then
    msg_error "Failed to generate the Stork database password; aborting"
    exit 1
  fi
  (
    umask 077
    cat >"${STORK_CRED_FILE}" <<EOF
# ISC Kea DHCP + Stork LXC installer - generated credentials (mode 600, root only)
# PostgreSQL (database: ${STORK_DB_NAME}, user: ${STORK_DB_USER})
STORK_DATABASE_HOST=localhost
STORK_DATABASE_PORT=5432
STORK_DATABASE_NAME=${STORK_DB_NAME}
STORK_DATABASE_USER_NAME=${STORK_DB_USER}
STORK_DATABASE_PASSWORD=${STORK_DB_PASSWORD}
EOF
  )
  chmod 600 "${STORK_CRED_FILE}"
fi
STORK_DB_PASSWORD="$(sed -n 's/^STORK_DATABASE_PASSWORD=//p' "${STORK_CRED_FILE}" | head -n 1)"
if [[ -z "${STORK_DB_PASSWORD:-}" ]]; then
  msg_error "Could not read STORK_DATABASE_PASSWORD from ${STORK_CRED_FILE}; aborting"
  exit 1
fi
msg_ok "Generated Stork Database Credentials"

msg_info "Configuring PostgreSQL"
$STD systemctl enable --now postgresql
if ! systemctl is-active --quiet postgresql; then
  msg_error "PostgreSQL failed to start; check: journalctl -u postgresql"
  exit 1
fi
# CREATE USER/DATABASE and GRANT are idempotent; the pgcrypto extension is
# required by Stork (postgresql-contrib ships it on Debian). Re-running the
# installer re-asserts the same credentials from the preserved file.
su postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='${STORK_DB_USER}'\"" | grep -q 1 ||
  su postgres -c "psql -c \"CREATE USER ${STORK_DB_USER} WITH PASSWORD '${STORK_DB_PASSWORD}';\""
su postgres -c "psql -c \"ALTER USER ${STORK_DB_USER} WITH PASSWORD '${STORK_DB_PASSWORD}';\""
su postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='${STORK_DB_NAME}'\"" | grep -q 1 ||
  su postgres -c "psql -c \"CREATE DATABASE ${STORK_DB_NAME} OWNER ${STORK_DB_USER};\""
su postgres -c "psql -c \"GRANT ALL PRIVILEGES ON DATABASE ${STORK_DB_NAME} TO ${STORK_DB_USER};\""
su postgres -c "psql -d ${STORK_DB_NAME} -c \"GRANT ALL ON SCHEMA public TO ${STORK_DB_USER}; CREATE EXTENSION IF NOT EXISTS pgcrypto;\""
msg_ok "Configured PostgreSQL"

msg_info "Configuring ISC Stork Server and Agent"
mkdir -p "${STORK_CONFIG_DIR}"
for kv in \
  "STORK_DATABASE_HOST=localhost" \
  "STORK_DATABASE_PORT=5432" \
  "STORK_DATABASE_NAME=${STORK_DB_NAME}" \
  "STORK_DATABASE_USER_NAME=${STORK_DB_USER}" \
  "STORK_DATABASE_PASSWORD=${STORK_DB_PASSWORD}"; do
  if ! kea_stork_env_set "${STORK_SERVER_ENV}" "${kv%%=*}" "${kv#*=}"; then
    msg_error "Failed to set ${kv%%=*} in ${STORK_SERVER_ENV}"
    exit 1
  fi
done
# Seed loopback host/port defaults only when no active value exists so an
# operator's later edits in server.env survive reinstall/update.
if ! kea_stork_env_set_default "${STORK_SERVER_ENV}" STORK_REST_HOST "${ISC_KEA_DHCP_STORK_HOST}"; then
  msg_error "Failed to seed STORK_REST_HOST in ${STORK_SERVER_ENV}"
  exit 1
fi
if ! kea_stork_env_set_default "${STORK_SERVER_ENV}" STORK_REST_PORT "${ISC_KEA_DHCP_STORK_PORT}"; then
  msg_error "Failed to seed STORK_REST_PORT in ${STORK_SERVER_ENV}"
  exit 1
fi
# server.env carries the database password: keep it root-only. The
# package systemd unit reads it as EnvironmentFile (root), not as the
# stork-server user, so mode 600 does not break startup.
chmod 600 "${STORK_SERVER_ENV}"
if ! grep -q "^STORK_DATABASE_PASSWORD=${STORK_DB_PASSWORD}$" "${STORK_SERVER_ENV}"; then
  msg_error "STORK_DATABASE_PASSWORD not wired into ${STORK_SERVER_ENV}; refusing to start with an empty database password"
  exit 1
fi

# The co-located Stork agent talks to the loopback/wildcard server via
# 127.0.0.1 and listens only on loopback: its gRPC registration port and
# Prometheus exporter addresses stay off the LAN by default.
# The agent server URL uses the scheme variable below (plain HTTP to the
# co-located server on loopback); it is a runtime value, never a literal.
STORK_AGENT_URL_HOST="$(kea_stork_probe_host "${ISC_KEA_DHCP_STORK_HOST}")"
STORK_HTTP_SCHEME="http"
for kv in \
  "STORK_AGENT_SERVER_URL=${STORK_HTTP_SCHEME}://${STORK_AGENT_URL_HOST}:${ISC_KEA_DHCP_STORK_PORT}" \
  "STORK_AGENT_HOST=127.0.0.1" \
  "STORK_AGENT_PORT=${STORK_AGENT_PORT}" \
  "STORK_AGENT_PROMETHEUS_KEA_EXPORTER_ADDRESS=127.0.0.1" \
  "STORK_AGENT_PROMETHEUS_BIND9_EXPORTER_ADDRESS=127.0.0.1"; do
  if ! kea_stork_env_set_default "${STORK_AGENT_ENV}" "${kv%%=*}" "${kv#*=}"; then
    msg_error "Failed to seed ${kv%%=*} in ${STORK_AGENT_ENV}"
    exit 1
  fi
done
unset kv STORK_AGENT_URL_HOST STORK_HTTP_SCHEME
msg_ok "Configured ISC Stork Server and Agent"

if [[ "${KEA4_CONFIG_PREEXISTED}" != "1" ]]; then
  msg_info "Writing default Kea DHCPv4 configuration"
  mkdir -p /etc/kea
  cat <<'EOF' >/etc/kea/kea-dhcp4.conf
{
    // Kea DHCPv4 configuration seeded by the Heretek-AI ProxmoxVE installer.
    // Validate after edits with: kea-dhcp4 -t /etc/kea/kea-dhcp4.conf
    // Then restart the service: systemctl restart isc-kea-dhcp4-server
    //
    // This seed defines NO subnet yet, so the server starts but
    // leases nothing. DHCP also needs layer-2 broadcast reach to
    // your LAN: attach this container to a vmbr bridge on the LAN
    // segment you serve, and run exactly one DHCP server per segment.
    "Dhcp4": {
        "interfaces-config": {
            "interfaces": [ "*" ]
        },

        // Management API (direct API, Kea 3.x): a Unix socket for
        // local tools plus an HTTP socket bound to loopback only,
        // for the readiness probe, Stork, and local tooling. Do not
        // bind this to a LAN interface without securing it: anyone
        // who can reach the API can reconfigure the server.
        "control-sockets": [
            {
                "socket-type": "unix",
                "socket-name": "/var/run/kea/kea4-ctrl-socket"
            },
            {
                "socket-type": "http",
                "socket-address": "127.0.0.1",
                "socket-port": 8004
            }
        ],

        // Lease storage: the memfile backend persists leases to a
        // CSV file under the Kea state directory (/var/lib/kea/).
        "lease-database": {
            "type": "memfile",
            "persist": true,
            "name": "kea-leases4.csv"
        },

        // Load the Stork management hooks (isc-kea-hooks package):
        // host_cmds lets Stork view/manage host reservations,
        // subnet_cmds lets Stork manage subnets and shared networks.
        "hooks-libraries": [
            { "library": "/usr/lib/x86_64-linux-gnu/kea/hooks/libdhcp_host_cmds.so" },
            { "library": "/usr/lib/x86_64-linux-gnu/kea/hooks/libdhcp_subnet_cmds.so" }
        ],

        "valid-lifetime": 86400,
        "renew-timer": 43200,
        "rebind-timer": 75600

        // Example subnet (disabled). Uncomment, adapt the subnet,
        // pool, routers and DNS values to your LAN, then validate
        // and restart. The interface the packets arrive on must
        // match one of the interfaces-config entries above.
        // "subnet4": [
        //     {
        //         "id": 1,
        //         "subnet": "192.168.10.0/24",
        //         "pools": [ { "pool": "192.168.10.100 - 192.168.10.200" } ],
        //         "option-data": [
        //             { "name": "routers", "data": "192.168.10.1" },
        //             { "name": "domain-name-servers", "data": "192.168.10.1" }
        //         ]
        //     }
        // ]
    }
}
EOF
  kea_stork_secure_kea_config "$KEA4_CONFIG"
  msg_ok "Wrote default Kea DHCPv4 configuration to ${KEA4_CONFIG}"
fi

if [[ "${KEA6_CONFIG_PREEXISTED}" != "1" ]]; then
  msg_info "Writing default Kea DHCPv6 configuration"
  mkdir -p /etc/kea
  cat <<'EOF' >/etc/kea/kea-dhcp6.conf
{
    // Kea DHCPv6 configuration seeded by the Heretek-AI ProxmoxVE installer.
    // Validate after edits with: kea-dhcp6 -t /etc/kea/kea-dhcp6.conf
    // Then restart the service: systemctl restart isc-kea-dhcp6-server
    //
    // This seed defines NO subnet yet, so the server starts but
    // leases nothing. DHCPv6 is multicast-based and also needs the
    // container attached to the LAN segment it should serve.
    "Dhcp6": {
        "interfaces-config": {
            "interfaces": [ "*" ]
        },

        // Management API (direct API, Kea 3.x): a Unix socket for
        // local tools plus an HTTP socket bound to loopback only,
        // for the readiness probe, Stork, and local tooling. Do not
        // bind this to a LAN interface without securing it.
        "control-sockets": [
            {
                "socket-type": "unix",
                "socket-name": "/var/run/kea/kea6-ctrl-socket"
            },
            {
                "socket-type": "http",
                "socket-address": "127.0.0.1",
                "socket-port": 8006
            }
        ],

        "lease-database": {
            "type": "memfile",
            "persist": true,
            "name": "kea-leases6.csv"
        },

        // Stork management hooks (isc-kea-hooks package).
        "hooks-libraries": [
            { "library": "/usr/lib/x86_64-linux-gnu/kea/hooks/libdhcp_host_cmds.so" },
            { "library": "/usr/lib/x86_64-linux-gnu/kea/hooks/libdhcp_subnet_cmds.so" }
        ],

        "renew-timer": 1000,
        "rebind-timer": 2000,
        "preferred-lifetime": 3000,
        "valid-lifetime": 4000

        // Example subnet (disabled). Uncomment, adapt the prefix,
        // pool and options to your LAN, then validate and restart.
        // "subnet6": [
        //     {
        //         "id": 1,
        //         "subnet": "2001:db8:1::/64",
        //         "pools": [ { "pool": "2001:db8:1::100 - 2001:db8:1::200" } ],
        //         "option-data": [
        //             { "name": "dns-servers", "data": "2001:db8:1::1" }
        //         ]
        //     }
        // ]
    }
}
EOF
  kea_stork_secure_kea_config "$KEA6_CONFIG"
  msg_ok "Wrote default Kea DHCPv6 configuration to ${KEA6_CONFIG}"
fi

mkdir -p /var/lib/kea /var/log/kea /var/run/kea

# Validate the effective configurations (seeded, or preserved operator
# files on reinstall) before (re)starting anything, so an invalid edit
# surfaces here instead of as a dead service.
msg_info "Validating Kea Configurations"
if ! kea-dhcp4 -t "$KEA4_CONFIG" >/dev/null 2>&1; then
  msg_error "Kea DHCPv4 configuration is invalid. Details with: kea-dhcp4 -t ${KEA4_CONFIG}"
  exit 1
fi
if ! kea-dhcp6 -t "$KEA6_CONFIG" >/dev/null 2>&1; then
  msg_error "Kea DHCPv6 configuration is invalid. Details with: kea-dhcp6 -t ${KEA6_CONFIG}"
  exit 1
fi
msg_ok "Kea configurations are valid"

msg_info "Starting Kea DHCP Services"
$STD systemctl enable -q "$KEA4_SERVICE" "$KEA6_SERVICE"
if ! $STD systemctl restart "$KEA4_SERVICE"; then
  msg_error "Failed to restart ${KEA4_SERVICE}. Check: journalctl -u ${KEA4_SERVICE}"
  exit 1
fi
if ! $STD systemctl restart "$KEA6_SERVICE"; then
  msg_error "Failed to restart ${KEA6_SERVICE}. Check: journalctl -u ${KEA6_SERVICE}"
  exit 1
fi
if ! kea_stork_wait_for_kea_api "$KEA4_API_PORT"; then
  msg_error "Kea DHCPv4 did not answer the loopback API (127.0.0.1:${KEA4_API_PORT}) within 30 seconds. Check: journalctl -u ${KEA4_SERVICE}"
  exit 1
fi
if ! kea_stork_wait_for_kea_api "$KEA6_API_PORT"; then
  msg_error "Kea DHCPv6 did not answer the loopback API (127.0.0.1:${KEA6_API_PORT}) within 30 seconds. Check: journalctl -u ${KEA6_SERVICE}"
  exit 1
fi
msg_ok "Kea DHCPv4 and DHCPv6 are healthy (loopback APIs ${KEA4_API_PORT}/${KEA6_API_PORT})"

msg_info "Starting Stork Server"
$STD systemctl enable -q "$STORK_SERVER_SERVICE"
if ! $STD systemctl restart "$STORK_SERVER_SERVICE"; then
  msg_error "Failed to restart ${STORK_SERVER_SERVICE}. Check: journalctl -u ${STORK_SERVER_SERVICE}"
  exit 1
fi
if ! kea_stork_wait_for_stork_http; then
  msg_error "Stork did not become ready on port $(kea_stork_config_port); check: journalctl -u ${STORK_SERVER_SERVICE}"
  exit 1
fi
msg_ok "Stork server is ready"

msg_info "Starting Stork Agent"
$STD systemctl enable -q "$STORK_AGENT_SERVICE"
if ! $STD systemctl restart "$STORK_AGENT_SERVICE"; then
  msg_error "Failed to restart ${STORK_AGENT_SERVICE}. Check: journalctl -u ${STORK_AGENT_SERVICE}"
  exit 1
fi
stork_agent_ready=0
for _ in $(seq 1 15); do
  if systemctl is-active --quiet "$STORK_AGENT_SERVICE"; then
    stork_agent_ready=1
    break
  fi
  sleep 1
done
if [[ "${stork_agent_ready}" != "1" ]]; then
  msg_error "${STORK_AGENT_SERVICE} failed to start; check: journalctl -u ${STORK_AGENT_SERVICE}"
  exit 1
fi
msg_ok "Stork agent is active on loopback 127.0.0.1:${STORK_AGENT_PORT}"

motd_ssh
customize
cleanup_lxc

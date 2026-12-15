#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.isc.org/isc-projects/stork | Docs: https://stork.readthedocs.io/en/latest/install.html

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

STORK_CONFIG="/etc/stork"
STORK_SERVER_ENV="${STORK_CONFIG}/server.env"
STORK_CRED_FILE="/root/.stork-credentials"
STORK_DB_NAME="stork"
STORK_DB_USER="stork"
STORK_REST_PORT="8080"

# Prompt pattern (CONTRIBUTING): read the var first, prompt only when unset.
# Prompts run only on a TTY so unattended/E2E installs never block on stdin;
# an empty hostname in unattended mode falls back to the container IP.
if [[ -z "${var_stork_hostname:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Hostname/IP agents will use to reach this server [leave blank for container IP]: " var_stork_hostname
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

msg_info "Adding ISC Stork APT Repository"
# Official ISC Cloudsmith repository (isc/stork), configured exactly as
# upstream's setup.deb.sh does: the Cloudsmith signing key
# (gpg.77F64EC28053D1FB, fingerprint
# 7AB5064B08F069A1A5CC500C77F64EC28053D1FB) dearmored into a dedicated
# keyring, and a deb822 source pinning it via Signed-By, so apt
# verifies every package from dl.cloudsmith.io against that key. The
# distribution is resolved per-container (Debian 13 -> trixie feed);
# config.deb.txt is fetched with the detected distro/codename instead
# of hard-coding a suite that would silently stop matching. We write
# both files ourselves instead of piping the upstream setup script into
# bash, so the keyring path and suite are explicit and auditable.
STORK_DISTRO="$(. /etc/os-release && echo "${ID:-}")"
STORK_CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
if [[ -z "${STORK_DISTRO}" || -z "${STORK_CODENAME}" ]]; then
  msg_error "Could not determine the distribution/codename from /etc/os-release; aborting"
  exit 1
fi
mkdir -p /usr/share/keyrings
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 120 \
  "https://dl.cloudsmith.io/public/isc/stork/gpg.77F64EC28053D1FB.key" |
  gpg --dearmor -o /usr/share/keyrings/isc-stork-archive-keyring.gpg
chmod 0644 /usr/share/keyrings/isc-stork-archive-keyring.gpg
if [[ ! -s /usr/share/keyrings/isc-stork-archive-keyring.gpg ]]; then
  msg_error "ISC Stork archive keyring missing at /usr/share/keyrings/isc-stork-archive-keyring.gpg; aborting"
  exit 1
fi
STORK_REPO_URI="https://dl.cloudsmith.io/public/isc/stork/deb/${STORK_DISTRO%/}"
mkdir -p /etc/apt/sources.list.d
cat >/etc/apt/sources.list.d/isc-stork.sources <<EOF
Types: deb
URIs: ${STORK_REPO_URI}
Suites: ${STORK_CODENAME}
Components: main
Signed-By: /usr/share/keyrings/isc-stork-archive-keyring.gpg
EOF
chmod 0644 /etc/apt/sources.list.d/isc-stork.sources
$STD apt-get update
msg_ok "Added ISC Stork APT Repository"

msg_info "Installing ISC Stork Server"
# var_stork_version pins the exact Debian package version when the
# operator sets it (X.Y.Z.<build>, e.g. 2.6.1.261127154300); empty or
# "latest" follows the newest package in the ISC repository.
STORK_PINNED=""
if [[ -n "${var_stork_version:-}" && "${var_stork_version}" != "latest" ]]; then
  if ! [[ "${var_stork_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg_error "Invalid Stork version '${var_stork_version}' (expect empty, 'latest' or X.Y.Z.<build>)"
    exit 1
  fi
  STORK_PINNED="=${var_stork_version}"
fi
if ! $STD apt-get install -y "isc-stork-server${STORK_PINNED}"; then
  msg_error "Failed to install isc-stork-server${STORK_PINNED}; check the ISC Stork repository above (journalctl -u isc-stork-server)"
  exit 1
fi
msg_ok "Installed ISC Stork Server"

msg_info "Generating Database Credentials"
# The Stork database password is generated per install and stored only
# in /root/.stork-credentials (mode 600, root only) plus the server.env
# entry below. Nothing secret is hardcoded. An existing
# /root/.stork-credentials is preserved verbatim on reinstall so the
# database credentials do not rotate under a running server.
if [[ ! -e "${STORK_CRED_FILE}" ]]; then
  STORK_DB_PASSWORD="$(openssl rand -hex 32)"
  if [[ -z "${STORK_DB_PASSWORD}" ]]; then
    msg_error "Failed to generate the Stork database password; aborting"
    exit 1
  fi
  (
    umask 077
    cat >"${STORK_CRED_FILE}" <<EOF
# ISC Stork LXC installer - generated credentials (mode 600, root only)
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
if [[ -z "${STORK_DB_PASSWORD}" ]]; then
  msg_error "Could not read STORK_DATABASE_PASSWORD from ${STORK_CRED_FILE}; aborting"
  exit 1
fi
msg_ok "Generated Database Credentials"

msg_info "Configuring PostgreSQL"
$STD systemctl enable --now postgresql
if ! systemctl is-active --quiet postgresql; then
  msg_error "PostgreSQL failed to start; check: journalctl -u postgresql"
  exit 1
fi
# Single SQL-string concat (no pipelines): the heredoc is fed directly,
# so passwords never appear in a process list. CREATE USER/DATABASE and
# GRANT are idempotent; the pgcrypto extension is required by Stork
# (postgresql-contrib ships it on Debian). Re-running the installer
# re-asserts the same credentials from /root/.stork-credentials.
su postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='${STORK_DB_USER}'\"" | grep -q 1 ||
  su postgres -c "psql -c \"CREATE USER ${STORK_DB_USER} WITH PASSWORD '${STORK_DB_PASSWORD}';\""
su postgres -c "psql -c \"ALTER USER ${STORK_DB_USER} WITH PASSWORD '${STORK_DB_PASSWORD}';\""
su postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='${STORK_DB_NAME}'\"" | grep -q 1 ||
  su postgres -c "psql -c \"CREATE DATABASE ${STORK_DB_NAME} OWNER ${STORK_DB_USER};\""
su postgres -c "psql -c \"GRANT ALL PRIVILEGES ON DATABASE ${STORK_DB_NAME} TO ${STORK_DB_USER};\""
su postgres -c "psql -d ${STORK_DB_NAME} -c \"GRANT ALL ON SCHEMA public TO ${STORK_DB_USER}; CREATE EXTENSION IF NOT EXISTS pgcrypto;\""
msg_ok "Configured PostgreSQL"

msg_info "Configuring ISC Stork Server"
# The package ships /etc/stork/server.env with STORK_DATABASE_PASSWORD
# empty. Wire the generated credentials and the REST listener in place:
# the server binds 0.0.0.0:8080 (STORK_REST_HOST unset), the UI on port
# 8080, PostgreSQL on localhost:5432.
mkdir -p "${STORK_CONFIG}"
stork_env_set() {
  local key="$1" value="$2" tmp=""
  tmp="$(mktemp "${STORK_SERVER_ENV}.tmp.XXXXXX")" || return 1
  if grep -q "^${key}=" "${STORK_SERVER_ENV}"; then
    sed "s|^${key}=.*|${key}=${value}|" "${STORK_SERVER_ENV}" >"${tmp}"
  else
    cat "${STORK_SERVER_ENV}" >"${tmp}"
    printf '%s=%s\n' "${key}" "${value}" >>"${tmp}"
  fi
  chmod --reference="${STORK_SERVER_ENV}" "${tmp}" && mv -f "${tmp}" "${STORK_SERVER_ENV}"
}
for kv in \
  "STORK_DATABASE_HOST=localhost" \
  "STORK_DATABASE_PORT=5432" \
  "STORK_DATABASE_NAME=${STORK_DB_NAME}" \
  "STORK_DATABASE_USER_NAME=${STORK_DB_USER}" \
  "STORK_DATABASE_PASSWORD=${STORK_DB_PASSWORD}"; do
  stork_env_set "${kv%%=*}" "${kv#*=}" || {
    msg_error "Failed to set ${kv%%=*} in ${STORK_SERVER_ENV}"
    exit 1
  }
done
# server.env carries the database password: keep it root-only. The
# service reads it via EnvironmentFile (root), not as the stork-server
# user, so mode 600 does not break startup.
chmod 600 "${STORK_SERVER_ENV}"
if ! grep -q "^STORK_DATABASE_PASSWORD=${STORK_DB_PASSWORD}$" "${STORK_SERVER_ENV}"; then
  msg_error "STORK_DATABASE_PASSWORD not wired into ${STORK_SERVER_ENV}; refusing to start with an empty database password"
  exit 1
fi
msg_ok "Configured ISC Stork Server"

msg_info "Enabling ISC Stork Server Service"
$STD systemctl enable --now isc-stork-server
for _ in $(seq 1 30); do
  if systemctl is-active --quiet isc-stork-server; then
    break
  fi
  sleep 2
done
if ! systemctl is-active --quiet isc-stork-server; then
  msg_error "isc-stork-server failed to start; check: journalctl -u isc-stork-server"
  exit 1
fi
msg_ok "Started ISC Stork Server Service"

# The server runs its database migrations itself at startup and creates
# its TLS keys there too. Wait (bounded, each probe with its own
# timeouts) until the UI answers on loopback before claiming success:
# the server may take a while on first migration.
msg_info "Waiting for Stork HTTP server"
stork_ready=0
stork_deadline=$(($(date +%s) + 180))
while (($(date +%s) < stork_deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:${STORK_REST_PORT}/" >/dev/null 2>&1; then
    stork_ready=1
    break
  fi
  sleep 3
done
if [[ "${stork_ready}" != "1" ]]; then
  msg_error "Stork did not become ready on port ${STORK_REST_PORT}; check: journalctl -u isc-stork-server"
  exit 1
fi
msg_ok "Stork is ready"

motd_ssh
customize
cleanup_lxc

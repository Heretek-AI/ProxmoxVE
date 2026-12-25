#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/candiddev/homechart | https://homechart.app

# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Upstream (Candid Development LLC) distributes self-hosted Homechart as
# a single statically-linked Go binary (or a container image built from
# the same binary); the GitHub repository holds only the documentation.
# The binaries are published at https://homechart.app/releases/ with a
# companion .sha256 file holding the digest of the *decompressed*
# binary (verified live 2026-12-15 against v2026.11.15), plus a
# CycloneDX SBOM (.bom.json) per asset. There is no versioned URL, no
# version listing and no immutable release pin: the same URL always
# serves the current build. The installer therefore records the
# resolved build version in /opt/homechart/version and /root/.homechart
# (the file core's check_for_gh_release-style helpers read), and updates
# re-download and re-verify the same URL before touching the running
# service.
#
# Homechart requires PostgreSQL 16 (upstream self-hosted guide:
# "Homechart requires full access to a PostgreSQL 16 database"), all
# persistent data lives in PostgreSQL, and the server defaults to
# port 3000. Configuration comes from environment variables named
# homechart_<section>_<key> (upstream Config reference); the ones this
# installer needs are homechart_database_uri and
# homechart_httpServer_listenAddress (baseURL stays unset; see below).
HOMECHART_RELEASES_URL="https://homechart.app/releases"
HOMECHART_DIR="/opt/homechart"
HOMECHART_BIN="${HOMECHART_DIR}/homechart"
HOMECHART_ENV_FILE="${HOMECHART_DIR}/homechart.env"
HOMECHART_PORT="3000"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gzip \
  openssl
msg_ok "Installed Dependencies"

msg_info "Setting Up PostgreSQL 16"
PG_VERSION="16" setup_postgresql || {
  msg_error "PostgreSQL 16 installation failed!"
  exit 1
}
# Upstream's setup SQL is:
#   CREATE DATABASE homechart;
#   CREATE ROLE "homechart" WITH CREATEDB LOGIN PASSWORD '...';
#   REVOKE ALL PRIVILEGES ON SCHEMA public FROM public;
#   GRANT ALL PRIVILEGES ON DATABASE homechart TO "homechart";
#   GRANT ALL PRIVILEGES ON SCHEMA public TO "homechart";
# PG_DB_SCHEMA_PERMS="true" makes setup_postgresql_db issue the CREATE
# DATABASE grants and the schema grant; CREATEDB and the public-schema
# revoke are added right after so the result matches upstream's SQL.
PG_DB_NAME="homechart" PG_DB_USER="homechart" PG_DB_PASS="$(openssl rand -hex 24)" PG_DB_SCHEMA_PERMS="true" PG_DB_CREDS_FILE="/root/homechart.creds" setup_postgresql_db || {
  msg_error "PostgreSQL database setup failed!"
  exit 1
}
$STD sudo -u postgres psql -c "ALTER ROLE homechart WITH CREATEDB;" || {
  msg_error "Failed to grant CREATEDB to the homechart role!"
  exit 1
}
$STD sudo -u postgres psql -d homechart -c "REVOKE ALL PRIVILEGES ON SCHEMA public FROM public;" || {
  msg_error "Failed to revoke public-schema privileges!"
  exit 1
}
# setup_postgresql_db stored the credentials in /root/homechart.creds;
# the application itself only reads them through the env file below.
msg_ok "Set Up PostgreSQL 16"

msg_info "Creating Homechart User"
if ! id homechart >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${HOMECHART_DIR}" --shell /usr/sbin/nologin homechart
fi
mkdir -p "${HOMECHART_DIR}"
chown homechart:homechart "${HOMECHART_DIR}"
msg_ok "Created Homechart User"

msg_info "Creating Homechart Updater"
cat <<'UPDATER_EOF' >/usr/local/bin/homechart-update
#!/usr/bin/env bash
# Downloads the official Homechart binary for this architecture from
# https://homechart.app/releases/, verifies it against the published
# .sha256 companion (which hashes the decompressed binary), and swaps
# it into /opt/homechart/homechart. The env file
# (/opt/homechart/homechart.env) and the PostgreSQL data are preserved
# across the swap; a failed download/verification never stops the
# service, and a failure after the stop restarts the previous binary.
# Usage: homechart-update [latest]
set -euo pipefail

HOMECHART_RELEASES_URL="https://homechart.app/releases"
HOMECHART_DIR="/opt/homechart"
HOMECHART_BIN="${HOMECHART_DIR}/homechart"
HOMECHART_VERSION_FILE="${HOMECHART_DIR}/version"

requested="${1:-latest}"
if [[ "${requested}" != "latest" ]]; then
  echo "ERROR: Homechart publishes only an unversioned 'latest' binary URL; version pins are not supported (got: ${requested})" >&2
  exit 1
fi

case "$(uname -m)" in
x86_64 | amd64) arch="amd64" ;;
aarch64 | arm64) arch="arm64" ;;
armv7l | armv6l) arch="arm" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="homechart_linux_${arch}"
tmpdir="$(mktemp -d)"
stopped_service=""

cleanup_updater() {
  if [[ -n "${stopped_service}" ]]; then
    systemctl start homechart 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_updater EXIT

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 600 \
  "${HOMECHART_RELEASES_URL}/${asset}.gz" -o "${tmpdir}/${asset}.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 60 \
  "${HOMECHART_RELEASES_URL}/${asset}.sha256" -o "${tmpdir}/${asset}.sha256"

# The .sha256 companion holds a bare 64-hex digest of the decompressed
# binary (no filename, verified live). Extract defensively and require
# exactly one well-formed digest; anything else refuses the install.
expected="$(tr -d '[:space:]' <"${tmpdir}/${asset}.sha256")"
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: malformed Homechart SHA-256 companion for ${asset}; refusing to install unverified" >&2
  exit 1
}

gzip -dc "${tmpdir}/${asset}.gz" >"${tmpdir}/${asset}"
actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
[[ "${actual}" == "${expected}" ]] || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

# A Go binary starts with the ELF magic; verify the layout before
# touching the live binary, so a truncated/HTML error page can never
# replace a working one.
[[ "$(head -c 4 "${tmpdir}/${asset}" | od -An -tx1 | tr -d ' \n')" == "7f454c46" ]] || {
  echo "ERROR: ${asset} is not an ELF binary; refusing to deploy" >&2
  exit 1
}
chmod 0755 "${tmpdir}/${asset}"

# Resolve the build version for the marker files (best effort: the
# binary accepts a bare `version` subcommand; if that ever changes,
# the checksum-verified binary is still installed, only the version
# record is skipped).
resolved_version=""
resolved_line="$("${tmpdir}/${asset}" version 2>/dev/null | head -n 1 || true)"
resolved_version="$(printf '%s' "${resolved_line}" | sed -n 's/.*Version: *//p')"

mkdir -p "${HOMECHART_DIR}"
install -m 0755 "${tmpdir}/${asset}" "${HOMECHART_DIR}/.homechart.new"
if systemctl is-active --quiet homechart 2>/dev/null; then
  stopped_service="homechart"
  systemctl stop homechart
fi
mv -f "${HOMECHART_DIR}/.homechart.new" "${HOMECHART_BIN}"
if [[ -n "${resolved_version}" ]]; then
  printf '%s\n' "${resolved_version}" >"${HOMECHART_VERSION_FILE}"
  printf '%s' "${resolved_version}" >"${HOME:-/root}/.homechart"
  chmod 0644 "${HOMECHART_VERSION_FILE}" "${HOME:-/root}/.homechart" 2>/dev/null || true
fi

if [[ -n "${stopped_service}" ]]; then
  systemctl start homechart
  stopped_service=""
fi
echo "Installed Homechart ${resolved_version:-latest}"
UPDATER_EOF
chmod +x /usr/local/bin/homechart-update
msg_ok "Created Homechart Updater"

msg_info "Installing Homechart"
$STD /usr/local/bin/homechart-update latest
msg_ok "Installed Homechart"

get_lxc_ip

msg_info "Configuring Homechart"
# homechart_database_uri must be URL-safe: PG_DB_PASS came from
# `openssl rand -hex 24`, so the URI needs no percent-encoding.
# homechart_app_baseURL is deliberately NOT set to the container's
# http:// address: verified live (v2026.11.15) against PostgreSQL 16,
# an http:// baseURL is fatal at startup ("ERROR Server issuer must
# start with https://"), while the unset default (https://example.com)
# starts normally. Set it to the public HTTPS URL once Homechart sits
# behind a TLS reverse proxy; until then notification links use the
# upstream default host. Upstream recommends HTTPS and notes some
# functionality only works that way.
cat <<EOF >"${HOMECHART_ENV_FILE}"
homechart_database_uri=postgresql://${PG_DB_USER}:${PG_DB_PASS}@127.0.0.1:5432/${PG_DB_NAME}
#homechart_app_baseURL=https://homechart.example.com
homechart_httpServer_listenAddress=:${HOMECHART_PORT}
EOF
chown homechart:homechart "${HOMECHART_ENV_FILE}"
chmod 0600 "${HOMECHART_ENV_FILE}"
msg_ok "Configured Homechart"

msg_info "Creating Homechart Service"
cat <<EOF >/etc/systemd/system/homechart.service
[Unit]
Description=Homechart Household Server
After=network-online.target postgresql.service
Wants=network-online.target
Requires=postgresql.service

[Service]
Type=simple
User=homechart
Group=homechart
WorkingDirectory=${HOMECHART_DIR}
EnvironmentFile=${HOMECHART_ENV_FILE}
ExecStart=${HOMECHART_BIN} run
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Homechart Service"

msg_info "Starting Homechart"
systemctl daemon-reload
$STD systemctl enable -q --now homechart
# A bare `homechart` / `homechart run` with no database URI exits 1
# ("ERROR Unknown database provider"), which is what makes this probe
# meaningful: a service that started and stayed up has already accepted
# the env-file URI and connected to PostgreSQL. Bounded probe: 45 x 2s.
homechart_probe_ok=0
for _try in $(seq 1 45); do
  if systemctl is-active --quiet homechart && curl -fsS -o /dev/null "http://127.0.0.1:${HOMECHART_PORT}/" 2>/dev/null; then
    homechart_probe_ok=1
    break
  fi
  sleep 2
done
if [[ "${homechart_probe_ok}" -ne 1 ]]; then
  msg_error "Homechart did not become ready on port ${HOMECHART_PORT}; check: journalctl -u homechart"
  exit 1
fi
msg_ok "Homechart is ready on port ${HOMECHART_PORT}"

motd_ssh
customize
cleanup_lxc

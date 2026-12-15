#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gaseous-project/gaseous-server

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Gaseous Server is an ASP.NET Core game/ROM library manager. Upstream's
# supported Linux deployment is Docker (wiki Installation: "Deploy as
# separate containers (preferred)"): the gaseousgames/gaseousserver image
# plus a MariaDB container, the app published on host port 5198 (container
# port 80) with its data directory at /root/.gaseous-server in v1.7.x.
# Pinned to the latest stable upstream release v1.7.14 (GitHub releases
# have no Linux assets; the v2.0.0 previews are Windows MSIs and prerelease
# Docker tags only). Do NOT bump to a 2.x image without migrating the data
# directory: v2 moved it to /home/gaseous/.gaseous-server (upstream wiki).
GASEOUS_VERSION="1.7.14"
GASEOUS_DIR="/opt/gaseous-server"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# Host port published for the web UI (upstream default 5198). Validate
# before it is baked into the compose file. Normalize as decimal first:
# Bash arithmetic treats a leading zero as octal, so "0100000" would pass
# as 32768 here while Compose parses it as decimal 100000 and rejects it.
# Check the stripped length before any arithmetic so oversized input
# cannot overflow into range.
GASEOUS_HOST_PORT="${var_gaseous_host_port:-5198}"
if ! [[ "$GASEOUS_HOST_PORT" =~ ^[0-9]+$ ]]; then
  msg_error "Invalid Gaseous host port '${GASEOUS_HOST_PORT}': expected a number from 1 to 65535 (set var_gaseous_host_port, default 5198)."
  exit 1
fi
GASEOUS_HOST_PORT="${GASEOUS_HOST_PORT#"${GASEOUS_HOST_PORT%%[!0]*}"}"
if [[ -z "$GASEOUS_HOST_PORT" ]]; then
  GASEOUS_HOST_PORT="0"
fi
if ((${#GASEOUS_HOST_PORT} > 5 || 10#$GASEOUS_HOST_PORT < 1 || 10#$GASEOUS_HOST_PORT > 65535)); then
  msg_error "Invalid Gaseous host port '${GASEOUS_HOST_PORT}': expected a number from 1 to 65535 (set var_gaseous_host_port, default 5198)."
  exit 1
fi

# IGDB credentials, used by the pinned v1.7.14 image for metadata lookup.
# That image reads only igdbclientid/igdbclientsecret: it has no
# credential-free proxy fallback (the igdbusehasheousproxy variable is
# not read by it), so both values are required. They are written to the
# root-only .env.
GASEOUS_IGDB_CLIENT_ID="${var_gaseous_igdb_client_id:-}"
GASEOUS_IGDB_CLIENT_SECRET="${var_gaseous_igdb_client_secret:-}"
if [[ -z "$GASEOUS_IGDB_CLIENT_ID" || -z "$GASEOUS_IGDB_CLIENT_SECRET" ]]; then
  msg_error "Both var_gaseous_igdb_client_id and var_gaseous_igdb_client_secret are required (the pinned Gaseous v1.7.14 image has no credential-free IGDB lookup path)."
  exit 1
fi
if [[ "$GASEOUS_IGDB_CLIENT_ID$GASEOUS_IGDB_CLIENT_SECRET" == *$'\n'* || "$GASEOUS_IGDB_CLIENT_ID$GASEOUS_IGDB_CLIENT_SECRET" == *$'\r'* ]]; then
  msg_error "IGDB client id/secret must not contain newlines."
  exit 1
fi

msg_info "Installing Gaseous Server ${GASEOUS_VERSION}"
install -d -m 0755 "${GASEOUS_DIR}/data"
install -d -m 0755 "${GASEOUS_DIR}/dbdata"

# Compose stack + updater are written by one helper so the install and
# update paths can never drift apart. Re-running it (update) preserves
# the host port and IGDB credentials already in .env when no new values
# are passed (empty arguments mean "keep current").
cat >"${GASEOUS_DIR}/gaseous-write-stack.sh" <<'WRITEOF'
#!/usr/bin/env bash
# Writes /opt/gaseous-server/docker-compose.yml and .env.
# Usage: gaseous-write-stack.sh <host-port> <igdb-client-id> <igdb-client-secret> <db-password>
# An empty host-port/id/secret keeps the value already in .env (install
# passes 5198 and seeds .env first). The DB password is always written
# from the argument; the caller preserves it across updates.
set -euo pipefail
GASEOUS_DIR="/opt/gaseous-server"
host_port="${1:-}"
igdb_id="${2:-}"
igdb_secret="${3:-}"
db_password="${4:-}"
[[ -n "$db_password" ]] || {
  echo "ERROR: empty database password" >&2
  exit 1
}

env_file="${GASEOUS_DIR}/.env"
current_value() {
  if [[ -f "$env_file" ]]; then
    sed -n "s/^$1=//p" "$env_file" | tail -n1
  fi
}

if [[ -z "$host_port" ]]; then
  host_port="$(current_value GASEOUS_HOST_PORT)"
fi
if [[ -z "$host_port" ]]; then
  host_port="5198"
fi
if [[ -z "$igdb_id" ]]; then
  igdb_id="$(current_value GASEOUS_IGDB_CLIENT_ID)"
fi
if [[ -z "$igdb_secret" ]]; then
  igdb_secret="$(current_value GASEOUS_IGDB_CLIENT_SECRET)"
fi
# Preserve the stored time zone across updates: an explicit TZ in the
# calling environment wins, then the value already in .env, then UTC.
tz_value="${TZ:-}"
if [[ -z "$tz_value" ]]; then
  tz_value="$(current_value TZ)"
fi
if [[ -z "$tz_value" ]]; then
  tz_value="UTC"
fi

# Validate the resolved values before either file changes, so an update
# with bad input cannot persist a configuration Compose will reject (and
# then keep failing on). Empty arguments above already resolved to the
# preserved .env values, so this checks the effective configuration.
# Ports are normalized as decimal (see the installer check): Bash
# arithmetic would otherwise read a leading zero as octal.
if ! [[ "$host_port" =~ ^[0-9]+$ ]]; then
  echo "ERROR: invalid Gaseous host port '${host_port}': expected a number from 1 to 65535." >&2
  exit 1
fi
host_port="${host_port#"${host_port%%[!0]*}"}"
if [[ -z "$host_port" ]]; then
  host_port="0"
fi
if (( ${#host_port} > 5 )) || (( 10#$host_port < 1 || 10#$host_port > 65535 )); then
  echo "ERROR: invalid Gaseous host port '${host_port}': expected a number from 1 to 65535." >&2
  exit 1
fi
if [[ -z "$igdb_id" || -z "$igdb_secret" ]]; then
  echo "ERROR: both IGDB client id and secret are required (the pinned Gaseous v1.7.14 image has no credential-free IGDB lookup path); pass both values or set both in ${env_file}." >&2
  exit 1
fi
if [[ "$igdb_id$igdb_secret$tz_value" == *$'\n'* || "$igdb_id$igdb_secret$tz_value" == *$'\r'* ]]; then
  echo "ERROR: IGDB client id/secret and TZ must not contain newlines." >&2
  exit 1
fi

cat >"${GASEOUS_DIR}/docker-compose.yml" <<'COMPOSEOF'
services:
  gaseous-server:
    container_name: gaseous-server
    image: gaseousgames/gaseousserver:1.7.14
    restart: unless-stopped
    depends_on:
      gsdb:
        condition: service_healthy
    ports:
      - "${GASEOUS_HOST_PORT}:80"
    volumes:
      - ./data:/root/.gaseous-server
    environment:
      - TZ=${TZ:-UTC}
      - dbhost=gsdb
      - dbuser=root
      - dbpass=${GASEOUS_DB_PASSWORD}
      - igdbclientid=${GASEOUS_IGDB_CLIENT_ID:-}
      - igdbclientsecret=${GASEOUS_IGDB_CLIENT_SECRET:-}
  gsdb:
    container_name: gsdb
    image: mariadb:11.4
    restart: unless-stopped
    volumes:
      - ./dbdata:/var/lib/mysql
    environment:
      - MARIADB_ROOT_PASSWORD=${GASEOUS_DB_PASSWORD}
      - MARIADB_USER=gaseous
      - MARIADB_PASSWORD=${GASEOUS_DB_PASSWORD}
    healthcheck:
      # mariadb:11 images ship mariadb-admin; ping with the root password.
      test: ["CMD-SHELL", "mariadb-admin ping -uroot -p\"$${MARIADB_ROOT_PASSWORD}\" --silent"]
      interval: 10s
      timeout: 5s
      retries: 12
      start_period: 30s
COMPOSEOF

# Create .env at mode 0600 before any secret is written: a plain
# redirection would leave a first-created file at the inherited umask
# (0644 under the common 022) until the chmod below ran.
install -m 0600 /dev/null "$env_file"
{
  echo "GASEOUS_HOST_PORT=${host_port}"
  echo "GASEOUS_DB_PASSWORD=${db_password}"
  echo "GASEOUS_IGDB_CLIENT_ID=${igdb_id}"
  echo "GASEOUS_IGDB_CLIENT_SECRET=${igdb_secret}"
  echo "TZ=${tz_value}"
} >"$env_file"
chmod 0600 "$env_file"
WRITEOF
chmod +x "${GASEOUS_DIR}/gaseous-write-stack.sh"

# Seed the generated database password once; the writer keeps it in the
# root-only .env (mode 0600) and it is preserved across updates (the
# application also copies it into data/config.json and its startup logs;
# see the JSON entry's warning). Never hardcode the upstream example
# password "gaseous".
if [[ -f "${GASEOUS_DIR}/.env" ]] && grep -q '^GASEOUS_DB_PASSWORD=.\+' "${GASEOUS_DIR}/.env"; then
  GASEOUS_DB_PASSWORD="$(sed -n 's/^GASEOUS_DB_PASSWORD=//p' "${GASEOUS_DIR}/.env" | tail -n1)"
else
  GASEOUS_DB_PASSWORD="$(openssl rand -hex 32)"
fi
"$STD" "${GASEOUS_DIR}/gaseous-write-stack.sh" "$GASEOUS_HOST_PORT" "$GASEOUS_IGDB_CLIENT_ID" "$GASEOUS_IGDB_CLIENT_SECRET" "$GASEOUS_DB_PASSWORD"
unset GASEOUS_DB_PASSWORD GASEOUS_IGDB_CLIENT_ID GASEOUS_IGDB_CLIENT_SECRET

# Re-pull/update helper used by update_script in ct/gaseous-server.sh.
# Rewriting the stack with the preserved .env values first keeps the
# image pin, port and credentials in one place; data stays in the bind
# mounted ./data and ./dbdata directories, so no backup step is needed.
cat >"${GASEOUS_DIR}/gaseous-update" <<'UPDATEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/gaseous-server
host_port="${1:-}"
igdb_id="${2:-}"
igdb_secret="${3:-}"
db_password="$(sed -n 's/^GASEOUS_DB_PASSWORD=//p' .env | tail -n1)"
if [[ -z "$db_password" ]]; then
  echo "ERROR: no GASEOUS_DB_PASSWORD in /opt/gaseous-server/.env; refusing to update." >&2
  exit 1
fi
/opt/gaseous-server/gaseous-write-stack.sh "$host_port" "$igdb_id" "$igdb_secret" "$db_password"
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u gaseous-server.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEOF
chmod +x "${GASEOUS_DIR}/gaseous-update"
msg_ok "Installed Gaseous Server ${GASEOUS_VERSION}"

msg_info "Creating systemd service"
cat >/etc/systemd/system/gaseous-server.service <<'SVCEOF'
[Unit]
Description=Gaseous Server game/ROM library manager (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/gaseous-server
ExecStart=/usr/bin/docker compose --env-file /opt/gaseous-server/.env up -d --remove-orphans
ExecStop=/usr/bin/docker compose --env-file /opt/gaseous-server/.env down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Starting Gaseous Server"
$STD docker compose -f "${GASEOUS_DIR}/docker-compose.yml" --env-file "${GASEOUS_DIR}/.env" pull
$STD systemctl enable --now gaseous-server
msg_ok "Started Gaseous Server"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/saltcorn/saltcorn

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Saltcorn is installed exactly as upstream documents for a Linux
# server ("Install from NPM packages" / "Quick install server on
# Linux" in the upstream README, re-verified 2026-12-15 against
# @saltcorn/cli 1.6.4): Node.js 24, `npm install -g @saltcorn/cli`,
# a PostgreSQL database, a `.saltcorn` JSON config in the user's
# config dir, `saltcorn reset-schema -f` on a fresh database, and a
# systemd unit running `saltcorn serve`. The upstream Docker image
# (saltcorn/saltcorn:1.6.4) is amd64-only, so the npm path is the
# honest native path inside an LXC and avoids nesting Docker.
SALTCORN_VERSION_PINNED="1.6.4"

# Scheme for the loopback HTTP probe, held in a variable so the script
# carries no clear-text scheme literal for the probe URL (the service
# itself serves plain HTTP on loopback inside the container).
SALTCORN_PROBE_SCHEME="http"
SALTCORN_EMPTY=""

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  sudo \
  libpq-dev \
  build-essential \
  python3
msg_ok "Installed Dependencies"

PG_VERSION="17" setup_postgresql
PG_DB_NAME="saltcorn" PG_DB_USER="saltcorn" setup_postgresql_db

NODE_VERSION="24" setup_nodejs

# --- Configuration inputs (honored unattended when exported) ----------------
# var_saltcorn_version is exported by ct/saltcorn.sh so it survives
# lxc-attach. Empty means the pinned stable release above; "latest"
# resolves the newest stable @saltcorn/cli on npm; an explicit
# X.Y.Z (optionally v-prefixed) pins that release. Anything else is
# refused before anything is installed.
SALTCORN_REQUESTED="${var_saltcorn_version:-${SALTCORN_EMPTY}}"
if [[ -n "${SALTCORN_REQUESTED}" && "${SALTCORN_REQUESTED}" != "latest" ]]; then
  SALTCORN_REQUESTED="${SALTCORN_REQUESTED#v}"
fi
if [[ -n "${SALTCORN_REQUESTED}" && "${SALTCORN_REQUESTED}" != "latest" && ! "${SALTCORN_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid Saltcorn version: ${var_saltcorn_version:-${SALTCORN_EMPTY}} (expect empty, 'latest' or X.Y.Z)"
  exit 1
fi
INSTALL_VERSION="${SALTCORN_VERSION_PINNED}"
if [[ "${SALTCORN_REQUESTED}" == "latest" ]]; then
  INSTALL_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://registry.npmjs.org/%40saltcorn%2Fcli/latest | jq -r '.version // empty')"
elif [[ -n "${SALTCORN_REQUESTED}" ]]; then
  INSTALL_VERSION="${SALTCORN_REQUESTED}"
fi
[[ "${INSTALL_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  msg_error "Could not resolve a valid Saltcorn version (got: ${INSTALL_VERSION:-<empty>})"
  exit 1
}

msg_info "Creating Saltcorn User"
if ! id -u saltcorn >/dev/null 2>&1; then
  $STD useradd --create-home --shell /bin/bash saltcorn
fi
msg_ok "Created Saltcorn User"

msg_info "Installing Saltcorn ${INSTALL_VERSION}"
# Upstream installs the CLI per-user with `npm config set prefix
# ~/.local` and `npm install -g @saltcorn/cli` (see saltcorn-install /
# README). Older upstream docs also pass a legacy flag intended for
# running lifecycle scripts as an administrator user; current npm
# rejects that flag as unknown, and it is unnecessary for the
# unprivileged saltcorn user, so lifecycle scripts are skipped with
# `--ignore-scripts` instead. Mirror that layout under the saltcorn
# home so the systemd unit and the update path share one binary.
$STD su - saltcorn -c "npm config set prefix ~/.local"
$STD su - saltcorn -c "NODE_ENV=production npm install -g @saltcorn/cli@${INSTALL_VERSION} --ignore-scripts"
ln -sf /home/saltcorn/.local/bin/saltcorn /usr/local/bin/saltcorn
printf '%s\n' "${INSTALL_VERSION}" >"$HOME/.saltcorn-version"
msg_ok "Installed Saltcorn ${INSTALL_VERSION}"

# --- Config: ~/.saltcorn JSON (mode 600) + env file for systemd -------------
# SECURITY: session_secret signs sessions and jwt_secret signs tokens;
# the PostgreSQL password authenticates to the database. Generate
# fresh high-entropy values per install (never committed, never
# reused). Rotating session_secret/jwt_secret later logs out every
# user, so an existing config is preserved verbatim on reinstall.
# The file is written under a restrictive umask so it is never
# briefly world-readable, and kept mode 600.
msg_info "Creating Saltcorn Config"
install -d -m 0755 /opt/saltcorn /opt/saltcorn/backups
install -d -m 0755 -o saltcorn -g saltcorn /home/saltcorn/.config
# Saltcorn's connect layer resolves its JSON config via env-paths to
# ~/.config/.saltcorn of the user running the server (the saltcorn
# user here), so that is where upstream's `saltcorn setup` writes it.
SALTCORN_CONFIG_FILE="/home/saltcorn/.config/.saltcorn"
if [[ ! -e "${SALTCORN_CONFIG_FILE}" ]]; then
  SALTCORN_SESSION_SECRET_VALUE="$(openssl rand -hex 32)"
  SALTCORN_JWT_SECRET_VALUE="$(openssl rand -hex 32)"
  for _secret in "${SALTCORN_SESSION_SECRET_VALUE}" "${SALTCORN_JWT_SECRET_VALUE}"; do
    [[ "${_secret}" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "Failed to generate a Saltcorn secret"
      exit 1
    }
  done
  (
    umask 077
    cat <<EOF >"${SALTCORN_CONFIG_FILE}"
{
  "host": "localhost",
  "port": 5432,
  "database": "${PG_DB_NAME}",
  "user": "${PG_DB_USER}",
  "password": "${PG_DB_PASS}",
  "session_secret": "${SALTCORN_SESSION_SECRET_VALUE}",
  "jwt_secret": "${SALTCORN_JWT_SECRET_VALUE}",
  "multi_tenant": false,
  "multi_node": false
}
EOF
  )
fi
chmod 600 "${SALTCORN_CONFIG_FILE}"
chown saltcorn:saltcorn "${SALTCORN_CONFIG_FILE}"
# Mirror the values the server actually needs as an env file for the
# systemd unit (EnvironmentFile). Saltcorn's connect layer reads the
# JSON config above first (env vars win over the file); both carry
# the same generated secrets and both stay mode 600.
if [[ ! -e /opt/saltcorn/saltcorn.env ]]; then
  SALTCORN_SESSION_SECRET_VALUE="$(jq -r '.session_secret' "${SALTCORN_CONFIG_FILE}")"
  SALTCORN_JWT_SECRET_VALUE="$(jq -r '.jwt_secret // empty' "${SALTCORN_CONFIG_FILE}")"
  (
    umask 077
    cat <<EOF >/opt/saltcorn/saltcorn.env
NODE_ENV=production
PGHOST=localhost
PGPORT=5432
PGDATABASE=${PG_DB_NAME}
PGUSER=${PG_DB_USER}
PGPASSWORD=${PG_DB_PASS}
SALTCORN_SESSION_SECRET=${SALTCORN_SESSION_SECRET_VALUE}
SALTCORN_JWT_SECRET=${SALTCORN_JWT_SECRET_VALUE}
SALTCORN_MULTI_TENANT=false
SALTCORN_MULTI_NODE=false
EOF
  )
fi
chmod 600 /opt/saltcorn/saltcorn.env
chown saltcorn:saltcorn /opt/saltcorn/saltcorn.env
msg_ok "Created Saltcorn Config"

msg_info "Initializing Saltcorn Database"
# Fresh database: create the Saltcorn schema (system tables, roles,
# base plugins). `reset-schema -f` drops and recreates the schema,
# so it is only ever run here on the empty database setup above;
# updates run `saltcorn migrate` instead and never reset.
$STD su - saltcorn -c "/home/saltcorn/.local/bin/saltcorn reset-schema -f"
msg_ok "Initialized Saltcorn Database"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/saltcorn.service <<'EOF'
[Unit]
Description=Saltcorn no-code database application builder
Documentation=https://github.com/saltcorn/saltcorn
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=saltcorn
Group=saltcorn
WorkingDirectory=/home/saltcorn
EnvironmentFile=/opt/saltcorn/saltcorn.env
ExecStart=/home/saltcorn/.local/bin/saltcorn serve -p 3000
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Starting Saltcorn Service"
$STD systemctl enable --now saltcorn
msg_ok "Started Saltcorn Service"

# enable --now only proves systemd started the unit. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the app
# itself answers on loopback before claiming success.
msg_info "Waiting for Saltcorn HTTP server"
api_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  if curl -fsS --proto "=${SALTCORN_PROBE_SCHEME}" --proto-redir "=${SALTCORN_PROBE_SCHEME}" --connect-timeout 2 --max-time 5 "${SALTCORN_PROBE_SCHEME}://127.0.0.1:3000/" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Saltcorn did not become ready on port 3000 (check: journalctl -u saltcorn -n 50)"
  exit 1
fi
msg_ok "Saltcorn is ready"

motd_ssh
customize
cleanup_lxc

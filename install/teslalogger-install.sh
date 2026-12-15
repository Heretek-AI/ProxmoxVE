#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bassmaster187/TeslaLogger

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# TeslaLogger's canonical deployment is the Docker Compose stack on the
# upstream NET8 branch (docker_setup.md: download .env and
# docker-compose.yml from NET8, "docker compose pull", "docker compose
# up -d"). The stack itself runs the .NET application
# (bassmaster187/teslalogger), MariaDB 10.4.7, a Grafana image and a PHP
# webserver image, plus Watchtower for image updates. There is no
# documented standalone "dotnet publish" server install, so this installer
# deploys that documented stack inside the LXC with Docker.
#
# Pin the exact upstream stack files by hash (verified live against the
# NET8 branch). Re-verify before bumping:
#   curl -fsSL https://raw.githubusercontent.com/bassmaster187/TeslaLogger/NET8/docker-compose.yml | sha256sum
#   curl -fsSL https://raw.githubusercontent.com/bassmaster187/TeslaLogger/NET8/.env | sha256sum
TESLALOGGER_DIR="/opt/teslalogger"
TESLALOGGER_COMPOSE_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/NET8/docker-compose.yml"
TESLALOGGER_COMPOSE_SHA256="c9555ba59051ec6a41c6a8adc64a030c1b7e1beb619b352e67224f863504cc26"
TESLALOGGER_ENV_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/NET8/.env"
TESLALOGGER_ENV_SHA256="cf55258a79a449c86a0f4fd1e958ed609621e83b49e8e133b239537d5802599b"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from the core functions loaded
# above) adds that repository, refreshes apt and installs the packages
# itself; it also enables and starts docker.
setup_docker

msg_info "Creating TeslaLogger Directories"
install -d -m 0755 \
  "${TESLALOGGER_DIR}" \
  "${TESLALOGGER_DIR}/backup" \
  "${TESLALOGGER_DIR}/mysql" \
  "${TESLALOGGER_DIR}/invoices"
# Upstream's Docker setup creates backup/, mysql/ and invoices/ with mode
# 0777 and the NET8 compose binds them into the app and MariaDB
# containers; both run as root inside the container (which maps to an
# unprivileged UID in this LXC), so they must stay writable there.
chmod 0777 \
  "${TESLALOGGER_DIR}/backup" \
  "${TESLALOGGER_DIR}/mysql" \
  "${TESLALOGGER_DIR}/invoices"
msg_ok "Created TeslaLogger Directories"

msg_info "Creating TeslaLogger Updater"
# Used by update_script in ct/teslalogger.sh (/usr/bin/update). It
# downloads and hash-verifies the upstream stack files and pulls the new
# images BEFORE the running stack is touched, then swaps the files in
# and recreates the stack. Any failure after the point of no return
# restores the previous compose/.env pair and restarts the service, so a
# failed update never leaves a previously working install offline.
# Data (mysql/, backup/, invoices/) and the named volumes are preserved.
cat >"${TESLALOGGER_DIR}/teslalogger-update" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail

TESLALOGGER_DIR="/opt/teslalogger"
COMPOSE_FILE="${TESLALOGGER_DIR}/docker-compose.yml"
ENV_FILE="${TESLALOGGER_DIR}/.env"
COMPOSE_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/NET8/docker-compose.yml"
COMPOSE_SHA256="c9555ba59051ec6a41c6a8adc64a030c1b7e1beb619b352e67224f863504cc26"
ENV_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/NET8/.env"
ENV_SHA256="cf55258a79a449c86a0f4fd1e958ed609621e83b49e8e133b239537d5802599b"

cd "${TESLALOGGER_DIR}"

# Preserve an intentionally stopped service across the update.
was_active=1
if ! systemctl is-active --quiet teslalogger 2>/dev/null; then
  was_active=0
fi

restore_previous() {
  printf 'teslalogger-update: failed; restoring the previous configuration.\n' >&2
  cp "${TESLALOGGER_DIR}/.docker-compose.yml.bak" "${COMPOSE_FILE}" 2>/dev/null || true
  cp "${TESLALOGGER_DIR}/.env.bak" "${ENV_FILE}" 2>/dev/null || true
  if [[ "${was_active}" -eq 1 ]]; then
    systemctl start teslalogger 2>/dev/null \
      || printf 'teslalogger-update: WARNING: failed to restart teslalogger with the previous configuration; check: journalctl -u teslalogger\n' >&2
  fi
}

trap restore_previous ERR

# 1. Download and verify the candidate stack files.
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 120 -o "${tmpdir}/docker-compose.yml" "${COMPOSE_URL}"
echo "${COMPOSE_SHA256}  ${tmpdir}/docker-compose.yml" | sha256sum -c --quiet - || {
  echo "ERROR: downloaded docker-compose.yml failed SHA-256 verification; refusing to update" >&2
  exit 1
}
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 120 -o "${tmpdir}/.env.new" "${ENV_URL}"
echo "${ENV_SHA256}  ${tmpdir}/.env.new" | sha256sum -c --quiet - || {
  echo "ERROR: downloaded .env failed SHA-256 verification; refusing to update" >&2
  exit 1
}

# 2. Validate the candidate compose file before deploying it.
docker compose -f "${tmpdir}/docker-compose.yml" --env-file "${tmpdir}/.env.new" config >/dev/null

# 3. Back up the live configuration for rollback.
cp "${COMPOSE_FILE}" "${TESLALOGGER_DIR}/.docker-compose.yml.bak"
if [[ -f "${ENV_FILE}" ]]; then
  cp "${ENV_FILE}" "${TESLALOGGER_DIR}/.env.bak"
else
  : >"${TESLALOGGER_DIR}/.env.bak"
fi

# 4. Pull the new images while the current stack is still running.
docker compose -f "${tmpdir}/docker-compose.yml" --env-file "${tmpdir}/.env.new" pull

# 5. Point of no return: swap in the verified files (keep the operator's
# .env edits — APPDATA_PATH, ports, timezone, Watchtower token — if one
# already exists) and recreate the stack.
cp "${tmpdir}/docker-compose.yml" "${COMPOSE_FILE}"
if [[ ! -f "${ENV_FILE}" ]]; then
  cp "${tmpdir}/.env.new" "${ENV_FILE}"
fi
if [[ "${was_active}" -eq 1 ]]; then
  systemctl restart teslalogger
else
  docker compose up -d --remove-orphans
fi

# The candidate is live; drop the rollback backups and the ERR trap.
trap - ERR
rm -f "${TESLALOGGER_DIR}/.docker-compose.yml.bak" "${TESLALOGGER_DIR}/.env.bak"
printf 'TeslaLogger stack updated (compose file refreshed from upstream NET8; data and settings preserved).\n'
UPDATEEOF
chmod 0755 "${TESLALOGGER_DIR}/teslalogger-update"
msg_ok "Created TeslaLogger Updater"

msg_info "Installing TeslaLogger ${TESLALOGGER_DIR}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 120 -o "${TESLALOGGER_DIR}/docker-compose.yml.tmp" \
  "${TESLALOGGER_COMPOSE_URL}"
if ! echo "${TESLALOGGER_COMPOSE_SHA256}  ${TESLALOGGER_DIR}/docker-compose.yml.tmp" | sha256sum -c --quiet -; then
  msg_error "Downloaded docker-compose.yml failed SHA-256 verification; refusing to install."
  rm -f "${TESLALOGGER_DIR}/docker-compose.yml.tmp"
  exit 1
fi
mv "${TESLALOGGER_DIR}/docker-compose.yml.tmp" "${TESLALOGGER_DIR}/docker-compose.yml"

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 120 -o "${TESLALOGGER_DIR}/.env.tmp" \
  "${TESLALOGGER_ENV_URL}"
if ! echo "${TESLALOGGER_ENV_SHA256}  ${TESLALOGGER_DIR}/.env.tmp" | sha256sum -c --quiet -; then
  msg_error "Downloaded .env failed SHA-256 verification; refusing to install."
  rm -f "${TESLALOGGER_DIR}/.env.tmp"
  exit 1
fi
mv "${TESLALOGGER_DIR}/.env.tmp" "${TESLALOGGER_DIR}/.env"
chmod 0644 "${TESLALOGGER_DIR}/docker-compose.yml" "${TESLALOGGER_DIR}/.env"
msg_ok "Installed TeslaLogger stack files"

msg_info "Creating TeslaLogger Service"
cat >/etc/systemd/system/teslalogger.service <<'SVCEOF'
[Unit]
Description=TeslaLogger (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/teslalogger
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created TeslaLogger Service"

msg_info "Pulling TeslaLogger Images"
cd "${TESLALOGGER_DIR}" || exit 1
$STD docker compose pull
msg_ok "Pulled TeslaLogger Images"

msg_info "Starting TeslaLogger"
$STD systemctl enable --now teslalogger
msg_ok "Started TeslaLogger"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/oblien/openship

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection, so this file keeps only the COMMUNITY_SCRIPTS_URL default and
# loads that guest contract; the host-side build.func loads must not be
# sourced inside the guest (same exception as install/ztnet-install.sh).
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# --- OpenShip version --------------------------------------------------------
# Pinned to upstream v2.1.1 (2026-12-14, verified live against the GitHub
# release assets and the ghcr.io/oblien image tags). An operator override
# (var_openship_version) is structure-checked below but cannot be
# hash-pinned ahead of its release, and says so.
OPENSHIP_PINNED_VERSION="2.1.1"
OPENSHIP_PINNED_CLI_FILENAME="openship-cli-v2.1.1.tar.gz"
OPENSHIP_PINNED_CLI_SHA256="745026b563618da2465f6fc81ab11c5b15b792eb390b22fba6359e3808fc813c"
OPENSHIP_VERSION_VALUE="${var_openship_version:-${OPENSHIP_PINNED_VERSION}}"
if [[ ! "${OPENSHIP_VERSION_VALUE}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_openship_version: ${OPENSHIP_VERSION_VALUE} (expected a release version such as 2.1.1, without the leading v)"
  exit 1
fi
OPENSHIP_CLI_FILENAME="openship-cli-v${OPENSHIP_VERSION_VALUE}.tar.gz"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  tar \
  openssh-server
msg_ok "Installed Dependencies"

# --- OpenShip public URL (discoverable LAN origin) ---------------------------
# The dashboard binds 0.0.0.0 behind --public-url, but login is rejected
# with 403 ORIGIN_REJECTED unless the browser origin is trusted. Default
# to this container's first IPv4 address on the dashboard port; override
# at create time with var_openship_public_url=<https://name-you-own...> when
# a reverse proxy or domain fronts the container (then also set
# TRUST_PROXY=true in ~/.openship/compose/.env and restart the stack).
OPENSHIP_PUBLIC_URL_VALUE="${var_openship_public_url:-}"
if [[ -z "${OPENSHIP_PUBLIC_URL_VALUE}" ]]; then
  OPENSHIP_PUBLIC_URL_VALUE="$(hostname -I | awk '{print $1}')"
fi
if [[ -z "${OPENSHIP_PUBLIC_URL_VALUE}" ]]; then
  msg_error "Could not determine this container's IP address; set var_openship_public_url to the URL operators will open and re-create."
  exit 1
fi
if [[ "${OPENSHIP_PUBLIC_URL_VALUE}" != *"://"* ]]; then
  OPENSHIP_PUBLIC_URL_VALUE="http://${OPENSHIP_PUBLIC_URL_VALUE}:3001"
fi
if [[ ! "${OPENSHIP_PUBLIC_URL_VALUE}" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]]; then
  msg_error "Invalid var_openship_public_url: ${OPENSHIP_PUBLIC_URL_VALUE} (expected http(s)://host[:port] with no path, query or credentials)"
  exit 1
fi

# --- First admin -------------------------------------------------------------
# Headless bootstrap (upstream's documented unattended path):
#   OPENSHIP_ADMIN_PASSWORD=... openship up --non-interactive
#     --admin-email ... --admin-name ... --domain-kind none
# The password is generated here (never committed), passed only through
# the environment (never argv), and stored mode 600 in /root/openship.creds
# with tracing off while it is in a variable, so it cannot leak into the
# build log. Re-running bootstrap is idempotent upstream (it resets the
# admin password), which is exactly what `openship update` relies on.
OPENSHIP_ADMIN_EMAIL="admin@openship.local"
OPENSHIP_ADMIN_NAME="Platform Admin"
OPENSHIP_ADMIN_PASSWORD_VALUE="$(openssl rand -hex 18)"
printf 'OpenShip first admin account (generated at install; store it safely, then delete this file):\n\nEmail: %s\nPassword: %s\nDashboard: %s\n' \
  "${OPENSHIP_ADMIN_EMAIL}" "${OPENSHIP_ADMIN_PASSWORD_VALUE}" "${OPENSHIP_PUBLIC_URL_VALUE}" >/root/openship.creds
chmod 0600 /root/openship.creds
unset OPENSHIP_ADMIN_PASSWORD_VALUE

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; OpenShip self-hosted mode is a Docker Compose stack and needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

# sshd is the Compose stack's host-control channel: upstream provisions an
# SSH key inside the api container and dials host.docker.internal:22 (this
# container itself) for host operations. Without sshd those operations
# refuse (ordinary deploys over the Docker socket still work), so enable
# the service now; upstream authorizes its key for root during `up`.
$STD systemctl enable -q --now ssh || $STD systemctl enable -q --now sshd || true

msg_info "Installing Node.js 22"
NODE_VERSION="22" NODE_MODULE="" setup_nodejs || {
  msg_error "Node.js 22 installation failed; the OpenShip CLI runs under Node >= 22"
  exit 1
}
msg_ok "Installed Node.js 22"

# --- OpenShip CLI payload ----------------------------------------------------
# Deterministic replay of upstream's get.openship.io installer steps 1-5
# (resolve tag, download + verify the .sha256 sidecar, extract to
# ~/.openship/cli/<tag>, atomic cli/current symlink, launcher, marker);
# upstream's pipe-to-sh is never executed. The pinned release is verified
# against its recorded SHA-256 before anything is installed; an operator
# override is verified against its published .sha256 sidecar instead.
msg_info "Installing OpenShip CLI ${OPENSHIP_VERSION_VALUE}"
OPENSHIP_CLI_DIR="/root/.openship/cli"
OPENSHIP_CLI_TARGET="${OPENSHIP_CLI_DIR}/v${OPENSHIP_VERSION_VALUE}"
OPENSHIP_CLI_DOWNLOAD_DIR="$(mktemp -d)"
OPENSHIP_CLI_ARCHIVE="${OPENSHIP_CLI_DOWNLOAD_DIR}/${OPENSHIP_CLI_FILENAME}"
OPENSHIP_CLI_URL="https://github.com/oblien/openship/releases/download/v${OPENSHIP_VERSION_VALUE}/${OPENSHIP_CLI_FILENAME}"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${OPENSHIP_CLI_ARCHIVE}" "${OPENSHIP_CLI_URL}"; then
  msg_error "Downloading ${OPENSHIP_CLI_FILENAME} failed; refusing to install an unverified CLI"
  exit 1
fi
if [[ "${OPENSHIP_VERSION_VALUE}" == "${OPENSHIP_PINNED_VERSION}" ]]; then
  if [[ "${OPENSHIP_CLI_FILENAME}" != "${OPENSHIP_PINNED_CLI_FILENAME}" ]] ||
    ! printf '%s  %s\n' "${OPENSHIP_PINNED_CLI_SHA256}" "${OPENSHIP_CLI_ARCHIVE}" | sha256sum -c --quiet -; then
    msg_error "SHA-256 verification failed for the pinned OpenShip CLI payload; refusing to install"
    exit 1
  fi
else
  msg_warn "var_openship_version overrides the pinned release; verifying the CLI payload against its published .sha256 sidecar only"
  OPENSHIP_CLI_EXPECTED=""
  if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${OPENSHIP_CLI_DOWNLOAD_DIR}/${OPENSHIP_CLI_FILENAME}.sha256" "${OPENSHIP_CLI_URL}.sha256"; then
    OPENSHIP_CLI_EXPECTED="$(awk '{print $1}' "${OPENSHIP_CLI_DOWNLOAD_DIR}/${OPENSHIP_CLI_FILENAME}.sha256" | head -n 1 || true)"
  fi
  if [[ ! "${OPENSHIP_CLI_EXPECTED}" =~ ^[0-9a-f]{64}$ ]] ||
    ! printf '%s  %s\n' "${OPENSHIP_CLI_EXPECTED}" "${OPENSHIP_CLI_ARCHIVE}" | sha256sum -c --quiet -; then
    msg_error "SHA-256 verification failed for OpenShip CLI ${OPENSHIP_VERSION_VALUE}; refusing to install"
    exit 1
  fi
fi
rm -rf "${OPENSHIP_CLI_TARGET}"
mkdir -p "${OPENSHIP_CLI_TARGET}"
if ! tar -xzf "${OPENSHIP_CLI_ARCHIVE}" -C "${OPENSHIP_CLI_TARGET}"; then
  msg_error "Extracting the OpenShip CLI payload failed; refusing to install"
  exit 1
fi
if [[ ! -f "${OPENSHIP_CLI_TARGET}/dist/index.js" ]]; then
  msg_error "OpenShip CLI payload extracted but dist/index.js is missing (bad tarball); refusing to install"
  exit 1
fi
: >"${OPENSHIP_CLI_TARGET}/.extracted"
rm -rf "${OPENSHIP_CLI_DIR}/current"
ln -s "v${OPENSHIP_VERSION_VALUE}" "${OPENSHIP_CLI_DIR}/current"
mkdir -p /root/.openship/bin
cat >/root/.openship/bin/openship <<'LAUNCHER_EOF'
#!/bin/sh
# Openship CLI launcher — runs the release-payload CLI under Node.
# Mirrors upstream get.openship.io (scripts/install.sh); upstream
# `openship update` may rewrite this file.
SELF="$0"
while [ -L "$SELF" ]; do
  _t="$(readlink "$SELF")"
  case "$_t" in /*) SELF="$_t" ;; *) SELF="$(dirname "$SELF")/$_t" ;; esac
done
BIN_DIR="$(cd "$(dirname "$SELF")" && pwd)"
HOME_DIR="$(dirname "$BIN_DIR")"
CLI="$HOME_DIR/cli/current/dist/index.js"
VENDORED_NODE="$HOME_DIR/runtime/current/bin/node"
if command -v node >/dev/null 2>&1 && node -e 'process.exit(+process.versions.node.split(".")[0]>=22?0:1)' 2>/dev/null; then
  exec node "$CLI" "$@"
elif [ -x "$VENDORED_NODE" ]; then
  exec "$VENDORED_NODE" "$CLI" "$@"
else
  echo "openship: no Node >= 22 found (system or vendored). Reinstall Node 22 or the OpenShip CLI." >&2
  exit 127
fi
LAUNCHER_EOF
chmod +x /root/.openship/bin/openship
ln -sf /root/.openship/bin/openship /usr/local/bin/openship
printf '{\n  "method": "tarball",\n  "tag": "v%s",\n  "launcher": "/root/.openship/bin/openship",\n  "runtime": "system"\n}\n' \
  "${OPENSHIP_VERSION_VALUE}" >/root/.openship/cli-install.json
rm -rf "${OPENSHIP_CLI_DOWNLOAD_DIR}"
msg_ok "Installed OpenShip CLI ${OPENSHIP_VERSION_VALUE}"

# --- OpenShip updater --------------------------------------------------------
# openship-update is the one path install and /usr/bin/update share
# (upstream's own `openship update`): it resolves the target release,
# downloads and checksum-verifies the CLI payload exactly like the
# install steps above, then re-runs upstream's headless
# `up --compose --non-interactive` with the flags recorded at install
# time. The generated ~/.openship/compose/.env (database password,
# BETTER_AUTH_SECRET, INTERNAL_TOKEN) and the Docker volumes are never
# rewritten, so existing data and encrypted env vars stay valid. The
# admin password is read back from /root/openship.creds only when that
# file still holds it; an operator who deleted it re-runs `up` manually
# or resets via `openship reset-admin-password`.
msg_info "Creating OpenShip Updater"
cat <<'UPDATER_EOF' >/usr/local/bin/openship-update
#!/usr/bin/env bash
# Usage: openship-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version=""
if [[ "${requested}" == "latest" ]]; then
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/oblien/openship/releases/latest \
    2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1 || true)"
  version="${tag#v}"
else
  version="${requested#v}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve an OpenShip release version from '${requested}'; refusing to update" >&2
  exit 1
}

cli_dir="/root/.openship/cli"
target="${cli_dir}/v${version}"
archive_name="openship-cli-v${version}.tar.gz"
download_dir="$(mktemp -d)"
trap 'rm -rf "${download_dir}"' EXIT
archive="${download_dir}/${archive_name}"
asset_url="https://github.com/oblien/openship/releases/download/v${version}/${archive_name}"

# The service must keep running against the old payload while the new
# one is fetched below; nothing here stops it before the swap.
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${archive}" "${asset_url}" || {
  echo "ERROR: downloading ${archive_name} failed; refusing to update" >&2
  exit 1
}
expected=""
if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  -o "${download_dir}/${archive_name}.sha256" "${asset_url}.sha256" 2>/dev/null; then
  expected="$(awk '{print $1}' "${download_dir}/${archive_name}.sha256" | head -n 1 || true)"
fi
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no valid .sha256 sidecar for ${archive_name}; refusing an unverified update" >&2
  exit 1
}
printf '%s  %s\n' "${expected}" "${archive}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${archive_name}; refusing to update" >&2
  exit 1
}
if [[ -d "${target}" && ! -f "${target}/dist/index.js" ]]; then
  echo "ERROR: stale partial CLI payload at ${target}; refusing to update" >&2
  exit 1
fi
if [[ ! -d "${target}" ]]; then
  mkdir -p "${target}"
  tar -xzf "${archive}" -C "${target}" || {
    echo "ERROR: extracting ${archive_name} failed; refusing to update" >&2
    exit 1
  }
  [[ -f "${target}/dist/index.js" ]] || {
    echo "ERROR: ${archive_name} extracted but dist/index.js is missing (bad tarball); refusing to update" >&2
    exit 1
  }
  : >"${target}/.extracted"
fi
rm -rf "${cli_dir}/current"
ln -s "v${version}" "${cli_dir}/current"
printf '{\n  "method": "tarball",\n  "tag": "v%s",\n  "launcher": "/root/.openship/bin/openship",\n  "runtime": "system"\n}\n' \
  "${version}" >/root/.openship/cli-install.json

creds_file="/root/openship.creds"
public_url=""
admin_password=""
if [[ -f "${creds_file}" ]]; then
  public_url="$(awk -F': ' '/^Dashboard: /{print $2; exit}' "${creds_file}" || true)"
  admin_password="$(awk -F': ' '/^Password: /{print $2; exit}' "${creds_file}" || true)"
fi
[[ "${public_url}" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ && -n "${admin_password}" ]] || {
  echo "ERROR: ${creds_file} no longer holds the dashboard URL and admin password; re-run 'openship up' manually or reset with 'openship reset-admin-password'" >&2
  exit 1
}

# Core traces with set -x under DEV_MODE_TRACE=true; its xtrace would
# print the expanded admin password. Keep tracing off while it is in
# the environment, restoring the prior state only after `up` returns.
update_trace_was_on=0
case "$-" in
  *x*) update_trace_was_on=1 ;;
esac
set +x
up_rc=0
OPENSHIP_ADMIN_PASSWORD="${admin_password}" /root/.openship/bin/openship up \
  --compose \
  --non-interactive \
  --admin-email admin@openship.local \
  --admin-name "Platform Admin" \
  --domain-kind none \
  --edge cancel \
  --public-url "${public_url}" || up_rc=$?
unset OPENSHIP_ADMIN_PASSWORD || true
if [[ "${update_trace_was_on}" -eq 1 ]]; then
  set -x
fi
[[ "${up_rc}" -eq 0 ]] || {
  echo "ERROR: 'openship up' failed during update to ${version}; see docker compose -f /root/.openship/compose/docker-compose.yml logs and `openship doctor`" >&2
  exit 1
}

# Wait (bounded) for the dashboard login page upstream's own Compose
# healthcheck probes, so a failed update is reported as failed instead
# of "up to date" while postgres/redis are still starting.
ready_ok=0
for _attempt in $(seq 1 90); do
  if curl -fsS --max-time 2 -o /dev/null http://127.0.0.1:3001/login 2>/dev/null &&
    docker compose -f /root/.openship/compose/docker-compose.yml --env-file /root/.openship/compose/.env \
      exec -T api node -e "fetch('http://127.0.0.1:4000/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" \
      >/dev/null 2>&1; then
    ready_ok=1
    break
  fi
  sleep 2
done
[[ "${ready_ok}" -eq 1 ]] || {
  echo "ERROR: OpenShip ${version} did not become ready within 180s; see docker compose -f /root/.openship/compose/docker-compose.yml logs and `openship doctor`" >&2
  exit 1
}
echo "Updated OpenShip to ${version}"
UPDATER_EOF
chmod +x /usr/local/bin/openship-update
msg_ok "Created OpenShip Updater"

# --- OpenShip Compose stack --------------------------------------------------
# Upstream's documented self-hosted server path, driven headlessly:
# `openship up` on Linux with Docker installs the Compose stack
# (Postgres + Redis + api + dashboard + OpenResty edge on :80/:443 from
# the published ghcr.io/oblien images), generates the compose .env
# secrets under ~/.openship/compose/, and bootstraps the first admin.
# This container is privileged (see ct/openship.sh) because the api
# mounts the in-LXC Docker socket; host control stays enabled, so
# upstream provisions its SSH key for root in this container (sshd was
# enabled above). --edge cancel keeps a foreign :80/:443 occupant
# untouched; the bundled edge binds those ports in this container.
msg_info "Starting OpenShip (Compose stack, patience)"
OPENSHIP_INSTALL_TRACE_WAS_ON=0
case "$-" in
*x*) OPENSHIP_INSTALL_TRACE_WAS_ON=1 ;;
esac
set +x
OPENSHIP_ADMIN_PASSWORD_VALUE="$(awk -F': ' '/^Password: /{print $2; exit}' /root/openship.creds || true)"
if [[ -z "${OPENSHIP_ADMIN_PASSWORD_VALUE}" ]]; then
  if [[ "${OPENSHIP_INSTALL_TRACE_WAS_ON}" -eq 1 ]]; then
    set -x
  fi
  msg_error "Could not read back the generated admin password from /root/openship.creds; refusing to start OpenShip"
  exit 1
fi
export OPENSHIP_ADMIN_PASSWORD="${OPENSHIP_ADMIN_PASSWORD_VALUE}"
unset OPENSHIP_ADMIN_PASSWORD_VALUE
if ! /root/.openship/bin/openship up \
  --compose \
  --non-interactive \
  --admin-email "${OPENSHIP_ADMIN_EMAIL}" \
  --admin-name "${OPENSHIP_ADMIN_NAME}" \
  --domain-kind none \
  --edge cancel \
  --public-url "${OPENSHIP_PUBLIC_URL_VALUE}"; then
  unset OPENSHIP_ADMIN_PASSWORD
  if [[ "${OPENSHIP_INSTALL_TRACE_WAS_ON}" -eq 1 ]]; then
    set -x
  fi
  msg_error "OpenShip headless install failed; see docker compose -f /root/.openship/compose/docker-compose.yml logs and `openship doctor` (re-run: openship up)"
  exit 1
fi
unset OPENSHIP_ADMIN_PASSWORD
if [[ "${OPENSHIP_INSTALL_TRACE_WAS_ON}" -eq 1 ]]; then
  set -x
fi
msg_ok "Started OpenShip"

# The api auto-migrates Postgres on boot and only then serves
# :4000/api/health; the dashboard login page is upstream's Compose
# healthcheck target. Wait (bounded) for both before reporting
# success; the stack containers keep restarting (unless-stopped) if this times out.
msg_info "Waiting for OpenShip readiness"
OPENSHIP_READY_OK=0
for _attempt in $(seq 1 90); do
  if curl -fsS --max-time 2 -o /dev/null http://127.0.0.1:3001/login 2>/dev/null &&
    docker compose -f /root/.openship/compose/docker-compose.yml --env-file /root/.openship/compose/.env \
      exec -T api node -e "fetch('http://127.0.0.1:4000/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" \
      >/dev/null 2>&1; then
    OPENSHIP_READY_OK=1
    break
  fi
  if ! docker compose -f /root/.openship/compose/docker-compose.yml --env-file /root/.openship/compose/.env \
      ps --status running >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
if [[ "${OPENSHIP_READY_OK}" != "1" ]]; then
  msg_warn "OpenShip did not become ready within 180s (dashboard :3001/login or api :4000/api/health); it keeps starting in the background — check `openship doctor` and docker compose -f /root/.openship/compose/docker-compose.yml logs"
fi
msg_ok "OpenShip readiness probe finished"

motd_ssh
customize
cleanup_lxc

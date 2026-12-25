#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/getsentry/self-hosted

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Sentry self-hosted is published by upstream only as the
# getsentry/self-hosted Docker Compose deployment: a 53-service stack
# (web/worker consumers, postgres+pgbouncer, redis, kafka, clickhouse,
# snuba consumers, relay, symbolicator, taskbroker, vroom, seaweedfs,
# nginx, ...) driven by upstream's ./install.sh, which builds/pulls the
# images, migrates the database and bootstraps snuba/clickhouse
# (re-verified 2026-12-15 against getsentry/self-hosted 26.11.0:
# install.sh, install/_min-requirements.sh, install/parse-cli.sh,
# docker-compose.yml, .env). There is no trimmed variant here: this
# installer deploys the complete upstream feature-complete profile
# exactly as shipped — not the reduced errors-only profile — with every
# release pinned and checksum-verified before anything runs.
#
# Sizing is honest, not aspirational: upstream's hard floors are 4 CPU
# cores and 14000 MB RAM available to Docker (16 GB host RAM with
# overhead, per install/_min-requirements.sh); errors-only would lower
# them to 2 CPU / 7000 MB but drops feature-complete services. This LXC
# defaults to 4 CPU / 16 GB / 60 GB (ct/sentry.sh). Below the floors
# upstream's own installer refuses to run, so the defaults never
# silently undersize the container.
SENTRY_DIR="/opt/sentry"
SENTRY_PINNED_VERSION="26.11.0"
# SHA-256 of the codeload release tarball for the pinned tag
# (https://codeload.github.com/getsentry/self-hosted/tar.gz/refs/tags/26.11.0),
# recorded at install time and verified before first use. Upstream
# publishes no checksum file for the self-hosted repo, so this recorded
# digest is the pin — re-verify it against a fresh download before
# bumping SENTRY_PINNED_VERSION. A non-pinned override version is
# verified against the checksum recorded next to the installed release
# (/root/.sentry-pin); if neither pin exists the install refuses.
SENTRY_PINNED_SHA256="d731ca53c13c0510b7d301ee2c1d504a0b3d6f18ad818b9c76135bd08deb5d95" # gitleaks:allow

CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  docker-compose-v2 \
  jq \
  openssl \
  tar
msg_ok "Installed Dependencies"

# --- Sentry bind address -----------------------------------------------------
# SENTRY_BIND is the port (or IP:port) the upstream nginx service
# publishes on the host (docker-compose.yml: "$SENTRY_BIND:80/tcp",
# default 9000 in upstream's .env). Default 9000 avoids colliding with
# any host service on 80/443 in this LXC; override at create time with
# var_sentry_bind=<port> or <ip:port> (e.g. a reverse-proxy upstream
# port). An IP bind is validated strictly so it can never smuggle
# shell or Compose syntax into .env.
SENTRY_BIND="${var_sentry_bind:-9000}"
if [[ ! "${SENTRY_BIND}" =~ ^[0-9]{1,5}$ ]] && [[ ! "${SENTRY_BIND}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]{1,5}$ ]]; then
  msg_error "Invalid var_sentry_bind: ${SENTRY_BIND} (expected a port such as 9000, or an ip:port pair)"
  exit 1
fi
case "${SENTRY_BIND}" in
*.*:*)
  _bind_host="${SENTRY_BIND%:*}"
  _bind_port="${SENTRY_BIND##*:}"
  ;;
*)
  _bind_host=""
  _bind_port="${SENTRY_BIND}"
  ;;
esac
if ((10#${_bind_port} < 1 || 10#${_bind_port} > 65535)); then
  msg_error "Invalid var_sentry_bind port: ${_bind_port} (expected 1-65535)"
  exit 1
fi
if [[ -n "${_bind_host}" ]]; then
  _octet_ok=1
  _old_ifs="${IFS}"
  IFS='.'
  read -ra _octets <<<"${_bind_host}"
  IFS="${_old_ifs}"
  for _octet in "${_octets[@]}"; do
    if ((10#${_octet} > 255)); then
      _octet_ok=0
      break
    fi
  done
  if [[ "${_octet_ok}" != "1" ]]; then
    msg_error "Invalid var_sentry_bind address: ${_bind_host} (not a valid IPv4 address)"
    exit 1
  fi
fi
# The published host port is the readiness probe target below.
SENTRY_HOST_PORT="${_bind_port}"

# --- Sentry version pin ------------------------------------------------------
# Empty var_sentry_version installs the pinned release above. Any other
# version must match that pin's recorded checksum (see header): version
# and tarball are structure-checked, then the digest is verified
# against SENTRY_PINNED_SHA256 (for the pin) or /root/.sentry-pin.
SENTRY_VERSION="${var_sentry_version:-${SENTRY_PINNED_VERSION}}"
if [[ ! "${SENTRY_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_sentry_version: ${SENTRY_VERSION} (expected a Sentry release version such as ${SENTRY_PINNED_VERSION})"
  exit 1
fi

expected_sha256() {
  if [[ "${SENTRY_VERSION}" == "${SENTRY_PINNED_VERSION}" ]]; then
    printf '%s\n' "${SENTRY_PINNED_SHA256}"
  elif [[ -f /root/.sentry-pin ]]; then
    tr -d '[:space:]' </root/.sentry-pin
  else
    return 1
  fi
}

EXPECTED_SHA256="$(expected_sha256)" || {
  msg_error "No recorded SHA-256 pin for Sentry ${SENTRY_VERSION} (only ${SENTRY_PINNED_VERSION} is pinned); refusing to install unverified"
  exit 1
}
if [[ ! "${EXPECTED_SHA256}" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Recorded SHA-256 pin for Sentry ${SENTRY_VERSION} is malformed; refusing to install"
  exit 1
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker. Upstream requires
# Docker >= 19.03.6 and Compose >= 2.32.2 (install/_min-requirements.sh);
# setup_docker's plugin satisfies both, and upstream's installer
# re-checks the versions itself before proceeding.
setup_docker

msg_info "Installing Sentry ${SENTRY_VERSION}"

# Download the pinned release tarball (never a floating clone or a
# curl|bash of upstream's master branch), verify its SHA-256 against
# the recorded pin, and only then unpack it. Nothing from upstream
# executes before the checksum passes.
SENTRY_TARBALL="sentry-${SENTRY_VERSION}.tar.gz"
SENTRY_TARBALL_URL="https://codeload.github.com/getsentry/self-hosted/tar.gz/refs/tags/${SENTRY_VERSION}"
SENTRY_WORK="$(mktemp -d)"
trap 'rm -rf "${SENTRY_WORK}"' EXIT

msg_info "Downloading Sentry ${SENTRY_VERSION}"
curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${SENTRY_WORK}/${SENTRY_TARBALL}" "${SENTRY_TARBALL_URL}" || {
    msg_error "Failed to download the Sentry ${SENTRY_VERSION} tarball from ${SENTRY_TARBALL_URL}"
    exit 1
  }
msg_ok "Downloaded Sentry ${SENTRY_VERSION}"

msg_info "Verifying Sentry tarball checksum"
if ! printf '%s  %s\n' "${EXPECTED_SHA256}" "${SENTRY_WORK}/${SENTRY_TARBALL}" | sha256sum -c --quiet -; then
  msg_error "SHA-256 mismatch for the Sentry ${SENTRY_VERSION} tarball - refusing to install"
  exit 1
fi
msg_ok "Verified Sentry tarball checksum"

# Unpack into /opt/sentry. The tarball ships a single top-level
# directory (self-hosted-<version>/); strip it so /opt/sentry holds
# upstream's tree directly (docker-compose.yml, install.sh, .env, ...).
install -d -m 0755 "${SENTRY_DIR}"
tar -xzf "${SENTRY_WORK}/${SENTRY_TARBALL}" -C "${SENTRY_DIR}" --strip-components=1 || {
  msg_error "Failed to unpack the Sentry ${SENTRY_VERSION} tarball into ${SENTRY_DIR}"
  exit 1
}
printf '%s\n' "${EXPECTED_SHA256}" >/root/.sentry-pin
chmod 0600 /root/.sentry-pin
msg_ok "Installed Sentry ${SENTRY_VERSION} into ${SENTRY_DIR}"

# --- .env: keep upstream's file, replace only the secrets --------------------
# Upstream's ./install.sh sources .env (install/_lib.sh) and
# docker-compose.yml interpolates it, so the shipped .env must stay.
# Two values are secrets and ship as insecure defaults that every
# install must replace before first use:
#   * LAUNCHPAD_RPC_SHARED_SECRET=supersecret (upstream's .env default)
#   * SENTRY_SYSTEM_SECRET_KEY — unset upstream; when set it wins over
#     sentry/config.yml's system.secret-key (sentry.conf.py), and
#     install.sh's generate-secret-key would otherwise write one there.
# Both are generated here per install (openssl rand -hex 64) and .env
# is locked to mode 0600 root:root. SENTRY_SYSTEM_SECRET_KEY wins over
# sentry/config.yml's system.secret-key (sentry.conf.py reads it from
# the environment first), and upstream's generate-secret-key replaces
# config.yml's '!!changeme!!' placeholder during install.sh anyway —
# so no shipped placeholder can silently become the live key.
# SENTRY_BIND is the only other line touched (the operator's bind
# choice above).
LAUNCHPAD_SECRET="$(openssl rand -hex 64)"
SENTRY_SECRET_KEY="$(openssl rand -hex 64)"
if [[ ! -f "${SENTRY_DIR}/.env" ]]; then
  msg_error "Upstream .env missing from the unpacked Sentry tree; refusing to invent one"
  exit 1
fi
sed -i -E \
  -e "s|^LAUNCHPAD_RPC_SHARED_SECRET=.*|LAUNCHPAD_RPC_SHARED_SECRET=${LAUNCHPAD_SECRET}|" \
  -e "s|^SENTRY_BIND=.*|SENTRY_BIND=${SENTRY_BIND}|" \
  "${SENTRY_DIR}/.env"
grep -qxF "LAUNCHPAD_RPC_SHARED_SECRET=${LAUNCHPAD_SECRET}" "${SENTRY_DIR}/.env" || {
  msg_error "Failed to set LAUNCHPAD_RPC_SHARED_SECRET in ${SENTRY_DIR}/.env"
  exit 1
}
grep -qxF "SENTRY_BIND=${SENTRY_BIND}" "${SENTRY_DIR}/.env" || {
  msg_error "Failed to set SENTRY_BIND in ${SENTRY_DIR}/.env"
  exit 1
}
if grep -q '^SENTRY_SYSTEM_SECRET_KEY=' "${SENTRY_DIR}/.env"; then
  sed -i -E "s|^SENTRY_SYSTEM_SECRET_KEY=.*|SENTRY_SYSTEM_SECRET_KEY=${SENTRY_SECRET_KEY}|" "${SENTRY_DIR}/.env"
else
  printf 'SENTRY_SYSTEM_SECRET_KEY=%s\n' "${SENTRY_SECRET_KEY}" >>"${SENTRY_DIR}/.env"
fi
grep -qxF "SENTRY_SYSTEM_SECRET_KEY=${SENTRY_SECRET_KEY}" "${SENTRY_DIR}/.env" || {
  msg_error "Failed to set SENTRY_SYSTEM_SECRET_KEY in ${SENTRY_DIR}/.env"
  exit 1
}
chmod 0600 "${SENTRY_DIR}/.env"
# belt and braces: the shipped LAUNCHPAD placeholder must not survive
# anywhere in the deployed tree (.env is the only place upstream ships
# it; config.yml's '!!changeme!!' is replaced by upstream's own
# generate-secret-key during install.sh and is inert under
# SENTRY_SYSTEM_SECRET_KEY)
if grep -rq "supersecret" "${SENTRY_DIR}" 2>/dev/null; then
  msg_error "Placeholder secret still present in ${SENTRY_DIR} after .env hardening; refusing to start Sentry with upstream defaults"
  exit 1
fi
msg_ok "Generated per-install Sentry secrets (.env mode 0600)"

msg_info "Creating Sentry Updater"
# sentry-update is the one path install and /usr/bin/update share: it
# resolves the target release, downloads and SHA-256-verifies that
# release's tarball, unpacks it to a staging tree, moves only the
# image-tag/.env pin lines the new tree needs, then runs upstream's
# own ./install.sh from the new tree (which stops the old stack,
# pulls/builds images, migrates the database and bootstraps snuba),
# and brings the stack back up, verifying that web answers afterwards.
# The installed tree's .env secrets (LAUNCHPAD_RPC_SHARED_SECRET,
# SENTRY_SYSTEM_SECRET_KEY), sentry/config.yml and every Docker data
# volume are never rewritten by the updater.
cat <<'EOF' >/usr/local/bin/sentry-update
#!/usr/bin/env bash
# Usage: sentry-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
sentry_dir="/opt/sentry"
compose_file="${sentry_dir}/docker-compose.yml"
env_file="${sentry_dir}/.env"
pin_file="/root/.sentry-pin"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Sentry Compose installation found under ${sentry_dir}" >&2
  exit 1
}
# The installed pin is recorded in .env's SENTRY_IMAGE tag
# (ghcr.io/getsentry/sentry:<version>); read it back instead of
# trusting a side file that an operator may have edited.
current="$(sed -n 's|^SENTRY_IMAGE=ghcr.io/getsentry/sentry:||p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Sentry version from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p sentry-self-hosted --project-directory "${sentry_dir}" -f "${compose_file}" "$@"
}

wait_for_web() {
  local _attempt _port
  _port="$(sed -n 's|^SENTRY_BIND=||p' "${env_file}" | head -n 1)"
  _port="${_port##*:}"
  [[ "${_port}" =~ ^[0-9]+$ ]] || _port=9000
  for _attempt in {1..120}; do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null "http://127.0.0.1:${_port}/" 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  return 1
}

upgrade_staging() {
  local target_dir="$1"
  (cd "${target_dir}" && \
    SKIP_USER_CREATION=1 \
    REPORT_SELF_HOSTED_ISSUES=0 \
    APPLY_AUTOMATIC_CONFIG_UPDATES=1 \
    CI="${CI:-}" \
    ./install.sh --skip-user-creation --no-report-self-hosted-issues --apply-automatic-config-updates --skip-commit-check)
}

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/getsentry/self-hosted/releases/latest |
    jq -r '.tag_name // empty')"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Sentry release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if systemctl is-active --quiet sentry 2>/dev/null; then
    if ! wait_for_web; then
      echo "Sentry ${version} is installed but the web service is not answering; restarting once"
      systemctl restart sentry || {
        echo "ERROR: restarting the sentry service failed; see journalctl -u sentry" >&2
        exit 1
      }
      wait_for_web || {
        echo "ERROR: Sentry ${version} did not become ready after restart; see journalctl -u sentry" >&2
        exit 1
      }
    fi
    echo "Sentry ${version} is already installed and ready"
  else
    echo "Sentry ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Sentry upgrades are one-way (database migrations): never move to an
# older tag than the one installed (e.g. after a manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Sentry ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve and record the checksum pin BEFORE touching the running
# stack; anything unparseable fails closed and leaves the installed
# version running. The pin is written only after the tarball verifies,
# so a failed download never poisons /root/.sentry-pin.
expected_sha=""
if [[ -f "${pin_file}" ]]; then
  expected_sha="$(tr -d '[:space:]' <"${pin_file}")"
fi
[[ "${expected_sha}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no recorded SHA-256 pin for the installed Sentry release in ${pin_file}; refusing to update unverified" >&2
  echo "Re-run the installer for a pinned release, or record the verified digest of the ${version} tarball in ${pin_file} first" >&2
  exit 1
}

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT
tarball="${workdir}/sentry-${version}.tar.gz"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${tarball}" \
  "https://codeload.github.com/getsentry/self-hosted/tar.gz/refs/tags/${version}" || {
    echo "ERROR: failed to download the Sentry ${version} tarball; leaving ${current} unchanged" >&2
    exit 1
}
printf '%s  %s\n' "${expected_sha}" "${tarball}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 mismatch for the Sentry ${version} tarball (expected the recorded pin from ${pin_file}); leaving ${current} unchanged" >&2
  exit 1
}

echo "Updating Sentry ${current} -> ${version}"
staging="${workdir}/tree"
install -d -m 0755 "${staging}"
tar -xzf "${tarball}" -C "${staging}" --strip-components=1 || {
  echo "ERROR: failed to unpack the Sentry ${version} tarball" >&2
  exit 1
}
[[ -x "${staging}/install.sh" && -f "${staging}/docker-compose.yml" ]] || {
  echo "ERROR: unpacked Sentry ${version} tree is missing install.sh/docker-compose.yml" >&2
  exit 1
}

# Carry the live secrets and bind choice into the new tree's .env:
# only the pin lines move. SENTRY_IMAGE/SNUBA_IMAGE/RELAY_IMAGE and
# siblings already carry the new version in the shipped .env, so the
# installed tree's secrets are copied over them verbatim.
for key in LAUNCHPAD_RPC_SHARED_SECRET SENTRY_SYSTEM_SECRET_KEY SENTRY_BIND; do
  value="$(sed -n "s|^${key}=||p" "${env_file}" | head -n 1)"
  [[ -n "${value}" ]] || {
    echo "ERROR: ${key} missing from ${env_file}; refusing to overwrite it with an upstream default" >&2
    exit 1
  }
  if grep -q "^${key}=" "${staging}/.env"; then
    sed -i -E "s|^${key}=.*|${key}=${value}|" "${staging}/.env"
  else
    printf '%s=%s\n' "${key}" "${value}" >>"${staging}/.env"
  fi
  grep -qxF "${key}=${value}" "${staging}/.env" || {
    echo "ERROR: failed to carry ${key} into the new tree's .env" >&2
    exit 1
  }
done
chmod 0600 "${staging}/.env"
if grep -rq "supersecret" "${staging}" 2>/dev/null; then
  echo "ERROR: placeholder secret present in the new tree after .env carry-over; refusing to upgrade" >&2
  exit 1
fi

# From here upstream's installer runs the database migrations, and a
# migrated database cannot be read by the older release: if it or the
# restart fails, do NOT silently swap the old tree back. The new tree
# is moved into place first (backing up the old one next to it), so a
# failure leaves the new pin live with recovery instructions instead
# of a silent downgrade, and /opt/sentry.before-<current> is the
# pre-update tree to restore from a database backup if needed.
backup_dir="${sentry_dir}.before-${current}"
if [[ -e "${backup_dir}" ]]; then
  echo "ERROR: ${backup_dir} already exists; remove it before retrying the upgrade" >&2
  exit 1
fi

# Stop the running stack cleanly before swapping trees (upstream's
# install.sh also turns things off, but a compose down here keeps the
# tree swap from racing a live container).
compose down || {
  echo "ERROR: failed to stop the running Sentry stack before upgrading; leaving ${current} unchanged" >&2
  exit 1
}

mv "${sentry_dir}" "${backup_dir}"
mv "${staging}" "${sentry_dir}"
# The pin now describes what is live; record it before running the
# migrations so a later update to this same version verifies against
# the tarball that was actually unpacked.
printf '%s\n' "${expected_sha}" >"${pin_file}"
chmod 0600 "${pin_file}"

if ! upgrade_staging "${sentry_dir}"; then
  echo "ERROR: the Sentry ${version} upgrade (upstream ./install.sh, including database migrations) failed; the new tree is live in ${sentry_dir} and the previous tree is preserved at ${backup_dir} - restore ${sentry_dir} from ${backup_dir} together with your pre-update database/volume backup before downgrading manually (see journalctl -u sentry and docker compose -f ${compose_file} logs)" >&2
  exit 1
fi

# Upstream's wrap-up only prints the up command; bring the stack up
# through the systemd unit (or directly when it was intentionally
# stopped) and verify web answers before claiming success.
if systemctl is-active --quiet sentry 2>/dev/null; then
  systemctl restart sentry || {
    echo "ERROR: restarting the sentry service on ${version} failed; see journalctl -u sentry" >&2
    exit 1
  }
else
  (cd "${sentry_dir}" && docker compose -p sentry-self-hosted up -d --remove-orphans) || {
    echo "ERROR: starting Sentry ${version} failed; see journalctl -u sentry" >&2
    exit 1
  }
fi
wait_for_web || {
  echo "ERROR: Sentry ${version} did not become ready; see journalctl -u sentry and docker compose -f ${compose_file} logs" >&2
  exit 1
}
echo "Updated Sentry to ${version}"
EOF
chmod +x /usr/local/bin/sentry-update
msg_ok "Created Sentry Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/sentry.service <<'EOF'
[Unit]
Description=Sentry self-hosted (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/sentry
ExecStart=/usr/bin/docker compose -p sentry-self-hosted up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p sentry-self-hosted down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

# Run upstream's own installer unattended, exactly as its
# parse-cli.sh documents: --skip-user-creation (the initial admin is
# created below from a generated password instead of an interactive
# prompt), --no-report-self-hosted-issues (no telemetry opt-in from an
# unattended LXC install), --apply-automatic-config-updates (accept
# upstream's config migrations instead of blocking on a prompt) and
# --skip-commit-check (this is a tarball tree, not a git checkout on
# master). REPORT_SELF_HOSTED_ISSUES / APPLY_AUTOMATIC_CONFIG_UPDATES
# are also exported in the environment because upstream's bootstrap
# scripts read them directly when they fall back to prompting. This
# stage pulls/builds every image, creates the external data volumes,
# generates relay credentials, bootstraps snuba/clickhouse and runs
# the database migrations — and refuses to run at all below upstream's
# 4 CPU / 14000 MB floors, which is exactly the honest sizing check.
# It does NOT start the long-running stack (wrap-up only prints the
# up command), so the systemd unit below brings it up and the bounded
# readiness poll proves it before success is claimed.
msg_info "Running upstream Sentry installer (unattended)"
cd "${SENTRY_DIR}" || exit 1
if ! SKIP_USER_CREATION=1 \
  REPORT_SELF_HOSTED_ISSUES=0 \
  APPLY_AUTOMATIC_CONFIG_UPDATES=1 \
  $STD ./install.sh --skip-user-creation --no-report-self-hosted-issues --apply-automatic-config-updates --skip-commit-check; then
  msg_error "Upstream Sentry installer failed (check journalctl -u sentry and docker compose -f ${SENTRY_DIR}/docker-compose.yml logs)"
  exit 1
fi
msg_ok "Ran upstream Sentry installer"

msg_info "Starting Sentry Service"
$STD systemctl enable --now sentry
msg_ok "Started Sentry Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded by
# an overall deadline, each probe by its own timeouts) until the
# published nginx port answers before claiming success. First boot of
# 53 services (image pulls already done by install.sh, but migrations,
# kafka/clickhouse bootstrap and healthchecks are slow) needs minutes,
# not seconds.
msg_info "Waiting for Sentry services"
services_ready=0
deadline=$(($(date +%s) + 1800))
while (($(date +%s) < deadline)); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null "http://127.0.0.1:${SENTRY_HOST_PORT}/" 2>/dev/null; then
    services_ready=1
    break
  fi
  sleep 10
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "Sentry services did not become ready on port ${SENTRY_HOST_PORT} (check: journalctl -u sentry -n 50; docker compose -p sentry-self-hosted -f ${SENTRY_DIR}/docker-compose.yml logs)"
  exit 1
fi
msg_ok "Sentry services are ready"

# First administrator: generated per install, never a factory default.
# Upstream's integration harness creates its test user the same way
# (docker compose exec -T web sentry createuser --superuser --no-input);
# here the email/password are random per install and stored mode 600
# at /root/sentry.creds inside the container. sentry-admin.sh is
# upstream's own wrapper for the same command.
msg_info "Creating initial Sentry administrator"
SENTRY_ADMIN_EMAIL="admin@localhost"
SENTRY_ADMIN_PASSWORD="$(openssl rand -hex 24)"
if ! (cd "${SENTRY_DIR}" && docker compose -p sentry-self-hosted exec -T web \
  sentry createuser --force-update --superuser \
  --email "${SENTRY_ADMIN_EMAIL}" --password "${SENTRY_ADMIN_PASSWORD}" --no-input); then
  msg_warn "Initial admin creation failed; create one interactively with: docker compose -p sentry-self-hosted --project-directory ${SENTRY_DIR} run --rm web createuser"
  SENTRY_ADMIN_PASSWORD=""
fi
{
  printf 'email=%s\n' "${SENTRY_ADMIN_EMAIL}"
  printf 'password=%s\n' "${SENTRY_ADMIN_PASSWORD}"
} >/root/sentry.creds
chmod 0600 /root/sentry.creds
msg_ok "Initial admin credentials written to /root/sentry.creds (mode 600)"

motd_ssh
customize
cleanup_lxc

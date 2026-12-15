#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/senaite/senaite.docker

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

# Senaite LIMS (SENAITE core 2.6.0 on Plone 5.2) is published by upstream
# only as the senaite/senaite Docker image (Dockerfile:
# python:2.7-slim-buster, Plone 5.2.15 — an end-of-life Python 2.7 /
# Plone 5.2 stack on archived Debian buster repositories; upstream has
# no Python 3 release of this line). This installer deploys upstream's
# shipped ZEO-cluster Compose service set from senaite.docker
# (2.6.0-docker2/docker-compose.yml: a zeo storage server plus two
# Senaite instances, both ZEO clients of zeo:8080) with Docker Compose
# inside the LXC. Two deliberate adaptations from the shipped file:
# instance1 is published on 8080 (the frontend/operator URL) and
# instance2 on 8081 instead of upstream's 8081/8082, and ALL THREE
# services share one bind mount at /data (upstream mounts ./data only
# on zeo, leaving the instances' blobstorage in anonymous volumes), so
# filestorage and blobstorage persist in /opt/senaite/data and
# ZEO_SHARED_BLOB_DIR=on applies. The image is pinned by version and
# digest in /opt/senaite/.env. The upstream README itself advises
# against using these Docker configurations in production as they
# stand (no TLS, no load balancer): keep this container on a trusted
# network behind a TLS reverse proxy.
SENAITE_DIR="/opt/senaite"
SENAITE_DATA_DIR="${SENAITE_DIR}/data"
# Pinned to the v2.6.0-docker2 release tag (SENAITE core 2.6.0 rebuilt
# with the Debian buster archive fix; amd64-only, re-verified
# 2026-12-15 against the Docker Hub manifest for the tag).
SENAITE_PINNED_VERSION="v2.6.0-docker2"
SENAITE_PINNED_DIGEST="sha256:3774ac227b2139c00a6d506b22ab26fa32d8670cff81f1c6d22240c34f767e2d"

# The pinned tag publishes linux/amd64 only. Fail loudly here instead
# of with Docker's "no matching manifest" halfway through the pull.
case "$(uname -m)" in
x86_64) ;;
*)
  msg_error "Senaite ${SENAITE_PINNED_VERSION} is published for linux/amd64 only (this host reports $(uname -m)); refusing to install on a non-x86_64 host."
  exit 1
  ;;
esac

msg_warn "Senaite ${SENAITE_PINNED_VERSION} runs an EOL Python 2.7 / Plone 5.2 stack on Debian buster (archived repositories); upstream publishes no Python 3 release of it and no security fixes are expected. Keep this container on a trusted network only."

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Senaite version pin -----------------------------------------------------
# Empty var_senaite_version installs the pinned release above. Any
# other version must be a full docker tag (v<major>.<minor>.<patch>-docker<n>,
# with or without the leading v) and its Docker Hub digest is resolved
# live at install time; it cannot be pre-verified against a recorded
# digest the way the pin is, and says so.
is_valid_senaite_tag() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-docker[0-9]+$ ]]
}

resolve_senaite_digest() {
  local version="$1" digest
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/senaite/senaite/tags/${version}" |
    jq -r '.digest // empty')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

SENAITE_VERSION="${var_senaite_version:-${SENAITE_PINNED_VERSION}}"
[[ "${SENAITE_VERSION}" == v* ]] || SENAITE_VERSION="v${SENAITE_VERSION}"
if ! is_valid_senaite_tag "${SENAITE_VERSION}"; then
  msg_error "Invalid var_senaite_version: ${SENAITE_VERSION} (expected a Senaite docker tag such as ${SENAITE_PINNED_VERSION})"
  exit 1
fi

if [[ "${SENAITE_VERSION}" == "${SENAITE_PINNED_VERSION}" ]]; then
  SENAITE_DIGEST="${SENAITE_PINNED_DIGEST}"
else
  msg_warn "var_senaite_version overrides the pinned Senaite ${SENAITE_PINNED_VERSION}; resolving the ${SENAITE_VERSION} digest live from Docker Hub (no recorded digest exists for it)"
  SENAITE_DIGEST="$(resolve_senaite_digest "${SENAITE_VERSION}")" || {
    msg_error "Could not resolve the Docker Hub digest for Senaite ${SENAITE_VERSION}; refusing to install unpinned"
    exit 1
  }
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Senaite LIMS ${SENAITE_VERSION}"

# /data inside the containers is the single shared bind mount below:
# the ZEO server keeps its filestorage there and both instances share
# the blobstorage. The image entrypoint creates the filestorage/,
# blobstorage/, cache/ and log/ subdirectories and chowns them to the
# image's senaite user on every start, so only the mount root is
# created here.
install -d -m 0755 "${SENAITE_DIR}" "${SENAITE_DATA_DIR}"

# Version pin, consumed by Compose interpolation and bumped by the
# update path (senaite-update). It holds no secrets.
{
  printf 'SENAITE_VERSION=%s\n' "${SENAITE_VERSION}"
  printf 'SENAITE_DIGEST=%s\n' "${SENAITE_DIGEST}"
} >"${SENAITE_DIR}/.env"
chmod 0644 "${SENAITE_DIR}/.env"

# The upstream ZEO cluster (see the header comment) with the two
# adaptations noted there. Service-to-service traffic (zeo:8080) stays
# on the Compose-internal network; only the two instances publish
# ports, on this LXC's own addresses.
cat >"${SENAITE_DIR}/docker-compose.yml" <<'EOF'
services:
  zeo:
    image: senaite/senaite:${SENAITE_VERSION}@${SENAITE_DIGEST}
    container_name: senaite-zeo
    command: zeo
    restart: unless-stopped
    volumes:
      - /opt/senaite/data:/data

  instance1:
    image: senaite/senaite:${SENAITE_VERSION}@${SENAITE_DIGEST}
    container_name: senaite-instance1
    restart: unless-stopped
    depends_on:
      - zeo
    ports:
      - "8080:8080"
    environment:
      ZEO_ADDRESS: "zeo:8080"
      ZEO_SHARED_BLOB_DIR: "on"
    volumes:
      - /opt/senaite/data:/data
    deploy:
      resources:
        limits:
          cpus: "1"
          memory: 2048MB

  instance2:
    image: senaite/senaite:${SENAITE_VERSION}@${SENAITE_DIGEST}
    container_name: senaite-instance2
    restart: unless-stopped
    depends_on:
      - zeo
    ports:
      - "8081:8080"
    environment:
      ZEO_ADDRESS: "zeo:8080"
      ZEO_SHARED_BLOB_DIR: "on"
    volumes:
      - /opt/senaite/data:/data
    deploy:
      resources:
        limits:
          cpus: "1"
          memory: 2048MB
EOF
chmod 0644 "${SENAITE_DIR}/docker-compose.yml"
msg_ok "Installed Senaite LIMS ${SENAITE_VERSION} configuration"

msg_info "Creating Senaite Updater"
# senaite-update is the one path install and /usr/bin/update share: it
# resolves the target docker tag and its Docker Hub digest, pulls the
# new image BEFORE stopping anything (a failed pull leaves the running
# stack untouched), then moves only the version/digest pin in
# /opt/senaite/.env, recreates the stack and verifies the primary
# instance answers on port 8080. If the recreate or readiness check
# fails, the previous pin is restored and the previous deployment is
# recreated; /opt/senaite/data is never touched by the updater.
cat <<'EOF' >/usr/local/bin/senaite-update
#!/usr/bin/env bash
# Usage: senaite-update [latest | <version>]
set -euo pipefail

senaite_dir="/opt/senaite"
compose_file="${senaite_dir}/docker-compose.yml"
env_file="${senaite_dir}/.env"
data_dir="${senaite_dir}/data"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Senaite Compose installation found under ${senaite_dir}" >&2
  exit 1
}
current="$(sed -n 's/^SENAITE_VERSION=//p' "${env_file}" | head -n 1)"
current_digest="$(sed -n 's/^SENAITE_DIGEST=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-docker[0-9]+$ ]] &&
  [[ "${current_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid installed Senaite version/digest pin from ${env_file}; refusing to update blind" >&2
    exit 1
  }

compose() {
  docker compose -p senaite --project-directory "${senaite_dir}" -f "${compose_file}" "$@"
}

wait_for_http() {
  local port="$1" attempts="${2:-60}" attempt
  for ((attempt = 0; attempt < attempts; attempt++)); do
    if curl -s --connect-timeout 2 --max-time 5 -o /dev/null "http://127.0.0.1:${port}/" 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  return 1
}

resolve_digest() {
  local version="$1" digest
  digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://hub.docker.com/v2/repositories/senaite/senaite/tags/${version}" |
    jq -r '.digest // empty')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/senaite/senaite/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+-docker[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  version="${latest_line%% *}"
  digest="${latest_line#* }"
  [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-docker[0-9]+$ ]] &&
    [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      echo "ERROR: could not resolve the newest Senaite docker tag/digest from Docker Hub; leaving ${current} unchanged" >&2
      exit 1
    }
else
  version="${requested}"
  [[ "${version}" == v* ]] || version="v${version}"
  [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-docker[0-9]+$ ]] || {
    echo "ERROR: invalid Senaite version '${requested}' (expected latest or a docker tag such as ${current})" >&2
    exit 1
  }
  digest="$(resolve_digest "${version}")" || {
    echo "ERROR: could not resolve the Docker Hub digest for Senaite ${version}; leaving ${current} unchanged" >&2
    exit 1
  }
fi

was_active=0
if systemctl is-active --quiet senaite 2>/dev/null; then
  was_active=1
fi

if [[ "${version}" == "${current}" && "${digest}" == "${current_digest}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path leaves the new pin live). A deliberately stopped
  # service must stay stopped, so only an active-but-unhealthy stack
  # is restarted once here.
  if [[ "${was_active}" -eq 1 ]]; then
    if ! wait_for_http 8080 36; then
      echo "Senaite ${version} is installed but the primary instance is not answering; restarting once"
      systemctl restart senaite || {
        echo "ERROR: restarting the senaite service failed; see journalctl -u senaite" >&2
        exit 1
      }
      wait_for_http 8080 60 || {
        echo "ERROR: Senaite ${version} did not become ready after restart; see journalctl -u senaite" >&2
        exit 1
      }
    fi
    echo "Senaite ${version} is already installed and ready"
  else
    echo "Senaite ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin): a newer Plone/ZODB layout may not be readable by an
# older release once it has been migrated.
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Senaite ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}" || {
  echo "ERROR: could not back up ${env_file}; leaving ${current} unchanged" >&2
  exit 1
}

restore_pin() {
  cp -a "${backup}" "${env_file}"
}

rollback() {
  echo "Update to Senaite ${version} failed; restoring the ${current} pin and recreating the previous deployment (${data_dir} is not touched)" >&2
  if ! restore_pin; then
    echo "ERROR: restoring the previous pin failed; edit ${env_file} back to SENAITE_VERSION=${current} and SENAITE_DIGEST=${current_digest} manually, then restart with: systemctl restart senaite" >&2
    exit 1
  fi
  if ! compose pull; then
    echo "ERROR: the ${current} pin is restored in ${env_file} but pulling that image failed; run: docker compose -p senaite --project-directory ${senaite_dir} pull && systemctl restart senaite (the data in ${data_dir} is untouched)" >&2
    exit 1
  fi
  if ! compose up -d --remove-orphans; then
    echo "ERROR: the ${current} pin is restored but recreating the previous deployment failed; run: systemctl restart senaite (the data in ${data_dir} is untouched)" >&2
    exit 1
  fi
  if [[ "${was_active}" -eq 1 ]]; then
    wait_for_http 8080 60 || {
      echo "ERROR: restored Senaite ${current} did not become ready on port 8080; see journalctl -u senaite and docker compose -f ${compose_file} logs - the data in ${data_dir} is untouched" >&2
      exit 1
    }
  fi
  echo "Rolled back to Senaite ${current}; ${data_dir} untouched" >&2
  exit 1
}

echo "Updating Senaite ${current} -> ${version}"
sed -i -E "s|^SENAITE_VERSION=.*|SENAITE_VERSION=${version}|; s|^SENAITE_DIGEST=.*|SENAITE_DIGEST=${digest}|" \
  "${env_file}" || {
    echo "ERROR: version pin update did not apply to ${env_file}; leaving ${current} unchanged" >&2
    exit 1
  }
if ! { grep -qxF "SENAITE_VERSION=${version}" "${env_file}" &&
  grep -qxF "SENAITE_DIGEST=${digest}" "${env_file}"; }; then
  restore_pin || {
    echo "ERROR: version pin update did not apply and restoring the ${current} pin failed; edit ${env_file} back to SENAITE_VERSION=${current} and SENAITE_DIGEST=${current_digest} manually" >&2
    exit 1
  }
  echo "ERROR: version pin update did not apply to ${env_file}; restored the ${current} pin, running stack unchanged" >&2
  exit 1
fi

# Pull BEFORE stopping anything: the running containers keep serving
# the old version while the new image downloads, and a failed pull
# only needs the pin restored above.
if ! compose pull; then
  restore_pin || {
    echo "ERROR: pulling Senaite ${version} failed and restoring the ${current} pin also failed; edit ${env_file} back to SENAITE_VERSION=${current} and SENAITE_DIGEST=${current_digest} manually - the running containers still serve ${current}" >&2
    exit 1
  }
  echo "ERROR: pulling Senaite ${version} failed; restored the ${current} pin, running stack unchanged" >&2
  exit 1
fi

# From here the stack is recreated on the new image. Plone profile
# upgrades are run manually inside Senaite, so a pin rollback stays
# viable unless the operator already ran upgrade steps on the new
# version — back up ${data_dir} before updating regardless.
if [[ "${was_active}" -eq 1 ]]; then
  systemctl restart senaite || rollback
else
  compose up -d --remove-orphans || rollback
fi
wait_for_http 8080 60 || {
  echo "ERROR: Senaite ${version} did not become ready on port 8080" >&2
  rollback
}
echo "Updated Senaite to ${version}"
EOF
chmod +x /usr/local/bin/senaite-update
msg_ok "Created Senaite Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/senaite.service <<'EOF'
[Unit]
Description=Senaite LIMS (Docker Compose ZEO cluster)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/senaite
ExecStart=/usr/bin/docker compose -p senaite up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p senaite down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Senaite Docker Images"
if ! $STD docker compose -p senaite --project-directory "${SENAITE_DIR}" -f "${SENAITE_DIR}/docker-compose.yml" pull; then
  msg_error "Pulling the Senaite ${SENAITE_VERSION} image failed; check network connectivity to Docker Hub and re-create the container."
  exit 1
fi
msg_ok "Pulled Senaite Docker Images"

msg_info "Starting Senaite Service"
$STD systemctl enable --now senaite || {
  msg_error "Starting the senaite service failed (check: journalctl -u senaite -n 50; docker compose -p senaite --project-directory ${SENAITE_DIR} logs)"
  exit 1
}
msg_ok "Started Senaite Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Zope/Plone cold
# starts against a fresh ZEO store are slow, so wait with a generous
# bounded deadline until the primary instance answers on
# 127.0.0.1:8080 before claiming success. The secondary instance is
# probed afterwards as a warning only: both instances run the same
# image against the same storage, and Docker keeps restarting a
# crash-looping instance2 on its own.
msg_info "Waiting for Senaite services"
primary_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:8080/ 2>/dev/null; then
    primary_ready=1
    break
  fi
  sleep 5
done
if [[ "${primary_ready}" != "1" ]]; then
  msg_error "The primary Senaite instance did not become ready on port 8080 (check: journalctl -u senaite -n 50; docker compose -p senaite --project-directory ${SENAITE_DIR} logs)"
  exit 1
fi
msg_ok "Primary Senaite instance is ready"

secondary_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -s --connect-timeout 2 --max-time 5 -o /dev/null http://127.0.0.1:8081/ 2>/dev/null; then
    secondary_ready=1
    break
  fi
  sleep 5
done
if [[ "${secondary_ready}" != "1" ]]; then
  msg_warn "The secondary Senaite instance (port 8081) did not answer yet; it shares image and storage with the primary instance and Docker will keep restarting it — check: docker compose -p senaite --project-directory ${SENAITE_DIR} logs instance2"
else
  msg_ok "Secondary Senaite instance is ready"
fi

# No site and no password are seeded by this installer: upstream's
# SITE/PASSWORD env path makes every instance container run a full
# Buildout rebuild on first start and would race site creation on the
# shared ZEO storage, so the documented manual Plone UI flow on one
# instance is used instead. The well-known admin/admin default
# therefore stays live until the operator changes it.
msg_info "Next step (in your browser): open http://<container-ip>:8080, log in as admin/admin and CHANGE THE PASSWORD immediately, then click 'Create a new SENAITE site' (path identifier: senaite), set title and timezone, and create the site. The installer seeds no site and no changed password."
msg_warn "Until the admin password is changed and the site is created, anyone who can reach port 8080 can log in as admin. Restrict network access to this container accordingly, and put it behind a TLS reverse proxy before real laboratory data is entered."

motd_ssh
customize
cleanup_lxc

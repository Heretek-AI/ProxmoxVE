#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/rotki/rotki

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

# Rotki is a desktop-first Electron application upstream; its
# server deployment is the single official Docker image
# rotki/rotki on Docker Hub, which bundles a starling supervisor
# (PID 1) in front of the rotki-core backend, the colibri service
# and the web frontend. Behind the supervisor only one port is
# published: the container listens on port 80 (upstream example
# publishes it as 8084:80) and serves the login screen there. This
# installer deploys that same image with Docker Compose inside the
# LXC - digest-pinned, with persistent bind mounts under
# /opt/rotki for the data, logs and config directories upstream
# documents, and a per-install generated ROTKI_SESSION_KEY. There
# is no packaged-binary variant here: the desktop app needs a
# display, and the server image is the upstream-supported headless
# deployment.
ROTKI_DIR="/opt/rotki"
ROTKI_DATA_DIR="${ROTKI_DIR}/data"
ROTKI_LOGS_DIR="${ROTKI_DIR}/logs"
ROTKI_CONFIG_DIR="${ROTKI_DIR}/config"
# Pinned to the Rotki 1.44.3 release (the newest upstream release at
# the time of writing; the Docker Hub latest and v1.44 tags carry
# the same digest). Re-verify the digest against
# https://hub.docker.com/v2/repositories/rotki/rotki/tags/v1.44.3
# before bumping.
ROTKI_PINNED_VERSION="1.44.3"
ROTKI_PINNED_DIGEST="sha256:4f07e8114b4450665b64a964ffa106dfb3c36a50e3664c93b8aafe1c1e1a0735"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Rotki publish bind --------------------------------------------------------
# ROTKI_BIND is the host side of the published 8084:80 port mapping.
# Upstream warns never to publish the container port directly to
# the internet: behind the published port sit account creation and
# sign-in calls that stay reachable before login even with session
# authentication on, the image speaks plain HTTP with no TLS
# listener, and there is no sign-in rate limiting. The default
# therefore binds loopback (127.0.0.1) inside this LXC only.
# var_rotki_bind=0.0.0.0 is accepted for trusted LAN or VPN access
# (or a host port forward to an authenticating TLS reverse proxy);
# anything else is refused so a typing error cannot publish the
# port on a wider interface than those two documented choices.
ROTKI_BIND="${var_rotki_bind:-127.0.0.1}"
case "${ROTKI_BIND}" in
127.0.0.1) ;;
0.0.0.0)
  msg_warn "var_rotki_bind=0.0.0.0 publishes Rotki on all container interfaces (plain HTTP): keep this container on a trusted LAN or VPN, or in front of it an authenticating TLS reverse proxy - never expose port 8084 directly to the internet"
  ;;
*)
  msg_error "Invalid var_rotki_bind: ${ROTKI_BIND} (expected 127.0.0.1 for loopback-only inside the container, or 0.0.0.0 for trusted-LAN access)"
  exit 1
  ;;
esac

# --- Rotki version pin ---------------------------------------------------------
# Empty var_rotki_version installs the pinned release above. Any
# other version is structure-checked here and its Docker Hub digest
# is resolved live at install time; it cannot be pre-verified
# against a recorded digest the way the pin is, and says so.
ROTKI_VERSION="${var_rotki_version:-${ROTKI_PINNED_VERSION}}"
ROTKI_VERSION="${ROTKI_VERSION#v}"
if [[ ! "${ROTKI_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_rotki_version: ${ROTKI_VERSION} (expected a Rotki release version such as ${ROTKI_PINNED_VERSION})"
  exit 1
fi

resolve_rotki_digest() {
  local version="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:rotki/rotki:pull' |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/rotki/rotki/manifests/v${version}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${ROTKI_VERSION}" == "${ROTKI_PINNED_VERSION}" ]]; then
  ROTKI_DIGEST="${ROTKI_PINNED_DIGEST}"
else
  msg_warn "var_rotki_version overrides the pinned Rotki ${ROTKI_PINNED_VERSION}; resolving the ${ROTKI_VERSION} digest live from Docker Hub (no recorded digest exists for it)"
  ROTKI_DIGEST="$(resolve_rotki_digest "${ROTKI_VERSION}")" || {
    msg_error "Could not resolve the Docker Hub digest for Rotki ${ROTKI_VERSION}; refusing to install unpinned"
    exit 1
  }
fi

# Container timezone: preset var_rotki_timezone wins, then the LXC's
# own /etc/timezone, then UTC. The value lands in the mode-0600 .env
# and is passed to the container as TZ (upstream reads config once
# at boot, so changing it means recreating the container).
ROTKI_TIMEZONE="${var_rotki_timezone:-}"
if [[ -z "${ROTKI_TIMEZONE}" ]]; then
  ROTKI_TIMEZONE="$(cat /etc/timezone 2>/dev/null || true)"
fi
if [[ ! "${ROTKI_TIMEZONE}" =~ ^[A-Za-z0-9/_+-]+$ ]]; then
  msg_warn "No usable timezone found for Rotki; falling back to UTC (preset var_rotki_timezone to change it)"
  ROTKI_TIMEZONE="UTC"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Rotki ${ROTKI_VERSION}"

# On first start the image takes ownership of the mounted data and
# logs folders, setting them to uid/gid 10001, which is what the
# unprivileged backends run as. Pre-create the three bind-mounted
# directories owned by 10001:10001 so the layout upstream documents
# is in place before the first start; the supervisor's own chown on
# boot covers a previous root-started container's leftovers.
install -d -m 0755 "${ROTKI_DATA_DIR}" "${ROTKI_LOGS_DIR}" "${ROTKI_CONFIG_DIR}"
chown 10001:10001 "${ROTKI_DATA_DIR}" "${ROTKI_LOGS_DIR}" "${ROTKI_CONFIG_DIR}"

# Per-install session secret: ROTKI_SESSION_KEY turns on session
# authentication (an HttpOnly session cookie gates the API, the
# colibri paths and the websocket; only one session is active at
# a time). It must stay stable across restarts - if it changes or
# is dropped, every existing session becomes invalid - so it is
# generated once here and only ever carried in the mode-0600 .env,
# never printed and never regenerated by updates.
rotki_session_key="$(openssl rand -hex 32)"

# Version/digest pin, publish bind, session key and timezone,
# consumed by Compose interpolation and bumped (pin lines only) by
# the update path (rotki-update). ROTKI_SESSION_KEY is a secret, so
# this file is mode 0600 root:root and is never committed anywhere.
{
  printf 'ROTKI_VERSION=%s\n' "${ROTKI_VERSION}"
  printf 'ROTKI_DIGEST=%s\n' "${ROTKI_DIGEST}"
  printf 'ROTKI_BIND=%s\n' "${ROTKI_BIND}"
  printf 'ROTKI_TIMEZONE=%s\n' "${ROTKI_TIMEZONE}"
  printf 'ROTKI_SESSION_KEY=%s\n' "${rotki_session_key}"
} >"${ROTKI_DIR}/.env"
chmod 0600 "${ROTKI_DIR}/.env"

# The single upstream server image in one Compose service, following
# upstream's Docker documentation: publish 8084 to container port
# 80 on the validated bind, mount data/logs/config, pass TZ and the
# session key, and apply upstream's hardened run (drop all
# capabilities, add back only the five the supervisor's privilege
# drop needs, no-new-privileges, a read-only root filesystem with
# tmpfs scratch and run directories, and a 20s stop grace period
# so the supervisor's ten-second backend shutdown is not cut
# mid-write). The image ships its own healthcheck probing /health
# and /api/1/ping. The host machine-id is mounted read-only when
# present so a recreated container keeps the same premium device
# identifier instead of registering a new device on every recreate.
cat >"${ROTKI_DIR}/docker-compose.yml" <<'EOF'
services:
  rotki:
    image: rotki/rotki:v${ROTKI_VERSION}@${ROTKI_DIGEST}
    container_name: rotki
    restart: unless-stopped
    stop_grace_period: 20s
    ports:
      - "${ROTKI_BIND}:8084:80"
    environment:
      - ROTKI_SESSION_KEY=${ROTKI_SESSION_KEY}
      - TZ=${ROTKI_TIMEZONE}
    volumes:
      - /opt/rotki/data:/data
      - /opt/rotki/logs:/logs
      - /opt/rotki/config:/config
EOF
if [[ -s /etc/machine-id ]]; then
  printf '      - /etc/machine-id:/etc/machine-id:ro\n' >>"${ROTKI_DIR}/docker-compose.yml"
fi
cat >>"${ROTKI_DIR}/docker-compose.yml" <<'EOF'
    cap_drop:
      - ALL
    cap_add:
      - CHOWN
      - DAC_OVERRIDE
      - SETUID
      - SETGID
      - NET_BIND_SERVICE
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /tmp
      - /run
EOF
chmod 0644 "${ROTKI_DIR}/docker-compose.yml"
msg_ok "Installed Rotki ${ROTKI_VERSION} configuration"

msg_info "Creating Rotki Updater"
# rotki-update is the one path install and /usr/bin/update share:
# it resolves the target Rotki release and its Docker Hub digest,
# pulls the new image before stopping anything, moves only the
# ROTKI_VERSION/ROTKI_DIGEST pin in /opt/rotki/.env, restarts the
# container, and verifies the login page answers afterwards. On
# failure after the pin moved it restores the previous pin and
# restarts the previous version. The session key, publish bind,
# timezone and /opt/rotki/data are never rewritten.
cat <<'EOF' >/usr/local/bin/rotki-update
#!/usr/bin/env bash
# Usage: rotki-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
compose_file="/opt/rotki/docker-compose.yml"
env_file="/opt/rotki/.env"
version_re='^[0-9]+\.[0-9]+\.[0-9]+$'
digest_re='^sha256:[0-9a-f]{64}$'
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Rotki Compose installation found under /opt/rotki" >&2
  exit 1
}
current="$(sed -n 's/^ROTKI_VERSION=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ${version_re} ]] || {
  echo "ERROR: cannot read the installed Rotki version from ${env_file}; refusing to update blind" >&2
  exit 1
}
was_active=0
if systemctl is-active --quiet rotki 2>/dev/null; then
  was_active=1
fi

compose() {
  docker compose -p rotki --project-directory /opt/rotki -f "${compose_file}" "$@"
}

wait_for_login() {
  local attempt code
  for attempt in {1..90}; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:8084/ 2>/dev/null || true)"
    case "${code}" in
    2* | 3*)
      return 0
      ;;
    *)
      ;;
    esac
    sleep 5
  done
  return 1
}

resolve_digest() {
  local target="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:rotki/rotki:pull' |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/rotki/rotki/manifests/v${target}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ${digest_re} ]] || return 1
  printf '%s\n' "${digest}"
}

resolve_latest_version() {
  local resolved=""
  resolved="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/rotki/rotki/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null)" || resolved=""
  resolved="${resolved#v}"
  if [[ "${resolved}" =~ ${version_re} ]]; then
    printf '%s\n' "${resolved}"
    return 0
  fi
  # Fallback: the Docker Hub latest tag and the newest release tag
  # carry the same digest - find the version tag that matches it.
  local latest_digest=""
  latest_digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://hub.docker.com/v2/repositories/rotki/rotki/tags/latest |
    jq -r '.digest // empty')" || return 1
  [[ "${latest_digest}" =~ ${digest_re} ]] || return 1
  resolved="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/rotki/rotki/tags?page_size=100&ordering=last_updated' |
    jq -r --arg digest "${latest_digest}" \
    '.results[]? | select(.digest == $digest) | .name' |
    grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1)" || return 1
  resolved="${resolved#v}"
  [[ "${resolved}" =~ ${version_re} ]] || return 1
  printf '%s\n' "${resolved}"
}

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the Rotki ${current} pin in ${env_file}" >&2
}

restart_stack() {
  if [[ "${was_active}" -eq 1 ]]; then
    systemctl restart rotki
  else
    compose up -d
  fi
}

rollback_update() {
  restore_pin
  compose pull >/dev/null 2>&1 || true
  if ! restart_stack; then
    echo "ERROR: restarting the restored Rotki ${current} also failed; see journalctl -u rotki" >&2
    return 1
  fi
  if wait_for_login; then
    echo "Rolled back to Rotki ${current} and it is serving again" >&2
  else
    echo "ERROR: rolled-back Rotki ${current} did not pass the login probe either; see journalctl -u rotki - check whether the failed version already migrated /opt/rotki/data, and restore it from your pre-update backup if so" >&2
    return 1
  fi
}

if [[ "${requested}" == "latest" ]]; then
  version="$(resolve_latest_version)" || {
    echo "ERROR: could not resolve the newest Rotki release; leaving ${current} unchanged" >&2
    exit 1
  }
fi
[[ "${version}" =~ ${version_re} ]] || {
  echo "ERROR: could not resolve a Rotki release version from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its final
  # check (that path restores the previous pin, so this is the
  # no-op case). A deliberately stopped service must stay stopped,
  # so only an active-but-unhealthy stack is restarted once here.
  if [[ "${was_active}" -eq 1 ]]; then
    if ! wait_for_login; then
      echo "Rotki ${version} is installed but the login page is not answering; restarting once"
      systemctl restart rotki || {
        echo "ERROR: restarting the rotki service failed; see journalctl -u rotki" >&2
        exit 1
      }
      wait_for_login || {
        echo "ERROR: Rotki ${version} did not become ready after restart; see journalctl -u rotki" >&2
        exit 1
      }
    fi
    echo "Rotki ${version} is already installed and ready"
  else
    echo "Rotki ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after a
# manual pin).
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Rotki ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve the new image digest and pull it before touching the
# running stack or the pin; anything unparsable or unpullable
# fails closed and leaves the installed version running.
digest="$(resolve_digest "${version}")" || {
  echo "ERROR: could not read the Docker Hub manifest for Rotki ${version}; leaving ${current} unchanged" >&2
  exit 1
}
docker pull "rotki/rotki:v${version}@${digest}" >/dev/null || {
  echo "ERROR: pulling Rotki ${version} failed; leaving ${current} unchanged" >&2
  exit 1
}

echo "Updating Rotki ${current} -> ${version}"
sed -i -E "s|^ROTKI_VERSION=.*|ROTKI_VERSION=${version}|; s|^ROTKI_DIGEST=.*|ROTKI_DIGEST=${digest}|" \
  "${env_file}"
grep -qxF "ROTKI_VERSION=${version}" "${env_file}" &&
  grep -qxF "ROTKI_DIGEST=${digest}" "${env_file}" || {
    restore_pin
    echo "ERROR: version pin update did not apply to ${env_file}" >&2
    exit 1
  }

if ! restart_stack; then
  rollback_update || true
  echo "ERROR: starting Rotki ${version} failed" >&2
  exit 1
fi
wait_for_login || {
  rollback_update || true
  echo "ERROR: Rotki ${version} did not become ready on port 8084; the previous pin was restored above" >&2
  exit 1
}
echo "Updated Rotki to ${version}"
EOF
chmod +x /usr/local/bin/rotki-update
msg_ok "Created Rotki Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/rotki.service <<'EOF'
[Unit]
Description=Rotki portfolio manager (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/rotki
ExecStart=/usr/bin/docker compose -p rotki up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p rotki down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Rotki Docker Image"
cd "${ROTKI_DIR}" || exit 1
$STD docker compose -p rotki pull
msg_ok "Pulled Rotki Docker Image"

msg_info "Starting Rotki Service"
$STD systemctl enable --now rotki
msg_ok "Started Rotki Service"

# The systemd unit is oneshot (docker compose up -d), so enable
# --now succeeding only proves the container was created. On a
# fresh volume the backend has to build its global database
# before it can answer, so wait with an overall deadline (each
# probe with its own timeouts) until the login page at the
# published port answers with a 2xx/3xx response before claiming
# success. The loopback probe works for both documented binds
# (127.0.0.1 and 0.0.0.0 both listen on loopback in this
# container).
msg_info "Waiting for Rotki login page"
rotki_ready=0
deadline=$(($(date +%s) + 600))
while (($(date +%s) < deadline)); do
  rotki_code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:8084/ 2>/dev/null || true)"
  case "${rotki_code}" in
  2* | 3*)
    rotki_ready=1
    break
    ;;
  *)
    ;;
  esac
  sleep 5
done
if [[ "${rotki_ready}" != "1" ]]; then
  msg_error "Rotki login page did not become ready (check: journalctl -u rotki -n 50; docker compose -p rotki logs)"
  exit 1
fi
msg_ok "Rotki login page is ready"

motd_ssh
customize
cleanup_lxc

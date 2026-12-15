#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/ManiMatter/decluttarr

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream Docker image. Decluttarr's canonical deployment is the
# official ghcr.io/manimatter/decluttarr Docker image (re-verified
# 2026-12-15: upstream README "Running in docker" with a config.yaml
# mount; the image is a plain Python worker - main.py + src/ on
# python:3.10.13-slim, no HTTP server, no listening port), so this
# installer deploys that image with Docker Compose inside the LXC,
# following upstream's documented docker-compose + config.yaml setup:
#
#   services:
#     decluttarr:
#       image: ghcr.io/manimatter/decluttarr:latest
#       container_name: decluttarr
#       restart: always
#       environment:
#         TZ: Europe/Zurich
#         PUID: 1000
#         PGID: 1000
#       volumes:
#         - $DOCKERDIR/appdata/decluttarr/config.yaml:/app/config/config.yaml
#
# Three honest adaptations for an unprivileged LXC (also stated in the
# catalogue JSON):
#
# 1. The image is pinned by tag+digest in /opt/decluttarr/.env instead
#    of "latest", so installs are reproducible and the updater in
#    ct/decluttarr.sh can bump/roll back without editing the compose
#    file. The tag/digest pair below is the GHCR index digest for
#    v2.2.0 (re-verified 2026-12-15 against
#    https://ghcr.io/v2/manimatter/decluttarr/manifests/v2.2.0);
#    :latest currently resolves to the same digest.
# 2. There is no PUID/PGID remapping (the Python image runs as root and
#    has no such env handling; PUID/PGID are unrelated base-image
#    conventions). Instead TZ is taken from this container's own
#    /etc/timezone (falling back to UTC), and the bind-mounted config
#    directory is left root:root 0700 / config.yaml root:root 0600 so
#    the container - and only root on this host - can read it. The
#    application writes logs to ./logs/logs.txt inside the container
#    filesystem (its only other writable state); that tree is bind-
#    mounted back to /opt/decluttarr/logs so logs survive recreate.
# 3. No media bind mount: upstream only needs one for the optional
#    detect_deletions job (identical paths to Sonarr/Radarr). That job
#    stays disabled in the seeded config; enable it deliberately and
#    add the identical media mount yourself (see the JSON notes).
#
# Configuration & secrets: Decluttarr v2 reads ./config/config.yaml
# when present (it takes precedence over environment variables), and
# supports !ENV tags in that file, so API keys never need to sit in
# the YAML. This installer seeds:
#
#   /opt/decluttarr/config/config.yaml  (mode 0600)
#     - test_run: true (safe default: nothing is removed until you
#       deliberately flip it to false after reviewing VERBOSE logs)
#     - timer: 10, job_defaults as upstream, and NO jobs enabled -
#       upstream runs a job only when it is listed in jobs:, so a
#       fresh install cleans nothing until you list jobs yourself.
#     - one commented-out Sonarr instance template and one ACTIVE
#       placeholder Sonarr entry (base_url http://sonarr:8989, api_key
#       via !ENV SONARR_API_KEY) - see the readiness note below.
#   /opt/decluttarr/secrets.env         (mode 0600)
#     - empty SONARR_API_KEY= / RADARR_API_KEY= / QBITTORRENT_API_KEY=
#       placeholders for you to fill in on the host (never committed).
#
# Readiness, honestly: Decluttarr has no HTTP interface, so there is
# no port to probe. With zero *arr instances configured it logs
# "No valid Arr instances found in the config" and exits after 30s,
# which restart: always would turn into a crash loop - so the seeded
# placeholder keeps the container up: an UNREACHABLE Sonarr is treated
# as transient (the app stays alive and retries it every cycle), while
# a reachable-but-unauthorised one (401/403) is definitive and makes
# it exit. The installer therefore waits (bounded) until the container
# is running AND its logs show it reached the job loop ("Checking
# Instances" / "SKIP") without the no-instances exit message. Replace
# the placeholder base_url with your real Sonarr (or delete the entry
# and add your real instances) before expecting any cleanup.
DECLUTTARR_VERSION="v2.2.0"
DECLUTTARR_DIGEST="sha256:fd3dc206c17df32190cda1bed2ef3ee1cb9726bd108aa7e97e83e47cb3e72d78"
DECLUTTARR_DIR="/opt/decluttarr"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Decluttarr ${DECLUTTARR_VERSION}"
install -d -m 0755 "$DECLUTTARR_DIR"
install -d -m 0700 "${DECLUTTARR_DIR}/config" "${DECLUTTARR_DIR}/logs"

# Version pin consumed by compose interpolation and bumped by the
# update path in ct/decluttarr.sh. It holds no secrets.
{
  printf 'DECLUTTARR_VERSION=%s\n' "$DECLUTTARR_VERSION"
  printf 'DECLUTTARR_DIGEST=%s\n' "$DECLUTTARR_DIGEST"
} >"${DECLUTTARR_DIR}/.env"
chmod 0600 "${DECLUTTARR_DIR}/.env"

# Seeded config (see header). Created only on first install: a reinstall
# must never clobber an operator's edited config.yaml, secrets.env or
# logs. Mode 0600 because config.yaml references the secret env vars by
# name and will hold your real *arr URLs; secrets.env holds the keys.
if [[ ! -f "${DECLUTTARR_DIR}/config/config.yaml" ]]; then
  cat >"${DECLUTTARR_DIR}/config/config.yaml" <<'EOF'
# Decluttarr v2 configuration - edit on this host, then restart:
#   systemctl restart decluttarr
# Docs: https://github.com/ManiMatter/decluttarr (README, latest branch)
#
# test_run stays true until you have reviewed VERBOSE logs: while true,
# Decluttarr only simulates removals. A job runs only when it is listed
# under jobs: below (uncomment/add entries deliberately; see the
# upstream README for every job and its options).
general:
  log_level: INFO
  test_run: true
  timer: 10

job_defaults:
  max_strikes: 3
  min_days_between_searches: 7
  max_concurrent_searches: 3

jobs:
  # No jobs enabled yet. Examples (uncomment deliberately):
  # remove_stalled:
  # remove_failed_downloads:
  # remove_orphans:

instances:
  # PLACEHOLDER - replace base_url with your real Sonarr URL (or delete
  # this entry and add your real instances), and put the API key in
  # secrets.env (same directory as docker-compose.yml). Until then this
  # entry is simply unreachable and Decluttarr retries it each cycle.
  sonarr:
    - base_url: "http://sonarr:8989"
      api_key: !ENV SONARR_API_KEY
  # radarr:
  #   - base_url: "http://radarr:7878"
  #     api_key: !ENV RADARR_API_KEY
  # lidarr:
  #   - base_url: "http://lidarr:8686"
  #     api_key: !ENV LIDARR_API_KEY
  # readarr:
  #   - base_url: "http://readarr:8787"
  #     api_key: !ENV READARR_API_KEY
  # whisparr:
  #   - base_url: "http://whisparr:6969"
  #     api_key: !ENV WHISPARR_API_KEY
  # sportarr:
  #   - base_url: "http://sportarr:1867"
  #     api_key: !ENV SPORTARR_API_KEY

download_clients:
  # Optional but recommended for accurate slow-download detection:
  # qbittorrent:
  #   - base_url: "http://qbittorrent:8080"
  #     api_key: !ENV QBITTORRENT_API_KEY
EOF
  chmod 0600 "${DECLUTTARR_DIR}/config/config.yaml"
fi

if [[ ! -f "${DECLUTTARR_DIR}/secrets.env" ]]; then
  # Empty placeholders only: fill in the real keys on the host. Compose
  # reads this file with env_file: below and Decluttarr resolves the
  # !ENV tags in config.yaml from its container environment. No secret
  # is ever generated or committed by this installer.
  cat >"${DECLUTTARR_DIR}/secrets.env" <<'EOF'
# Decluttarr API keys - fill in on this host (mode 0600), never commit.
# Referenced from config/config.yaml via !ENV tags. Restart after editing:
#   systemctl restart decluttarr
SONARR_API_KEY=
RADARR_API_KEY=
LIDARR_API_KEY=
READARR_API_KEY=
WHISPARR_API_KEY=
SPORTARR_API_KEY=
QBITTORRENT_API_KEY=
EOF
  chmod 0600 "${DECLUTTARR_DIR}/secrets.env"
fi

# TZ from the container itself (core sets it from the host timezone at
# creation); fall back to UTC rather than guessing a region. Decluttarr
# only uses TZ for log timestamps.
decluttarr_tz="UTC"
if [[ -s /etc/timezone ]]; then
  decluttarr_tz="$(tr -d '[:space:]' </etc/timezone)"
fi
[[ "$decluttarr_tz" =~ ^[A-Za-z0-9_+\-/]+$ ]] || decluttarr_tz="UTC"
printf 'TZ=%s\n' "$decluttarr_tz" >>"${DECLUTTARR_DIR}/.env"

cat >"${DECLUTTARR_DIR}/docker-compose.yml" <<'EOF'
services:
  decluttarr:
    image: ghcr.io/manimatter/decluttarr:${DECLUTTARR_VERSION}@${DECLUTTARR_DIGEST}
    container_name: decluttarr
    restart: unless-stopped
    env_file:
      - /opt/decluttarr/secrets.env
    environment:
      - TZ=${TZ}
    volumes:
      - /opt/decluttarr/config:/app/config
      - /opt/decluttarr/logs:/app/logs
EOF
chmod 0644 "${DECLUTTARR_DIR}/docker-compose.yml"
msg_ok "Installed Decluttarr ${DECLUTTARR_VERSION}"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/decluttarr.service <<'EOF'
[Unit]
Description=Decluttarr *arr queue cleaner (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/decluttarr
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Decluttarr Docker Image"
cd "$DECLUTTARR_DIR" || exit 1
$STD docker compose pull
msg_ok "Pulled Decluttarr Docker Image"

msg_info "Starting Decluttarr Service"
$STD systemctl enable --now decluttarr
msg_ok "Started Decluttarr Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the container was created. Decluttarr is
# headless (no HTTP interface to probe), so wait (bounded by an overall
# deadline) until the container stays running AND its logs show it
# reached the job loop - "Checking Instances" appears at startup and a
# "SKIP ... will retry next cycle" line proves an unreachable instance
# is being retried rather than the process having exited. The
# no-instances exit ("No valid Arr instances found") is a hard failure
# here precisely because the seeded placeholder should prevent it.
msg_info "Waiting for Decluttarr to reach its job loop"
decluttarr_ready=0
deadline=$(($(date +%s) + 180))
while (($(date +%s) < deadline)); do
  container_state="$(docker inspect -f '{{.State.Status}}' decluttarr 2>/dev/null || true)"
  decluttarr_logs="$(docker logs decluttarr 2>&1 || true)"
  case "$decluttarr_logs" in
  *"No valid Arr instances found"*)
    msg_error "Decluttarr exited: no valid *arr instances in /opt/decluttarr/config/config.yaml (check: docker logs decluttarr)"
    exit 1
    ;;
  esac
  if [[ "$container_state" == "running" ]]; then
    case "$decluttarr_logs" in
    *"Checking Instances"*)
      decluttarr_ready=1
      break
      ;;
    esac
  fi
  sleep 3
done
if [[ "$decluttarr_ready" != "1" ]]; then
  msg_error "Decluttarr did not reach its job loop (check: docker logs decluttarr; journalctl -u decluttarr -n 50)"
  exit 1
fi
msg_ok "Decluttarr is running (headless; configure *arr instances in /opt/decluttarr/config/config.yaml)"

motd_ssh
customize
cleanup_lxc

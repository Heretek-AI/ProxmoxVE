#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bassmaster187/TeslaLogger

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
# Pin the exact upstream stack files by hash AND by upstream commit, so
# the moving NET8 branch advancing cannot break verification (the files
# at this commit are immutable and hash to the values below; verified
# live when pinned). Re-verify before bumping the commit:
#   curl -fsSL https://raw.githubusercontent.com/bassmaster187/TeslaLogger/02e20499f2ff245c1d5241b24156ab29001e6259/docker-compose.yml | sha256sum
#   curl -fsSL https://raw.githubusercontent.com/bassmaster187/TeslaLogger/02e20499f2ff245c1d5241b24156ab29001e6259/.env | sha256sum
# ct/teslalogger.sh passes these same maintained values to the updater
# (TESLALOGGER_COMPOSE_URL / _SHA256, TESLALOGGER_ENV_URL / _SHA256), so
# existing installations pick up pin bumps on their next update instead
# of only ever using the hashes embedded at install time.
TESLALOGGER_DIR="/opt/teslalogger"
TESLALOGGER_UPSTREAM_COMMIT="02e20499f2ff245c1d5241b24156ab29001e6259"
TESLALOGGER_COMPOSE_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/${TESLALOGGER_UPSTREAM_COMMIT}/docker-compose.yml"
TESLALOGGER_COMPOSE_SHA256="c9555ba59051ec6a41c6a8adc64a030c1b7e1beb619b352e67224f863504cc26"
TESLALOGGER_ENV_URL="https://raw.githubusercontent.com/bassmaster187/TeslaLogger/${TESLALOGGER_UPSTREAM_COMMIT}/.env"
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
# Upstream's Docker setup creates backup/, mysql/ and invoices/ world-writable
# and the NET8 compose binds them into the app and MariaDB
# containers; both run as root inside the container (which maps to an
# unprivileged UID in this LXC). Owner (root) write is all they need —
# world-write would let any local user tamper with or delete the
# database, backups and invoices, so use 0700.
chmod 0700 \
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
# Maintained pins are passed in by ct/teslalogger.sh on every update
# (TESLALOGGER_COMPOSE_URL etc.), so existing installs track pin bumps
# in this repository instead of only the hashes embedded at install
# time. The commit-pinned defaults below are this install's fallback.
# Note the ${VAR:-default} form must not be quoted away — the caller
# exports these variables.
TESLALOGGER_UPSTREAM_COMMIT="02e20499f2ff245c1d5241b24156ab29001e6259"
COMPOSE_URL="${TESLALOGGER_COMPOSE_URL:-https://raw.githubusercontent.com/bassmaster187/TeslaLogger/02e20499f2ff245c1d5241b24156ab29001e6259/docker-compose.yml}"
COMPOSE_SHA256="${TESLALOGGER_COMPOSE_SHA256:-c9555ba59051ec6a41c6a8adc64a030c1b7e1beb619b352e67224f863504cc26}"
ENV_URL="${TESLALOGGER_ENV_URL:-https://raw.githubusercontent.com/bassmaster187/TeslaLogger/02e20499f2ff245c1d5241b24156ab29001e6259/.env}"
ENV_SHA256="${TESLALOGGER_ENV_SHA256:-cf55258a79a449c86a0f4fd1e958ed609621e83b49e8e133b239537d5802599b}"

cd "${TESLALOGGER_DIR}"

# Preserve an intentionally stopped service across the update.
was_active=1
if ! systemctl is-active --quiet teslalogger 2>/dev/null; then
  was_active=0
fi

# Rollback state is armed only after THIS attempt's backups exist
# (deployment_started=1) and uses attempt-unique backup names, so a
# failed download in a later attempt can never overwrite the live
# configuration B with a stale backup A left by an earlier failure.
deployment_started=0
attempt_id="$(date +%s)-$$"
backup_compose="${TESLALOGGER_DIR}/.docker-compose.yml.bak.${attempt_id}"
backup_env="${TESLALOGGER_DIR}/.env.bak.${attempt_id}"

restore_previous() {
  if [[ "${deployment_started}" -ne 1 ]]; then
    return 0
  fi
  trap - ERR
  printf 'teslalogger-update: failed; restoring the previous configuration.\n' >&2
  if ! cp "${backup_compose}" "${COMPOSE_FILE}" 2>/dev/null; then
    printf 'teslalogger-update: ERROR: failed to restore previous docker-compose.yml from %s\n' "${backup_compose}" >&2
    return 1
  fi
  if [[ -f "${backup_env}.had" ]]; then
    if ! cp "${backup_env}" "${ENV_FILE}" 2>/dev/null; then
      printf 'teslalogger-update: ERROR: failed to restore previous .env from %s\n' "${backup_env}" >&2
      return 1
    fi
    chmod 0600 "${ENV_FILE}" 2>/dev/null || true
  else
    rm -f "${ENV_FILE}"
  fi
  if [[ "${was_active}" -eq 1 ]]; then
    if ! systemctl start teslalogger 2>/dev/null; then
      printf 'teslalogger-update: WARNING: failed to restart teslalogger with the previous configuration; check: journalctl -u teslalogger\n' >&2
      return 1
    fi
  fi
}

on_err() {
  # restore_previous itself must never retrigger the trap.
  trap - ERR
  restore_previous
  exit 1
}
# NOTE: the ERR trap is armed only after this attempt's backups
# exist (step 4) — never before, so early failures (download,
# validation) exit without touching the live configuration.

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

# 2. Stage the effective environment as ${tmpdir}/.env: the upstream
# compose file requires service-level `env_file: .env`, which Compose
# resolves relative to the compose file — `--env-file` alone does not
# satisfy it. Prefer the operator's live .env (preserved edits) when
# staging for validation/pull; otherwise stage the verified new env.
if [[ -f "${ENV_FILE}" ]]; then
  cp "${ENV_FILE}" "${tmpdir}/.env"
else
  cp "${tmpdir}/.env.new" "${tmpdir}/.env"
fi
chmod 0600 "${tmpdir}/.env"

# 3. Validate the candidate compose file before deploying it, with
# the same project directory / env the pull below uses.
docker compose --project-directory "${tmpdir}" -f "${tmpdir}/docker-compose.yml" config >/dev/null

# 4. Back up the live configuration for THIS attempt (unique names),
# then arm rollback: from here on a failure restores these copies.
cp "${COMPOSE_FILE}" "${backup_compose}"
if [[ -f "${ENV_FILE}" ]]; then
  cp "${ENV_FILE}" "${backup_env}"
  chmod 0600 "${backup_env}"
  : >"${backup_env}.had"
else
  : >"${backup_env}"
  chmod 0600 "${backup_env}"
fi
# Backups complete: arm rollback from here on.
trap on_err ERR
# NOTE: deployment_started stays 0 until the moment of the swap
# itself (step 7): failures before the swap (validation, pinning,
# pull) must leave the live configuration and the running stack
# completely untouched.

# 5. Pin every running image by identity BEFORE the pull retargets
# the mutable :latest tags: for each service in the live compose
# file, record the image ID of its RUNNING container and tag it
# locally as <repo>:rollback-<short-id>, then rewrite the backup
# compose to reference those rollback tags. Restoring the backup
# then restarts the images that were actually running before this
# update — not the ones the pull just installed under :latest. The
# tag alone is not trustworthy here: a previous update whose pull
# failed midway may have retargeted :latest to a candidate image
# that never started, while the container still runs the older one;
# inspecting the tag would pin the never-started candidate and a
# later rollback would restart it again instead of the previous
# image. (The MariaDB image is already version-pinned upstream;
# tagging it too is harmless.) A service that is intentionally
# stopped (was_active=0) keeps the files-only behavior below: the
# tag inspect is best-effort and pinning failures only warn.
pin_previous_images() {
  local service img repo rollback_ref image_id failures=0 parsed=0 container_id
  while IFS=$'\t' read -r service img; do
    [[ -n "${img}" ]] || continue
    parsed=1
    repo="${img%:*}"
    image_id=""
    if [[ "${was_active}" -eq 1 ]]; then
      container_id="$(docker compose --project-directory "${TESLALOGGER_DIR}" -f "${COMPOSE_FILE}" ps -q "${service}" 2>/dev/null || true)"
      container_id="${container_id%%$'\n'*}"
      if [[ -n "${container_id}" ]]; then
        image_id="$(docker inspect -f '{{.Image}}' "${container_id}" 2>/dev/null || true)"
      fi
      if [[ ! "${image_id}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        printf 'teslalogger-update: WARNING: could not resolve running container image for service %s (%s).\n' "${service}" "${img}" >&2
        failures=1
        continue
      fi
    else
      image_id="$(docker image inspect -f '{{.Id}}' "${img}" 2>/dev/null || true)"
      if [[ ! "${image_id}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        printf 'teslalogger-update: WARNING: could not resolve image ID for %s.\n' "${img}" >&2
        failures=1
        continue
      fi
    fi
    rollback_ref="${repo}:rollback-${image_id:7:12}"
    if docker tag "${image_id}" "${rollback_ref}" 2>/dev/null; then
      # Rewrite this exact image reference in the backup only. A
      # failed rewrite (full disk, permissions) leaves the backup
      # naming the mutable :latest images, so a rollback could
      # restart the candidate instead of the previous image —
      # treat it as a pinning failure like a failed tag.
      if ! sed -i -E "s|(image:[[:space:]]*)${img//\//\\/}(:[A-Za-z0-9._-]+)?|\1${rollback_ref}|" "${backup_compose}"; then
        printf 'teslalogger-update: WARNING: failed to pin rollback image for %s.\n' "${img}" >&2
        failures=1
      fi
    else
      printf 'teslalogger-update: WARNING: failed to create rollback tag for %s.\n' "${img}" >&2
      failures=1
    fi
  done < <(awk '
    BEGIN { service = ""; service_indent = -1; in_services = 0 }
    /^services:[[:space:]]*$/ { in_services = 1; next }
    in_services && /^[^[:space:]]/ { in_services = 0; service = "" }
    in_services {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^[[:space:]]*[A-Za-z0-9._-]+:[[:space:]]*(#.*)?$/) {
        indent = match(line, /[^[:space:]]/) - 1
        if (service_indent == -1) service_indent = indent
        if (indent == service_indent) {
          service = line
          sub(/^[[:space:]]*/, "", service)
          sub(/:.*$/, "", service)
          next
        }
      }
      if (service != "" && line ~ /^[[:space:]]+image:[[:space:]]+[^[:space:]]+/) {
        img = line
        sub(/^[[:space:]]*image:[[:space:]]*/, "", img)
        split(img, parts, /[[:space:]]+/)
        printf "%s\t%s\n", service, parts[1]
      }
    }
  ' "${COMPOSE_FILE}")
  # An active service whose images could not even be enumerated must
  # not proceed unpinned; a stopped service stays files-only.
  if [[ "${was_active}" -eq 1 && "${parsed}" -ne 1 ]]; then
    printf 'teslalogger-update: WARNING: no service images found in %s to pin.\n' "${COMPOSE_FILE}" >&2
    failures=1
  fi
  return "${failures}"
}
if ! pin_previous_images; then
  if [[ "${was_active}" -eq 1 ]]; then
    # Without a pinned previous image a post-swap rollback could
    # restart the failed candidate (it owns :latest by then), so
    # refuse to proceed — before the pull, with the stack running.
    echo "ERROR: failed to pin previous image(s) for rollback; refusing to update" >&2
    exit 1
  fi
  echo "teslalogger-update: WARNING: previous image pinning incomplete; continuing files-only update of the stopped service" >&2
fi

# 6. Pull the new images while the current stack is still running.
# A failed pull leaves the running stack untouched — the ERR trap
# would restore the (already-pinned) backup and restart via systemd
# only when the service was active; when stopped it must not start
# containers or the unit (see step 7).
docker compose --project-directory "${tmpdir}" -f "${tmpdir}/docker-compose.yml" pull

# 7. Point of no return: swap in the verified compose file (keep the
# operator's .env edits — APPDATA_PATH, ports, timezone, Watchtower
# token — if one already exists). A stopped service stays stopped:
# never run `docker compose up` outside systemd here, or containers
# would run while teslalogger.service reports inactive.
deployment_started=1
cp "${tmpdir}/docker-compose.yml" "${COMPOSE_FILE}"
if [[ ! -f "${ENV_FILE}" ]]; then
  install -m 0600 "${tmpdir}/.env.new" "${ENV_FILE}"
else
  chmod 0600 "${ENV_FILE}"
fi
if [[ "${was_active}" -eq 1 ]]; then
  systemctl restart teslalogger
fi

# The candidate is live; drop the rollback backups and the ERR trap.
trap - ERR
rm -f "${backup_compose}" "${backup_env}" "${backup_env}.had"
printf 'TeslaLogger stack updated (compose file refreshed from upstream commit %s; data and settings preserved).\n' "${TESLALOGGER_UPSTREAM_COMMIT}"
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
# .env can acquire a real Watchtower token: operator-only (0600).
# The compose file carries no secret and stays 0644.
chmod 0644 "${TESLALOGGER_DIR}/docker-compose.yml"
chmod 0600 "${TESLALOGGER_DIR}/.env"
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

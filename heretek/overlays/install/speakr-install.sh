#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/murtaza-nasir/speakr

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (misc/build.func fetches misc/install.func and exports its
# contents), like every other install/*-install.sh; the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Speakr is delivered upstream as the pre-built Docker image
# learnedmachine/speakr driven by docker-compose.yml + .env; there is no
# supported bare-metal install, so the stack is deployed with Docker
# Compose (same shape as the upstream Quick Start). The compose file is
# pinned to upstream release v0.12.2 and verified against the SHA-256 of
# that file at the tag (re-verify before bumping: curl the same URL at
# the new tag and compare). The image is the pinned 0.12.2-lite tag
# (~350 MB, no PyTorch): every feature works, and Inquire Mode falls back
# to text search unless EMBEDDING_BASE_URL is set (upstream README).
# Named volumes (speakr-uploads/speakr-instance) are used instead of
# upstream's ./uploads + ./instance bind mounts: verified locally, the
# image entrypoint's chmod of bind-mounted data dirs fails whenever the
# host owner differs from the container user (restart loop), while named
# volumes boot cleanly.
SPEAKR_VERSION="0.12.2"
SPEAKR_TAG="v0.12.2"
SPEAKR_COMPOSE_URL="https://raw.githubusercontent.com/murtaza-nasir/speakr/${SPEAKR_TAG}/config/docker-compose.example.yml"
SPEAKR_COMPOSE_SHA256="b18d0f1ed5cb2b1b6e8a1c55d5d195b04421e50fcf520a2765c4dd19f7c9ea3c"
SPEAKR_DIR="/opt/speakr"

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

msg_info "Installing Speakr ${SPEAKR_VERSION}"
install -d -m 0755 "$SPEAKR_DIR"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --remove-on-error -o "${SPEAKR_DIR}/docker-compose.yml.tmp" \
  "$SPEAKR_COMPOSE_URL"
if ! echo "${SPEAKR_COMPOSE_SHA256}  ${SPEAKR_DIR}/docker-compose.yml.tmp" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Downloaded docker-compose.yml failed SHA-256 verification; refusing to install."
  rm -f "${SPEAKR_DIR}/docker-compose.yml.tmp"
  exit 1
fi
mv "${SPEAKR_DIR}/docker-compose.yml.tmp" "${SPEAKR_DIR}/docker-compose.yml"
# Pin the image to the verified release (upstream ships ':latest') and
# switch the default bind mounts to named volumes; the named volumes are
# declared at the end of the upstream file. Data stays in the volumes, so
# updates never touch it.
sed -i "s|image: learnedmachine/speakr:latest|image: learnedmachine/speakr:${SPEAKR_VERSION}-lite|" \
  "${SPEAKR_DIR}/docker-compose.yml"
sed -i 's|- \./uploads:/data/uploads|- speakr-uploads:/data/uploads|; s|- \./instance:/data/instance|- speakr-instance:/data/instance|' \
  "${SPEAKR_DIR}/docker-compose.yml"
chmod 0644 "${SPEAKR_DIR}/docker-compose.yml"
msg_ok "Downloaded docker-compose.yml (SHA-256 verified)"

# Even the lite image refuses to start while TRANSCRIPTION_API_KEY and
# TEXT_MODEL_API_KEY are empty (verified: it restart-loops with 'No
# transcription service configured!'). Write clearly-marked placeholder
# keys so the app boots unattended; the operator replaces them with real
# keys in /opt/speakr/.env and restarts. The admin password is generated
# per install (never a published default) and stored mode 600 next to
# .env; upstream creates the Site admin from these values on first start.
# Speakr signs in by email, so the bootstrap email must match the
# generated password file. Unattended overrides: var_speakr_admin_email,
# var_speakr_admin_username, var_speakr_admin_password, var_speakr_transcription_api_key,
# var_speakr_text_model_api_key, var_speakr_transcription_model,
# var_speakr_text_model_name. The placeholder keys below are inert (they
# only let the app boot); transcription/summaries fail until real keys
# are set, which is surfaced in the finish messages and JSON notes.
msg_info "Generating Admin Credentials"
SPEAKR_ADMIN_USERNAME="${var_speakr_admin_username:-admin}"
SPEAKR_ADMIN_EMAIL="${var_speakr_admin_email:-admin@example.com}"
SPEAKR_ADMIN_PASSWORD="${var_speakr_admin_password:-}"
if [[ -z "$SPEAKR_ADMIN_PASSWORD" ]]; then
  SPEAKR_ADMIN_PASSWORD="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 32)"
fi
[[ -n "$SPEAKR_ADMIN_PASSWORD" && ${#SPEAKR_ADMIN_PASSWORD} -ge 8 ]] || {
  msg_error "Admin password is empty or shorter than 8 characters (upstream minimum); refusing to install."
  exit 1
}
SPEAKR_TRANSCRIPTION_API_KEY="${var_speakr_transcription_api_key:-sk-REPLACE-WITH-YOUR-OPENAI-API-KEY}"
SPEAKR_TEXT_MODEL_API_KEY="${var_speakr_text_model_api_key:-sk-or-REPLACE-WITH-YOUR-OPENROUTER-API-KEY}"
SPEAKR_TRANSCRIPTION_MODEL="${var_speakr_transcription_model:-gpt-4o-transcribe-diarize}"
SPEAKR_TEXT_MODEL_NAME="${var_speakr_text_model_name:-openai/gpt-4o-mini}"

# Docker Compose dotenv parsing interpolates $VAR/${VAR} in unquoted
# (and plain double-quoted) values and truncates at " #", so a custom
# password such as 'Correct$horse2026' would reach Speakr as just
# 'Correct' -- and fail upstream's minimum length -- while admin.creds
# recorded the original. Serialize every override literally:
# double-quote it and escape backslash, double-quote and dollar
# (verified against `docker compose config`: Compose decodes exactly
# those escapes, so the value Speakr receives equals admin.creds).
# Line breaks cannot round-trip through the line-based .env/admin.creds
# files, so reject them explicitly instead of silently mangling them.
speakr_env_quote() {
  local v="$1"
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  v=${v//\$/\\\$}
  printf '"%s"' "$v"
}
for SPEAKR_CHECK_VALUE in \
  "$SPEAKR_ADMIN_USERNAME" "$SPEAKR_ADMIN_EMAIL" "$SPEAKR_ADMIN_PASSWORD" \
  "$SPEAKR_TRANSCRIPTION_API_KEY" "$SPEAKR_TEXT_MODEL_API_KEY" \
  "$SPEAKR_TRANSCRIPTION_MODEL" "$SPEAKR_TEXT_MODEL_NAME"; do
  case "$SPEAKR_CHECK_VALUE" in
  *$'\n'* | *$'\r'*)
    msg_error "A Speakr configuration value contains a line break; refusing to write a truncated .env/admin.creds. Remove CR/LF from the override and retry."
    exit 1
    ;;
  *)
    # No CR/LF present; the value is safe to serialize into .env.
    ;;
  esac
done
(
  umask 077
  {
    printf '# Speakr admin credentials (generated at install; mode 600).\n'
    printf '# Sign in at <container-ip>:8899/login with the email below.\n'
    printf 'username=%s\n' "$SPEAKR_ADMIN_USERNAME"
    printf 'email=%s\n' "$SPEAKR_ADMIN_EMAIL"
    printf 'password=%s\n' "$SPEAKR_ADMIN_PASSWORD"
  } >"${SPEAKR_DIR}/admin.creds"
  {
    printf '# Speakr environment (mode 600). Edit the API keys, then restart:\n'
    printf '#   systemctl restart speakr\n'
    printf '# Placeholder keys let the app boot; transcription and summaries\n'
    printf '# fail until real keys are set here.\n'
    printf 'ADMIN_USERNAME=%s\n' "$(speakr_env_quote "$SPEAKR_ADMIN_USERNAME")"
    printf 'ADMIN_EMAIL=%s\n' "$(speakr_env_quote "$SPEAKR_ADMIN_EMAIL")"
    printf 'ADMIN_PASSWORD=%s\n' "$(speakr_env_quote "$SPEAKR_ADMIN_PASSWORD")"
    printf 'ALLOW_REGISTRATION=false\n'
    printf 'TRANSCRIPTION_API_KEY=%s\n' "$(speakr_env_quote "$SPEAKR_TRANSCRIPTION_API_KEY")"
    printf 'TRANSCRIPTION_BASE_URL=https://api.openai.com/v1\n'
    printf 'TRANSCRIPTION_MODEL=%s\n' "$(speakr_env_quote "$SPEAKR_TRANSCRIPTION_MODEL")"
    printf 'TEXT_MODEL_BASE_URL=https://openrouter.ai/api/v1\n'
    printf 'TEXT_MODEL_API_KEY=%s\n' "$(speakr_env_quote "$SPEAKR_TEXT_MODEL_API_KEY")"
    printf 'TEXT_MODEL_NAME=%s\n' "$(speakr_env_quote "$SPEAKR_TEXT_MODEL_NAME")"
  } >"${SPEAKR_DIR}/.env"
) || {
  msg_error "Failed to write Speakr configuration"
  exit 1
}
chmod 600 "${SPEAKR_DIR}/admin.creds" "${SPEAKR_DIR}/.env"
msg_ok "Generated Admin Credentials"

# Re-pull/update helper used by update_script in ct/speakr.sh. Data lives
# in named volumes, so no backup step is needed; it only re-pulls the
# image named in the installed docker-compose.yml and recreates the
# container. That installed file is the version gate for existing
# installs: edit its image tag there (then run the update) to move
# releases. Bumping SPEAKR_VERSION (and the compose SHA-256) in this
# installer only affects new installations.
cat >"${SPEAKR_DIR}/speakr-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/speakr
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u speakr.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod +x "${SPEAKR_DIR}/speakr-update.src"

msg_info "Creating systemd service"
cat >/etc/systemd/system/speakr.service <<'SVCEOF'
[Unit]
Description=Speakr AI transcription (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/speakr
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

# Start now (failure propagates and fails the install) so the login page
# printed afterwards is live, not just enabled for next boot. The app can
# take a minute to initialize its database on first start.
msg_info "Starting Speakr"
$STD docker compose -f "${SPEAKR_DIR}/docker-compose.yml" --env-file "${SPEAKR_DIR}/.env" pull
$STD systemctl enable --now speakr
SPEAKR_READY_DEADLINE=$((SECONDS + 180))
while ((SECONDS < SPEAKR_READY_DEADLINE)); do
  if curl -fs --connect-timeout 3 --max-time 5 http://127.0.0.1:8899/login >/dev/null 2>&1; then
    break
  fi
  sleep 3
done
curl -fs --connect-timeout 3 --max-time 5 http://127.0.0.1:8899/login >/dev/null 2>&1 || {
  msg_error "Speakr did not become ready on port 8899; check: journalctl -u speakr"
  exit 1
}
msg_ok "Started Speakr"

motd_ssh
customize
cleanup_lxc

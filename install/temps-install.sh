#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://temps.sh/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release. v0.1.0-beta.68 is the newest signed release at
# time of writing: every tarball ships a .sha256 asset next to a Sigstore
# bundle (gate in upstream deploy.sh), while the newest stable (v0.0.8)
# predates signing and is amd64-only. "beta" is upstream's default install
# channel. The hashes below are the published .sha256 assets for this tag —
# re-verify both before bumping. The same pin lives in the in-container
# updater written below (temps-update-src); keep the two in sync.
TEMPS_VERSION="v0.1.0-beta.68"
TEMPS_SHA256_AMD64="5e15899741b81928514dc0f4341b5440428447201d0bd3753355d0c82ddaa4f9"
TEMPS_SHA256_ARM64="c1445388a23a7b7ee46ecdcf468ee653f7a15e3cd99ac953af5963e1a19ecd51"
TEMPS_IMAGE="timescale/timescaledb-ha:pg18"
TEMPS_DB_PORT="5432"
TEMPS_CONSOLE_PORT="8081"
TEMPS_IP="${IP:-${LOCAL_IP:-}}"
if [[ -z "$TEMPS_IP" ]]; then
  msg_error "Could not determine the container IP address."
  exit 1
fi
# Plain-HTTP console origin on the LAN by default; terminate TLS at a
# reverse proxy for public HTTPS. Native Temps TLS needs a TLS listener
# address (TEMPS_TLS_ADDRESS / --tls-address) configured on the service.
# The external scheme is a validated operator knob (TEMPS_SCHEME,
# default http) so the clear-text scheme behind --external-url is a
# deliberate, documented choice (Sonar shell:S5332), set it to https
# only when a TLS-terminating proxy fronts the published ports. The
# loopback health probe below always stays plain HTTP: this installer
# configures no TLS listener on the console port itself.
TEMPS_SCHEME="${TEMPS_SCHEME:-http}"
case "$TEMPS_SCHEME" in
http | https) ;;
*)
  msg_error "Invalid TEMPS_SCHEME: ${TEMPS_SCHEME}"
  exit 1
  ;;
esac
TEMPS_EXTERNAL_URL="${TEMPS_SCHEME}://${TEMPS_IP}"
TEMPS_DOMAIN="${TEMPS_IP//./-}.sslip.io"

msg_info "Creating User"
id -u temps >/dev/null 2>&1 || useradd --system --create-home --home-dir /var/lib/temps --shell /usr/sbin/nologin temps
msg_ok "Created User"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl \
  postgresql-client
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
usermod -aG docker temps
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done
docker info >/dev/null 2>&1 || {
  msg_error "Docker daemon is not running after install."
  exit 1
}
msg_ok "Installed Docker"

TEMPS_ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
case "$TEMPS_ARCH" in
amd64 | x86_64)
  TEMPS_ASSET="temps-linux-amd64.tar.gz"
  TEMPS_SHA256="$TEMPS_SHA256_AMD64"
  ;;
arm64 | aarch64)
  TEMPS_ASSET="temps-linux-arm64.tar.gz"
  TEMPS_SHA256="$TEMPS_SHA256_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: ${TEMPS_ARCH}"
  exit 1
  ;;
esac

msg_info "Downloading Temps ${TEMPS_VERSION}"
install -d -m 0755 /opt/temps/bin /etc/temps
TEMPS_TMP="$(mktemp -d)"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error \
  -o "$TEMPS_TMP/$TEMPS_ASSET" \
  "https://github.com/gotempsh/temps/releases/download/${TEMPS_VERSION}/${TEMPS_ASSET}" || {
    msg_error "Download failed."
    rm -rf "$TEMPS_TMP"
    exit 1
  }
if ! printf '%s  %s\n' "$TEMPS_SHA256" "$TEMPS_TMP/$TEMPS_ASSET" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum mismatch for ${TEMPS_ASSET}; refusing to install."
  rm -rf "$TEMPS_TMP"
  exit 1
fi
tar -xzf "$TEMPS_TMP/$TEMPS_ASSET" -C /opt/temps/bin || {
  msg_error "Failed to extract the Temps binary."
  rm -rf "$TEMPS_TMP"
  exit 1
}
rm -rf "$TEMPS_TMP"
chmod +x /opt/temps/bin/temps
chown -R temps:temps /opt/temps
printf '%s\n' "$TEMPS_VERSION" >/opt/temps/VERSION
/opt/temps/bin/temps --version >/dev/null 2>&1 || {
  msg_error "Downloaded Temps binary does not run on this host."
  exit 1
}
msg_ok "Installed Temps ${TEMPS_VERSION}"

# Pinned re-download updater used by update_script in ct/temps.sh. Mirrors
# the install-time download above (same pin, same hashes) so /usr/bin/update
# goes through the same SHA-256 gate before replacing the binary.
msg_info "Creating Updater"
cat >/opt/temps/temps-update-src <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
VERSION="v0.1.0-beta.68"
SHA256_AMD64="5e15899741b81928514dc0f4341b5440428447201d0bd3753355d0c82ddaa4f9"
SHA256_ARM64="c1445388a23a7b7ee46ecdcf468ee653f7a15e3cd99ac953af5963e1a19ecd51"
ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
case "$ARCH" in
amd64 | x86_64)
  ASSET="temps-linux-amd64.tar.gz"
  SHA256="$SHA256_AMD64"
  ;;
arm64 | aarch64)
  ASSET="temps-linux-arm64.tar.gz"
  SHA256="$SHA256_ARM64"
  ;;
*)
  printf 'Unsupported architecture: %s\n' "$ARCH" >&2
  exit 1
  ;;
esac

INSTALLED=""
[[ -f /opt/temps/VERSION ]] && INSTALLED="$(cat /opt/temps/VERSION)"
if [[ "$INSTALLED" == "$VERSION" ]]; then
  printf 'Temps %s is already installed.\n' "$VERSION"
  exit 0
fi

URL="https://github.com/gotempsh/temps/releases/download/${VERSION}/${ASSET}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
printf 'Updating Temps to %s...\n' "$VERSION"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "$TMP/$ASSET" "$URL"
if ! printf '%s  %s\n' "$SHA256" "$TMP/$ASSET" | sha256sum -c - >/dev/null 2>&1; then
  printf 'Checksum mismatch for %s; refusing to install.\n' "$ASSET" >&2
  exit 1
fi
systemctl stop temps 2>/dev/null || true
tar -xzf "$TMP/$ASSET" -C /opt/temps/bin
chown -R temps:temps /opt/temps/bin
chmod +x /opt/temps/bin/temps
printf '%s\n' "$VERSION" >/opt/temps/VERSION
systemctl start temps || {
  printf 'Temps failed to start after update; check journalctl -u temps.\n' >&2
  exit 1
}
UPDATEEOF
chmod +x /opt/temps/temps-update-src
msg_ok "Created Updater"

msg_info "Setting Up Database"
# Recover the database password from an existing install (service env file,
# then the container's own environment) so reinstalls keep talking to the
# same data; generate a fresh one only for a brand-new database.
TEMPS_DB_PASS=""
if [[ -f /etc/temps/temps.env ]]; then
  TEMPS_DB_PASS="$(sed -n 's/^TEMPS_DATABASE_URL="postgresql:\/\/temps:\([^"]*\)@.*/\1/p' /etc/temps/temps.env | head -n 1)"
fi
if [[ -z "$TEMPS_DB_PASS" ]] && docker container inspect temps-timescaledb >/dev/null 2>&1; then
  TEMPS_DB_PASS="$(docker inspect temps-timescaledb | sed -n 's/.*"POSTGRES_PASSWORD=\([^"]*\)".*/\1/p' | head -n 1)"
fi
[[ -z "$TEMPS_DB_PASS" ]] && TEMPS_DB_PASS="$(openssl rand -hex 32)"
TEMPS_DB_URL="postgresql://temps:${TEMPS_DB_PASS}@127.0.0.1:${TEMPS_DB_PORT}/temps?sslmode=disable"

if docker container inspect temps-timescaledb >/dev/null 2>&1; then
  docker start temps-timescaledb >/dev/null 2>&1 || true
else
  docker run -d --name temps-timescaledb --restart unless-stopped --shm-size=2g \
    -e POSTGRES_USER=temps -e POSTGRES_PASSWORD="$TEMPS_DB_PASS" -e POSTGRES_DB=temps \
    -p "127.0.0.1:${TEMPS_DB_PORT}:5432" \
    -v temps-db-data:/home/postgres/pgdata/data "$TEMPS_IMAGE" >/dev/null || {
      msg_error "Failed to start the TimescaleDB container."
      exit 1
    }
fi

DB_READY=""
for _ in $(seq 1 60); do
  if docker exec temps-timescaledb pg_isready -U temps >/dev/null 2>&1; then
    DB_READY="yes"
    break
  fi
  sleep 2
done
[[ -n "$DB_READY" ]] || {
  msg_error "TimescaleDB did not become ready; check: docker logs temps-timescaledb"
  exit 1
}

# Postgres ignores POSTGRES_PASSWORD on an existing volume, so force the
# role password to match the service env file (same reconciliation as
# upstream deploy.sh), then verify over a password-checked TCP connection.
TEMPS_DB_PASS_ESCAPED="${TEMPS_DB_PASS//\'/\'\'}"
DB_OK=""
for _ in $(seq 1 30); do
  if docker exec temps-timescaledb psql -U temps -d temps -v ON_ERROR_STOP=1 \
    -c "ALTER USER temps WITH PASSWORD '${TEMPS_DB_PASS_ESCAPED}';" >/dev/null 2>&1 &&
    PGPASSWORD="$TEMPS_DB_PASS" psql -h 127.0.0.1 -p "$TEMPS_DB_PORT" -U temps -d temps -tAc 'SELECT 1' >/dev/null 2>&1; then
    DB_OK="yes"
    break
  fi
  sleep 2
done
[[ -n "$DB_OK" ]] || {
  msg_error "Could not reconcile the TimescaleDB password (TCP auth check failed)."
  exit 1
}
msg_ok "Database Ready"

msg_info "Writing Service Environment"
# Preserve unrelated operator settings (e.g. TEMPS_TELEMETRY=0) on
# reinstall: only TEMPS_DATABASE_URL is rewritten. A fresh install gets
# the header plus the database URL.
TEMPS_ENV_FILE="/etc/temps/temps.env"
if [[ -f "$TEMPS_ENV_FILE" ]]; then
  TEMPS_ENV_TMP="$(mktemp)"
  if grep -q '^TEMPS_DATABASE_URL=' "$TEMPS_ENV_FILE"; then
    # Escape sed replacement metacharacters (backslash, then &, then
    # the | delimiter) so a recovered password containing any of them
    # is written literally instead of expanding to the matched text.
    TEMPS_DB_URL_SED="${TEMPS_DB_URL//\\/\\\\}"
    TEMPS_DB_URL_SED="${TEMPS_DB_URL_SED//&/\\&}"
    TEMPS_DB_URL_SED="${TEMPS_DB_URL_SED//|/\\|}"
    sed "s|^TEMPS_DATABASE_URL=.*|TEMPS_DATABASE_URL=\"${TEMPS_DB_URL_SED}\"|" "$TEMPS_ENV_FILE" >"$TEMPS_ENV_TMP"
  else
    cat "$TEMPS_ENV_FILE" >"$TEMPS_ENV_TMP"
    # An existing final line without a trailing newline would glue
    # the new assignment onto it; separate them with a newline.
    if [[ -s "$TEMPS_ENV_TMP" && -n "$(tail -c 1 "$TEMPS_ENV_TMP" 2>/dev/null)" ]]; then
      printf '\n' >>"$TEMPS_ENV_TMP"
    fi
    printf 'TEMPS_DATABASE_URL="%s"\n' "$TEMPS_DB_URL" >>"$TEMPS_ENV_TMP"
  fi
  cat "$TEMPS_ENV_TMP" >"$TEMPS_ENV_FILE"
  rm -f "$TEMPS_ENV_TMP"
else
  # Create with mode 0600 before writing the secret: `cat >` alone
  # would create the file with the umask mode (0644 under umask 022)
  # and expose the database password until the chmod below.
  install -m 600 /dev/null "$TEMPS_ENV_FILE"
  cat >"$TEMPS_ENV_FILE" <<EOF
# Written by the Temps installer; secrets for temps.service, loaded by
# systemd as root before dropping to User=temps. Keep root-owned, mode 0600.
TEMPS_DATABASE_URL="${TEMPS_DB_URL}"
EOF
fi
chown root:root "$TEMPS_ENV_FILE"
chmod 600 "$TEMPS_ENV_FILE"
msg_ok "Wrote Service Environment"

# Admin account for `temps setup`. Prompt on interactive installs (empty
# answer keeps the default); unattended installs can preset
# var_temps_admin_email / var_temps_admin_password. On reinstalls the
# stored credentials are reused so setup is never re-applied to a healthy
# install (upstream preserves an existing administrator's password).
#
# Retry consistency: once the grounding key exists the administrator may
# already be committed (upstream setup commits it before its fallible
# settings writes), so the saved credential pair is authoritative for
# setup arguments. A prompt/var override is only accepted before any
# administrator exists; after that, changing the saved pair would leave
# temps.creds describing different credentials than setup used. The
# persisted pair below therefore always matches what setup receives.
TEMPS_CREDS_FILE="$HOME/temps.creds"
TEMPS_SAVED_ADMIN_EMAIL=""
TEMPS_SAVED_ADMIN_PASSWORD=""
if [[ -f "$TEMPS_CREDS_FILE" ]]; then
  TEMPS_SAVED_ADMIN_EMAIL="$(sed -n 's/^admin_email=//p' "$TEMPS_CREDS_FILE" | head -n 1)"
  TEMPS_SAVED_ADMIN_PASSWORD="$(sed -n 's/^admin_password=//p' "$TEMPS_CREDS_FILE" | head -n 1)"
fi

TEMPS_DATA_DIR="/var/lib/temps/data"
install -d -o temps -g temps -m 0755 "$TEMPS_DATA_DIR"

# A human administrator is an active (deleted_at IS NULL) row with a
# password hash and the admin role. The system user (id=0, no password)
# created before the administrator must never count as completed setup.
db_admin_count() {
  docker exec temps-timescaledb psql -U temps -d temps -h /var/run/postgresql -tAc "SELECT count(*) FROM users u JOIN user_roles ur ON ur.user_id = u.id JOIN roles r ON r.id = ur.role_id WHERE r.name = 'admin' AND u.deleted_at IS NULL AND u.password_hash IS NOT NULL AND u.password_hash <> ''" 2>/dev/null | tr -d '[:space:]'
}

TEMPS_ADMIN_EMAIL="${var_temps_admin_email:-admin@${TEMPS_IP}}"
TEMPS_ADMIN_PASSWORD="${var_temps_admin_password:-}"
TEMPS_EXISTING_ADMIN_COUNT=""
[[ -f "${TEMPS_DATA_DIR}/encryption_key" ]] && TEMPS_EXISTING_ADMIN_COUNT="$(db_admin_count)"
if [[ "$TEMPS_EXISTING_ADMIN_COUNT" =~ ^[0-9]+$ && "$TEMPS_EXISTING_ADMIN_COUNT" -gt 0 ]]; then
  # An administrator is already committed: setup arguments must be
  # the saved pair (or the defaults when nothing was saved).
  [[ -n "$TEMPS_SAVED_ADMIN_EMAIL" ]] && TEMPS_ADMIN_EMAIL="$TEMPS_SAVED_ADMIN_EMAIL"
  [[ -n "$TEMPS_SAVED_ADMIN_PASSWORD" ]] && TEMPS_ADMIN_PASSWORD="$TEMPS_SAVED_ADMIN_PASSWORD"
else
  read -rp "${TAB3}Admin email [${TEMPS_ADMIN_EMAIL}]: " TEMPS_ADMIN_EMAIL_INPUT || TEMPS_ADMIN_EMAIL_INPUT=""
  [[ -n "$TEMPS_ADMIN_EMAIL_INPUT" ]] && TEMPS_ADMIN_EMAIL="$TEMPS_ADMIN_EMAIL_INPUT"
  if [[ -z "$TEMPS_ADMIN_PASSWORD" ]]; then
    TEMPS_ADMIN_PASSWORD="$TEMPS_SAVED_ADMIN_PASSWORD"
  fi
fi
[[ -z "$TEMPS_ADMIN_PASSWORD" ]] && TEMPS_ADMIN_PASSWORD="$(openssl rand -hex 24)"
if ! [[ "$TEMPS_ADMIN_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]]; then
  msg_error "Invalid admin email: ${TEMPS_ADMIN_EMAIL}"
  exit 1
fi

# Persist the exact credential pair passed to setup BEFORE the first
# attempt, so a retry reuses it. upstream setup creates system user
# id=0 and commits the administrator before its fallible settings
# writes; if it fails after the administrator commit, a retry must
# reuse the same password (upstream preserves an existing
# administrator's password). Never overwrite a usable saved pair on
# a healthy reinstall, where no setup is pending below. A
# pre-existing file with no usable password is repaired, or the
# generated password would be lost on every retry exactly as if the
# file had never been written.
if [[ ! -f "$TEMPS_CREDS_FILE" ]] || ! grep -q '^admin_password=.' "$TEMPS_CREDS_FILE"; then
  cat >"$TEMPS_CREDS_FILE" <<EOF
# Temps installer-generated credentials (root only). The database password
# lives in /etc/temps/temps.env (also root only, mode 0600).
admin_email=${TEMPS_ADMIN_EMAIL}
admin_password=${TEMPS_ADMIN_PASSWORD}
EOF
  chmod 600 "$TEMPS_CREDS_FILE"
fi

# Completed setup evidence in the persisted settings row (id=1, JSON
# data): update_app_settings sets setup_complete=true together with
# the preview domain and external URL. Rows written before the
# setup_complete field existed carry serde's false default, so a
# non-default preview domain (upstream default is "localho.st") also
# proves the settings write landed — the same distinction upstream's
# completed_preview_domain makes. No row / default domain means the
# settings write never landed.
db_setup_settings_complete() {
  docker exec temps-timescaledb psql -U temps -d temps -h /var/run/postgresql -tAc "SELECT CASE WHEN data->>'setup_complete' = 'true' OR coalesce(data->>'preview_domain', '') NOT IN ('', 'localho.st') THEN 'yes' ELSE '' END FROM settings WHERE id = 1" 2>/dev/null | tr -d '[:space:]'
}

TEMPS_SETUP_MARKER="/var/lib/temps/.temps-setup-complete"
SETUP_DONE=""
if [[ -f "$TEMPS_SETUP_MARKER" && -f "${TEMPS_DATA_DIR}/encryption_key" ]]; then
  SETUP_DONE="yes"
elif [[ -f "${TEMPS_DATA_DIR}/encryption_key" ]]; then
  # Legacy installs predate the marker. A committed administrator
  # alone does NOT prove setup completed: upstream commits the
  # administrator transaction before its fallible settings write, so
  # an interrupted first setup can leave an administrator behind
  # with no (or default) persisted settings. Only take the legacy
  # shortcut when the settings write itself is verified persisted;
  # otherwise fall through and re-run setup to complete it (the
  # saved credentials above are reused, and upstream preserves an
  # existing administrator's password on re-run).
  ADMIN_COUNT="$(db_admin_count)"
  if [[ "$ADMIN_COUNT" =~ ^[0-9]+$ && "$ADMIN_COUNT" -gt 0 && "$(db_setup_settings_complete)" == "yes" ]]; then
    SETUP_DONE="yes"
  fi
fi

if [[ -z "$SETUP_DONE" ]]; then
  msg_info "Configuring Temps"
  runuser -u temps -- env HOME=/var/lib/temps \
    TEMPS_DATABASE_URL="$TEMPS_DB_URL" TEMPS_ADMIN_PASSWORD="$TEMPS_ADMIN_PASSWORD" \
    /opt/temps/bin/temps setup --auto --admin-email "$TEMPS_ADMIN_EMAIL" \
    --wildcard-domain "*.${TEMPS_DOMAIN}" --external-url "$TEMPS_EXTERNAL_URL" \
    --tls-mode external --skip-dns-records --skip-git --non-interactive \
    --data-dir "$TEMPS_DATA_DIR" || {
      msg_error "Temps setup failed; re-run the installer to retry."
      exit 1
    }
  install -d -o temps -g temps -m 0755 /var/lib/temps
  printf 'setup complete\n' >"$TEMPS_SETUP_MARKER"
  chown temps:temps "$TEMPS_SETUP_MARKER"
  chmod 600 "$TEMPS_SETUP_MARKER"
  msg_ok "Configured Temps"
fi

# Upstream copies the encryption key next to the working directory, and the
# geo plugin opens GeoLite2-City.mmdb relative to it; bridge both copies.
if [[ -f "${TEMPS_DATA_DIR}/encryption_key" ]]; then
  install -o temps -g temps -m 0600 "${TEMPS_DATA_DIR}/encryption_key" /var/lib/temps/encryption_key
fi
for TEMPS_GEO_DB in GeoLite2-City.mmdb GeoLite2-ASN.mmdb; do
  if [[ -f "${TEMPS_DATA_DIR}/${TEMPS_GEO_DB}" && ! -e "/var/lib/temps/${TEMPS_GEO_DB}" ]]; then
    ln -s "${TEMPS_DATA_DIR}/${TEMPS_GEO_DB}" "/var/lib/temps/${TEMPS_GEO_DB}"
  fi
done
chown -R temps:temps /var/lib/temps

msg_info "Creating Service"
cat >/etc/systemd/system/temps.service <<EOF
[Unit]
Description=Temps Platform Server
After=network.target docker.service
Wants=docker.service

[Service]
Type=simple
User=temps
Group=temps
WorkingDirectory=/var/lib/temps
# Database URL (root-only); never put secrets in this unit.
EnvironmentFile=/etc/temps/temps.env
Environment=HOME=/var/lib/temps
ExecStart=/opt/temps/bin/temps serve \\
  --address="0.0.0.0:80" \\
  --data-dir="/var/lib/temps/data" \\
  --console-address="0.0.0.0:${TEMPS_CONSOLE_PORT}" \\
  --disable-https-redirect
Restart=always
RestartSec=5
LimitNOFILE=65535
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now temps ||
  msg_warn "Temps installed but failed to start; check journalctl -u temps."
msg_ok "Created Service"

msg_info "Waiting for Temps"
TEMPS_HEALTH_URL="http://127.0.0.1:${TEMPS_CONSOLE_PORT}/readyz"
TEMPS_HEALTHY=""
for _ in $(seq 1 30); do
  if curl --proto '=http' -fsS --max-time 3 "$TEMPS_HEALTH_URL" >/dev/null 2>&1; then
    TEMPS_HEALTHY="yes"
    break
  fi
  sleep 2
done
if [[ -n "$TEMPS_HEALTHY" ]]; then
  msg_ok "Temps is healthy"
else
  msg_warn "Temps did not answer its health check yet; watch it with: journalctl -u temps -f"
fi

motd_ssh
customize
cleanup_lxc

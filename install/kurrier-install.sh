#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/kurrier-org/kurrier

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

KURRIER_VERSION="v4.4.1"
KURRIER_DIR="/opt/kurrier"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  gnupg \
  jq \
  lsb-release \
  nginx \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --proto '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  tee /etc/apt/sources.list.d/docker.list >/dev/null
$STD apt-get update
$STD apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
msg_ok "Installed Docker"

msg_info "Cloning Kurrier ${KURRIER_VERSION} deployment (db/ only)"
mkdir -p "$KURRIER_DIR"
workdir=$(mktemp -d) || {
  msg_error "Failed to create temporary directory"
  exit 1
}
# shellcheck disable=SC2154  # core catch_errors installs this trap before we replace it
trap 'rm -rf "$workdir"; on_exit' EXIT
# Upstream quick start: sparse-clone the repo, keep only db/, then
# `cp example.env .env` and `cp -r init/* .` next to docker-compose.yml.
git clone --depth 1 --branch "$KURRIER_VERSION" --filter=blob:none --sparse \
  https://github.com/kurrier-org/kurrier.git "$workdir/kurrier" || {
    msg_error "Failed to clone Kurrier ${KURRIER_VERSION}"
    exit 1
  }
git -C "$workdir/kurrier" sparse-checkout set db || {
  msg_error "Failed to sparse-checkout the Kurrier db/ deployment"
  exit 1
}
cp -a "$workdir/kurrier/db/." "$KURRIER_DIR/" || {
  msg_error "Failed to install the Kurrier deployment files"
  exit 1
}
rm -rf "$workdir"
trap - EXIT
trap 'on_exit' EXIT
msg_ok "Cloned Kurrier ${KURRIER_VERSION}"

msg_info "Generating Kurrier Secrets"
cd "$KURRIER_DIR" || exit 1
cp example.env .env
cp -a init/. ./

# Secret shapes mirror upstream's own generator
# (apps/docs/lib/generate-secrets.ts): base64url for URL-embedded and
# password values, standard base64(32) for APP_SECRET_ENCRYPTION_KEY,
# hex(32) for GARAGE_RPC_SECRET. Every value below replaces an upstream
# placeholder or a shipped example secret; nothing upstream ships is
# kept (example.env JWT_SECRET/APP_SECRET_ENCRYPTION_KEY and the shared
# strong_baikal_password included).
b64url() {
  local bytes="$1"
  openssl rand -base64 "$bytes" | tr '+/' '-_' | tr -d '=\n'
}

postgres_password="$(b64url 24)"
redis_password="$(b64url 24)"
typesense_api_key="$(b64url 32)"
jwt_secret="$(b64url 48)"
app_secret_encryption_key="$(openssl rand -base64 32)"
garage_rpc_secret="$(openssl rand -hex 32)"
garage_access_key="$(openssl rand -hex 16)"
garage_secret_key="$(b64url 32)"
baikal_password="$(b64url 24)"
# Baikal's web-admin credential is separate from its database
# password: upstream ships a fixed system.admin_passwordhash in
# baikal.yaml (every install would share it). Generate a distinct
# admin password and store Baikal's hash of it —
# sha256("admin:<auth_realm>:<password>") per BaikalAdmin Auth —
# in both config copies; the plaintext is kept only in a mode-0600
# file next to .env so the operator can sign in.
baikal_admin_password="$(b64url 32)"

[[ "$postgres_password" =~ ^[A-Za-z0-9_-]{32}$ ]] || {
  msg_error "Generated Postgres password has an unexpected shape"; exit 1
}
[[ "$redis_password" =~ ^[A-Za-z0-9_-]{32}$ ]] || {
  msg_error "Generated Redis password has an unexpected shape"; exit 1
}
[[ "$typesense_api_key" =~ ^[A-Za-z0-9_-]{43}$ ]] || {
  msg_error "Generated Typesense API key has an unexpected shape"; exit 1
}
[[ "$jwt_secret" =~ ^[A-Za-z0-9_-]{64}$ ]] || {
  msg_error "Generated JWT secret has an unexpected shape"; exit 1
}
[[ "$app_secret_encryption_key" =~ ^[A-Za-z0-9+/]{43}=$ ]] || {
  msg_error "Generated app encryption key has an unexpected shape"; exit 1
}
[[ "$garage_rpc_secret" =~ ^[0-9a-f]{64}$ ]] || {
  msg_error "Generated Garage RPC secret has an unexpected shape"; exit 1
}
[[ "$garage_access_key" =~ ^[0-9a-f]{32}$ ]] || {
  msg_error "Generated Garage access key has an unexpected shape"; exit 1
}
[[ "$garage_secret_key" =~ ^[A-Za-z0-9_-]{43}$ ]] || {
  msg_error "Generated Garage secret key has an unexpected shape"; exit 1
}
[[ "$baikal_password" =~ ^[A-Za-z0-9_-]{32}$ ]] || {
  msg_error "Generated Baikal password has an unexpected shape"; exit 1
}
[[ "$baikal_admin_password" =~ ^[A-Za-z0-9_-]{43}$ ]] || {
  msg_error "Generated Baikal admin password has an unexpected shape"; exit 1
}
baikal_auth_realm="$(sed -n 's/^[[:space:]]*auth_realm:[[:space:]]*//p' dav_config/baikal.yaml | head -n 1 | tr -d '\r' | sed 's/^"//; s/"$//; s/^'\''//; s/'\''$//')"
[[ -n "$baikal_auth_realm" ]] || baikal_auth_realm="BaikalDAV"
baikal_admin_hash="$(printf 'admin:%s:%s' "$baikal_auth_realm" "$baikal_admin_password" | sha256sum | cut -d' ' -f1)"
[[ "$baikal_admin_hash" =~ ^[0-9a-f]{64}$ ]] || {
  msg_error "Generated Baikal admin hash has an unexpected shape"; exit 1
}
# The shipped upstream admin hash must never survive into an install.
[[ "$baikal_admin_hash" != "076a5dd63e16744771d73feb0a067fa2098d10d2d279a2ad1b1dbd364ecb1be4" ]] || {
  msg_error "Baikal admin hash unexpectedly equals the shipped default"; exit 1
}

set_env_var() {
  local file="$1" key="$2" value="$3" tmp
  tmp="$(mktemp)"
  # NF=2 truncates any '=' padding already present in the old value.
  awk -v key="$key" -v value="$value" 'BEGIN { FS="="; OFS="=" } $1 == key { $2 = value; NF = 2; print; next } { print }' "$file" >"$tmp" || {
    rm -f "$tmp"
    msg_error "Failed to set ${key} in ${file}"
    exit 1
  }
  mv "$tmp" "$file"
}

LOCAL_IP=$(hostname -I | awk '{print $1}')
# WEB_URL uses https: nginx terminates TLS below with a generated
# self-signed certificate (SAN covers localhost and the container IP)
# and proxies to the plain-HTTP app port 3000 on loopback. Bracket
# IPv6 literals for use in a URL authority.
web_host="${LOCAL_IP}"
if [[ "${web_host}" == *:* && "${web_host}" != \[*\] ]]; then
  web_host="[${web_host}]"
fi

set_env_var .env POSTGRES_PASSWORD "$postgres_password"
set_env_var .env REDIS_PASSWORD "$redis_password"
set_env_var .env TYPESENSE_API_KEY "$typesense_api_key"
set_env_var .env JWT_SECRET "$jwt_secret"
set_env_var .env APP_SECRET_ENCRYPTION_KEY "$app_secret_encryption_key"
set_env_var .env GARAGE_RPC_SECRET "$garage_rpc_secret"
set_env_var .env GARAGE_ACCESS_KEY "$garage_access_key"
set_env_var .env GARAGE_SECRET_KEY "$garage_secret_key"
set_env_var .env S3_ACCESS_KEY "$garage_access_key"
set_env_var .env S3_SECRET_KEY "$garage_secret_key"
set_env_var .env DATABASE_URL "postgresql://postgres:${postgres_password}@postgres:5432/postgres"
set_env_var .env DATABASE_RLS_URL "postgresql://kurrier:${postgres_password}@postgres:5432/postgres"
set_env_var .env DAV_DATABASE_URL "postgresql://baikal:${baikal_password}@baikal-postgres:5432/baikal"
set_env_var .env WEB_URL "https://${web_host}"

# The Baikal password must agree in the baikal-postgres service, Baikal's
# own config, and DAV_DATABASE_URL above; the kurrier RLS role password
# must agree in init.sql / migration 001 and DATABASE_RLS_URL. Replace
# upstream's shared placeholders in every copy (the `cp -a init/. ./`
# docs step leaves both trees next to docker-compose.yml).
$STD sed -i "s/strong_baikal_password/${baikal_password}/g" docker-compose.yml dav_config/baikal.yaml init/dav_config/baikal.yaml
$STD sed -i "s/076a5dd63e16744771d73feb0a067fa2098d10d2d279a2ad1b1dbd364ecb1be4/${baikal_admin_hash}/g" dav_config/baikal.yaml init/dav_config/baikal.yaml
if grep -q "076a5dd63e16744771d73feb0a067fa2098d10d2d279a2ad1b1dbd364ecb1be4" dav_config/baikal.yaml init/dav_config/baikal.yaml; then
  msg_error "Shipped Baikal admin password hash survived replacement; refusing to continue"
  exit 1
fi
printf 'BAIKAL_ADMIN_PASSWORD=%s\n' "$baikal_admin_password" | install -m 0600 /dev/stdin "$KURRIER_DIR/baikal-admin-password"
$STD sed -i "s/replace_with_your_password/${postgres_password}/g" init.sql init/init.sql migrations/001_migration.sql init/migrations/001_migration.sql

# Upstream's v4.4.1 tag still pins v4.4.0 images in db/docker-compose.yml
# while GHCR publishes kurrier-web/worker at v4.4.1; align the tags with
# the release being installed.
$STD sed -i -E "s#(ghcr.io/kurrier-org/kurrier-(web|worker)):v[0-9]+\.[0-9]+\.[0-9]+#\1:${KURRIER_VERSION}#g" docker-compose.yml

chmod 600 .env
msg_ok "Generated Kurrier Secrets"

msg_info "Creating Kurrier Update Script"
cat <<'KURRIERUPDATEEOF' >"$KURRIER_DIR/kurrier-update"
#!/usr/bin/env bash
# Kurrier updater: resolve the latest upstream release, sparse-clone its
# db/ deployment beside the live checkout, sync the deployment files
# (preserving the generated .env secrets, the operator's dav_config and
# every data directory), restart via the systemd unit, and roll the
# synced files back if the service fails to start or answer.
# Mirrors upstream's upgrade path (git pull + docker compose up -d;
# migrations run automatically through the compose `migrate` service).
set -o pipefail

KURRIER_DIR="${KURRIER_DIR:-/opt/kurrier}"
candidate="${KURRIER_DIR}.candidate"
backup_dir="${KURRIER_DIR}.update-backup"
prior_dir="${KURRIER_DIR}.update-prior"

# Serialize updates. Reject a second run before it touches shared
# paths: the fixed candidate/backup paths would otherwise corrupt a
# concurrent run mid-sync.
exec 9>"${KURRIER_DIR}.update.lock"
flock -n 9 || {
  echo "Another Kurrier update is already running" >&2
  exit 1
}

cleanup() {
  rm -rf "$candidate"
  return 0
}
trap cleanup EXIT

# Validate a completed backup copy: the compose file must exist and
# be non-empty, and a backed-up init/ must mirror the ORIGINAL live
# tree file count. The original count is recorded immutably in
# ${dir}/.init-file-count before replacement (see the staging step
# below), so rollback validates against that record — never against
# the candidate's live init/ tree, which may have added files (or be
# only partially copied) by the time a failed startup rolls back.
# Without a manifest (legacy/direct calls) the live tree is the
# reference, which is correct only before replacement. An incomplete
# backup must never be restored over live files.
validate_backup() {
  local dir="$1"
  [[ -s "${dir}/docker-compose.yml" ]] || return 1
  if [[ -f "${dir}/.init-file-count" ]]; then
    local expected_init_count
    expected_init_count="$(cat "${dir}/.init-file-count")"
    [[ "$expected_init_count" =~ ^[0-9]+$ ]] || return 1
    if [[ "$expected_init_count" -gt 0 ]]; then
      [[ -d "${dir}/init" ]] || return 1
      [[ "$(find "${dir}/init" -type f | wc -l)" -eq "$expected_init_count" ]] || return 1
    fi
    return 0
  fi
  if [[ -d "${KURRIER_DIR}/init" ]]; then
    [[ -d "${dir}/init" ]] || return 1
    [[ "$(find "${dir}/init" -type f | wc -l)" -eq "$(find "${KURRIER_DIR}/init" -type f | wc -l)" ]] || return 1
  fi
}

rollback() {
  echo "Rolling back Kurrier deployment files" >&2
  systemctl stop kurrier || true
  if ! validate_backup "$backup_dir"; then
    echo "Refusing to roll back from an incomplete backup at ${backup_dir}; live deployment left untouched" >&2
    exit 1
  fi
  cp "${backup_dir}/docker-compose.yml" "$KURRIER_DIR/docker-compose.yml" || exit 1
  if [[ -d "${backup_dir}/init" ]]; then
    rm -rf "$KURRIER_DIR/init"
    cp -a "${backup_dir}/init" "$KURRIER_DIR/init" || exit 1
  fi
  rm -rf "$backup_dir" "$prior_dir"
  systemctl start kurrier || exit 1
  exit 1
}

if [[ ! -d "$KURRIER_DIR" || ! -f "$KURRIER_DIR/docker-compose.yml" || ! -f "$KURRIER_DIR/.env" ]]; then
  echo "No Kurrier installation found at $KURRIER_DIR" >&2
  exit 1
fi

latest_tag=$(curl -fsSL --proto '=https' --tlsv1.2 -o /dev/null -w '%{url_effective}' https://github.com/kurrier-org/kurrier/releases/latest 2>/dev/null | sed 's|.*/tag/||') || {
  echo "Failed to resolve the latest Kurrier release" >&2
  exit 1
}
if ! printf '%s' "$latest_tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "Unexpected Kurrier release tag: $latest_tag" >&2
  exit 1
fi

# The generated database passwords live in the live .env connection URLs;
# the candidate files still carry upstream's shared placeholders, so
# extract the live passwords and re-apply them before syncing anything.
postgres_password=$(sed -n 's|^DATABASE_URL=postgresql://postgres:\([^@]*\)@.*|\1|p' "$KURRIER_DIR/.env" | head -n 1)
baikal_password=$(sed -n 's|^DAV_DATABASE_URL=postgresql://baikal:\([^@]*\)@.*|\1|p' "$KURRIER_DIR/.env" | head -n 1)
if [[ ! "$postgres_password" =~ ^[A-Za-z0-9_-]+$ ]] || [[ ! "$baikal_password" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "Could not read the generated database passwords from $KURRIER_DIR/.env; refusing to update" >&2
  exit 1
fi

rm -rf "$candidate"
git clone --depth 1 --branch "$latest_tag" --filter=blob:none --sparse https://github.com/kurrier-org/kurrier.git "$candidate" || exit 1
git -C "$candidate" sparse-checkout set db || exit 1
[[ -f "$candidate/db/docker-compose.yml" && -d "$candidate/db/init" ]] || {
  echo "Candidate checkout is missing the db/ deployment files" >&2
  exit 1
}

# Prepare the candidate deployment files before touching the live stack.
candidate_compose="$candidate/db/docker-compose.yml"
sed -i "s/strong_baikal_password/${baikal_password}/g" "$candidate_compose" || exit 1
sed -i -E "s#(ghcr.io/kurrier-org/kurrier-(web|worker)):v[0-9]+\.[0-9]+\.[0-9]+#\1:${latest_tag}#g" "$candidate_compose" || exit 1
sed -i "s/replace_with_your_password/${postgres_password}/g" "$candidate/db/init/init.sql" "$candidate/db/init/migrations/001_migration.sql" || exit 1

# Create and validate the COMPLETE backup before stopping or
# changing the live deployment. Staging into prior_dir, then moving
# it into place only once complete, means a failed copy discards
# just the incomplete staging copy: rollback() is never invoked with
# a partial backup, so intact live files cannot be overwritten by
# one. Data directories, .env and dav_config/ are never touched.
rm -rf "$prior_dir"
mkdir -p "$prior_dir"
backup_ok=1
# Immutable rollback record: capture the original init/ file count
# from the LIVE tree before copying anything, and store it inside
# the staged backup so it travels with the promotion mv below.
# validate_backup() then checks the backup against this record
# even after the candidate has replaced the live tree.
backup_init_count=0
if [[ -d "$KURRIER_DIR/init" ]]; then
  backup_init_count="$(find "$KURRIER_DIR/init" -type f | wc -l)" || backup_ok=0
fi
if [[ "$backup_ok" -eq 1 ]]; then
  printf '%s\n' "$backup_init_count" >"${prior_dir}/.init-file-count" || backup_ok=0
fi
cp "$KURRIER_DIR/docker-compose.yml" "${prior_dir}/docker-compose.yml" || backup_ok=0
if [[ "$backup_ok" -eq 1 && -d "$KURRIER_DIR/init" ]]; then
  cp -a "$KURRIER_DIR/init" "${prior_dir}/init" || backup_ok=0
fi
if [[ "$backup_ok" -eq 1 ]] && ! validate_backup "$prior_dir"; then
  backup_ok=0
fi
if [[ "$backup_ok" -ne 1 ]]; then
  rm -rf "$prior_dir"
  echo "Failed to create a complete Kurrier backup; live deployment left untouched" >&2
  exit 1
fi
rm -rf "$backup_dir"
# Abort BEFORE stopping the service or touching live files if the
# promotion fails: the complete staged backup stays in prior_dir
# for recovery, and rollback (which checks only backup_dir) is
# never left validating a missing directory.
mv "$prior_dir" "$backup_dir" || exit 1

# Point of no return: stop the stack, then sync over the validated backup.
systemctl stop kurrier || exit 1

cp "$candidate_compose" "$KURRIER_DIR/docker-compose.yml" || rollback
rm -rf "$KURRIER_DIR/init"
cp -a "$candidate/db/init" "$KURRIER_DIR/init" || rollback

if ! systemctl start kurrier; then
  rollback
fi

# Wait briefly for the web UI to answer; roll back if it never does.
# Loopback poll only: curl implies http when no scheme is given, so no
# clear-text endpoint is contacted off-host.
attempt=0
until curl -fsS --max-time 5 --connect-timeout 3 127.0.0.1:3000/ >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [[ $attempt -ge 24 ]]; then
    echo "Kurrier did not answer at 127.0.0.1:3000 after update" >&2
    rollback
  fi
  sleep 5
done

# The landing page answers without a migrated schema (web starts on
# postgres health alone), so require the migrate service to have
# completed successfully before reporting the update done; a partial
# migration is retried by the bootstrap on the next run because it
# records each migration only after its SQL finishes.
# Bound every foreground migration attempt AND the total wait:
# the bootstrap waits indefinitely in its pg_isready loop while
# PostgreSQL is unavailable, so an unbounded `docker compose run`
# would never return, never reach rollback, and hold the update
# lock forever. Each attempt gets `timeout 60`; on any failure the
# named one-off container is removed best-effort before retrying.
migrate_ok=""
migrate_name="kurrier-migrate-$$"
migrate_deadline=$((SECONDS + 600))
attempt=0
while [[ -z "$migrate_ok" ]] && ((SECONDS < migrate_deadline && attempt < 90)); do
  attempt=$((attempt + 1))
  if timeout 60 docker compose -f "$KURRIER_DIR/docker-compose.yml" run --rm --name "$migrate_name" migrate >/dev/null 2>&1; then
    migrate_ok="yes"
    break
  fi
  docker rm -f "$migrate_name" >/dev/null 2>&1 || true
  sleep 5
done
if [[ -z "$migrate_ok" ]]; then
  echo "Kurrier database migration did not complete after update" >&2
  rollback
fi

rm -rf "$backup_dir"
echo "Kurrier updated to $latest_tag"
KURRIERUPDATEEOF
chmod 0755 "$KURRIER_DIR/kurrier-update"
msg_ok "Created Kurrier Update Script"

msg_info "Creating Systemd Service"
cat <<EOF >/etc/systemd/system/kurrier.service
[Unit]
Description=Kurrier - self-hosted email/calendar/contacts workspace
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=${KURRIER_DIR}
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=900
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
$STD systemctl enable kurrier
msg_ok "Created Systemd Service"

msg_info "Starting Kurrier Service"
systemctl start kurrier || {
  msg_error "Failed to start Kurrier; inspect: journalctl -u kurrier -n 100 --no-pager"
  exit 1
}
# The landing page answers without a migrated schema (web starts on
# postgres health alone), so require the migrate service to complete
# successfully before reporting readiness; the HTTP poll below is an
# additional check, not migration evidence.
# Bound every foreground migration attempt and the total wait:
# the bootstrap waits indefinitely in its pg_isready loop while
# PostgreSQL is unavailable, so an unbounded `docker compose run`
# would hang the install forever. Each attempt gets `timeout 60`;
# on failure the named one-off container is removed best-effort.
KURRIER_MIGRATE_OK=""
KURRIER_MIGRATE_NAME="kurrier-migrate-$$"
KURRIER_MIGRATE_DEADLINE=$((SECONDS + 600))
KURRIER_MIGRATE_ATTEMPT=0
while [[ -z "$KURRIER_MIGRATE_OK" ]] && ((SECONDS < KURRIER_MIGRATE_DEADLINE && KURRIER_MIGRATE_ATTEMPT < 72)); do
  KURRIER_MIGRATE_ATTEMPT=$((KURRIER_MIGRATE_ATTEMPT + 1))
  if timeout 60 docker compose -f "$KURRIER_DIR/docker-compose.yml" run --rm --name "$KURRIER_MIGRATE_NAME" migrate >/dev/null 2>&1; then
    KURRIER_MIGRATE_OK="yes"
    break
  fi
  docker rm -f "$KURRIER_MIGRATE_NAME" >/dev/null 2>&1 || true
  sleep 5
done
if [[ -z "$KURRIER_MIGRATE_OK" ]]; then
  msg_error "Kurrier database migration did not complete; inspect: journalctl -u kurrier -n 100 --no-pager"
  exit 1
fi
# First start pulls every image and runs the database migrations, so
# allow several minutes before warning. Loopback poll only: curl
# implies http when no scheme is given, so no clear-text endpoint is
# contacted off-host.
attempt=0
until curl -fsS --max-time 5 --connect-timeout 3 127.0.0.1:3000/ >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [[ $attempt -ge 36 ]]; then
    msg_warn "Kurrier did not answer locally yet; check: journalctl -u kurrier -f"
    break
  fi
  sleep 5
done
msg_ok "Started Kurrier Service"

msg_info "Configuring HTTPS (nginx TLS termination)"
# Kurrier serves plain HTTP on 3000; nginx terminates TLS on 443 with
# a generated self-signed certificate and proxies to the app on
# loopback, matching the https WEB_URL set above. Replace
# /etc/nginx/ssl/kurrier.crt and /etc/nginx/ssl/kurrier.key with a
# CA-issued pair (and update ServerName in the site config) for
# production use.
install -d -m 0755 /etc/nginx/ssl
$STD openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout /etc/nginx/ssl/kurrier.key \
  -out /etc/nginx/ssl/kurrier.crt \
  -subj "/C=US/O=Kurrier/OU=Certificate/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:${LOCAL_IP}" || {
    msg_error "Failed to generate the HTTPS certificate"
    exit 1
  }
cat <<'EOF' >/etc/nginx/sites-available/kurrier-tls.conf
server {
    listen 80;
    listen [::]:80;
    server_name _;
    return 301 https://$host$request_uri;
}
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name _;
    ssl_certificate /etc/nginx/ssl/kurrier.crt;
    ssl_certificate_key /etc/nginx/ssl/kurrier.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
ln -sf /etc/nginx/sites-available/kurrier-tls.conf /etc/nginx/sites-enabled/kurrier-tls.conf
rm -f /etc/nginx/sites-enabled/default
nginx -t || {
  msg_error "nginx configuration test failed"
  exit 1
}
$STD systemctl enable --now nginx || {
  msg_error "Failed to start nginx TLS proxy"
  exit 1
}
msg_ok "Configured HTTPS (nginx TLS termination)"

motd_ssh
customize
cleanup_lxc

echo ""
echo "=========================================="
echo " Kurrier Installation Complete!"
echo "=========================================="
echo ""
echo "Access the web interface at: https://${web_host}/auth/signup"
echo "Create the first account in the browser to finish setup."
echo "Then connect an email provider under Settings (IMAP/SMTP, SES, SendGrid, Mailgun, Postmark)."
echo ""
echo "Secrets are generated per-install in ${KURRIER_DIR}/.env (mode 600)."
echo "The Baikal DAV admin password is in ${KURRIER_DIR}/baikal-admin-password (mode 600); use it at <IP>:5232/admin/."
echo "HTTPS uses a self-signed certificate generated at install (/etc/nginx/ssl/kurrier.crt);"
echo "replace it with a CA-issued cert for production. For a public deployment, point"
echo "WEB_URL and DAV_URL at a public domain in .env and restart with: systemctl restart kurrier"
echo "=========================================="

#!/usr/bin/env bash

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
b64url() { openssl rand -base64 "$1" | tr '+/' '-_' | tr -d '=\n'; }

postgres_password="$(b64url 24)"
redis_password="$(b64url 24)"
typesense_api_key="$(b64url 32)"
jwt_secret="$(b64url 48)"
app_secret_encryption_key="$(openssl rand -base64 32)"
garage_rpc_secret="$(openssl rand -hex 32)"
garage_access_key="$(openssl rand -hex 16)"
garage_secret_key="$(b64url 32)"
baikal_password="$(b64url 24)"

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
web_scheme="http"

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
set_env_var .env WEB_URL "${web_scheme}://${LOCAL_IP}:3000"

# The Baikal password must agree in the baikal-postgres service, Baikal's
# own config, and DAV_DATABASE_URL above; the kurrier RLS role password
# must agree in init.sql / migration 001 and DATABASE_RLS_URL. Replace
# upstream's shared placeholders in every copy (the `cp -a init/. ./`
# docs step leaves both trees next to docker-compose.yml).
$STD sed -i "s/strong_baikal_password/${baikal_password}/g" docker-compose.yml dav_config/baikal.yaml init/dav_config/baikal.yaml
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

cleanup() {
  rm -rf "$candidate"
  return 0
}
trap cleanup EXIT

rollback() {
  echo "Rolling back Kurrier deployment files" >&2
  systemctl stop kurrier || true
  if [[ -f "${backup_dir}/docker-compose.yml" ]]; then
    cp "${backup_dir}/docker-compose.yml" "$KURRIER_DIR/docker-compose.yml" || exit 1
  fi
  if [[ -d "${backup_dir}/init" ]]; then
    rm -rf "$KURRIER_DIR/init"
    cp -a "${backup_dir}/init" "$KURRIER_DIR/init" || exit 1
  fi
  rm -rf "$backup_dir"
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

# Point of no return: stop the stack, snapshot the files being replaced,
# then sync. Data directories, .env and dav_config/ are never touched.
systemctl stop kurrier || exit 1

rm -rf "$backup_dir"
mkdir -p "$backup_dir"
cp "$KURRIER_DIR/docker-compose.yml" "${backup_dir}/docker-compose.yml" || rollback
if [[ -d "$KURRIER_DIR/init" ]]; then
  cp -a "$KURRIER_DIR/init" "${backup_dir}/init" || rollback
fi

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

motd_ssh
customize
cleanup_lxc

echo ""
echo "=========================================="
echo " Kurrier Installation Complete!"
echo "=========================================="
echo ""
echo "Access the web interface at: ${LOCAL_IP}:3000/auth/signup"
echo "Create the first account in the browser to finish setup."
echo "Then connect an email provider under Settings (IMAP/SMTP, SES, SendGrid, Mailgun, Postmark)."
echo ""
echo "Secrets are generated per-install in ${KURRIER_DIR}/.env (mode 600)."
echo "For production, point WEB_URL and DAV_URL at a public domain in that file,"
echo "serve the web UI over HTTPS, and restart with: systemctl restart kurrier"
echo "=========================================="

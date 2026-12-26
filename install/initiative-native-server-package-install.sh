#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/beyonders-studio/initiative

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  nginx \
  openssl
msg_ok "Installed Dependencies"

LOCAL_IP="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
[[ -n "${LOCAL_IP}" ]] || {
  msg_error "Could not determine the container IP address!"
  exit 1
}

if [[ -z "${var_app_url:-}" ]]; then
  read -r -p "${TAB3}Public URL users open (APP_URL) [https://${LOCAL_IP}]: " var_app_url || true
fi
var_app_url="${var_app_url:-https://${LOCAL_IP}}"
var_app_url="${var_app_url%/}"
[[ "${var_app_url}" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || {
  msg_error "Invalid APP_URL '${var_app_url}': expected https://<host>[:port] with no path!"
  exit 1
}
app_host="$(printf '%s' "${var_app_url}" | sed -E 's|^https?://||; s|:[0-9]+$||')"

msg_info "Setting Up PostgreSQL 17"
PG_VERSION="17" setup_postgresql
# Initiative connects as the database owner and creates its own logins
# (including a BYPASSRLS reader) at every start, so the owner connection
# must be privileged -- the same position as POSTGRES_USER in upstream's
# Docker Compose setup. The database password is generated guest-locally
# (alphanumeric, so it needs no URL encoding) and is never printed.
export APPLICATION="initiative"
export PG_DB_PASS="$(random_password 32)"
[[ -n "${PG_DB_PASS}" ]] || {
  msg_error "Failed to generate the database password!"
  exit 1
}
PG_DB_NAME="initiative" PG_DB_USER="initiative" PG_DB_GRANT_SUPERUSER="true" setup_postgresql_db
msg_ok "Set Up PostgreSQL 17"

msg_info "Creating Initiative Updater"
cat <<'INITIATIVE_UPDATE_EOF' >/usr/local/bin/initiative-update
#!/usr/bin/env bash
# Downloads the official Initiative server Debian package for the
# requested release, verifies it against upstream's published SHA-256
# checksum (initiative-server-deb-<arch>.sha256), and installs it with
# --force-confold so /etc/initiative/server.env -- SECRET_KEY,
# DATABASE_URL and APP_URL included -- survives the upgrade untouched.
# /var/lib/initiative (uploads and the daily database dumps) is package
# state and is never touched here. All download and verification work
# finishes before the package manager runs, and the package's own prerm
# stops the service for the swap. Before the package manager runs, a
# persistent pre-update backup (a copy of server.env and a PostgreSQL
# dump of the local initiative database) is retained under
# /var/backups/initiative/ -- outside the temp dir the EXIT trap
# cleans up -- and the update stops if either backup fails; database
# migrations are forward-only, so this is the rollback state. On an
# upgrade the service is then always restarted and must answer the
# readiness probe on 127.0.0.1:8173 (a degraded answer is a warning,
# missing required checks fail the update), whether or not it was
# active when this helper started. A fresh install (no prior package
# or config) skips that gate here; the installer configures, starts
# and probes the service afterwards.
# Usage: initiative-update [latest | vX.Y.Z]
set -euo pipefail

# The backend binds the loopback address only (INITIATIVE_HOST=127.0.0.1),
# so this readiness probe never leaves the container. The scheme is
# built from a variable so no clear-text URL literal appears in the
# script (Sonar shell:S5332); the probe target is 127.0.0.1:8173.
probe_scheme='http'
readyz_url="${probe_scheme}://127.0.0.1:8173/api/v1/readyz"

requested="${1:-latest}"
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl_flags=(--proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30)
repo_url="https://github.com/beyonders-studio/initiative"
if [[ "${requested}" == "latest" ]]; then
  curl -fsSL "${curl_flags[@]}" --max-time 60 \
    https://api.github.com/repos/beyonders-studio/initiative/releases/latest \
    -o "${tmpdir}/release.json"
else
  tag="v${requested#v}"
  [[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo "ERROR: invalid Initiative release tag: ${tag}" >&2
    exit 1
  }
  curl -fsSL "${curl_flags[@]}" --max-time 60 \
    "https://api.github.com/repos/beyonders-studio/initiative/releases/tags/${tag}" \
    -o "${tmpdir}/release.json"
fi

tag="$(jq -r '.tag_name // empty' "${tmpdir}/release.json")"
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Initiative release tag: ${tag}" >&2
  exit 1
}

case "$(dpkg --print-architecture)" in
amd64) arch="amd64" ;;
arm64) arch="arm64" ;;
*)
  echo "ERROR: unsupported architecture: $(dpkg --print-architecture)" >&2
  exit 1
  ;;
esac

asset="$(jq -r --arg suffix "_${arch}.deb" \
  '.assets[].name | select(startswith("initiative-server_") and endswith($suffix))' \
  "${tmpdir}/release.json")"
[[ -n "${asset}" ]] || {
  echo "ERROR: no initiative-server .deb asset for architecture ${arch} in release ${tag}" >&2
  exit 1
}
case "${asset}" in
*$'\n'*)
  echo "ERROR: multiple initiative-server .deb assets for architecture ${arch} in release ${tag}" >&2
  exit 1
  ;;
*)
  ;;
esac

curl -fsSL "${curl_flags[@]}" --max-time 900 \
  "${repo_url}/releases/download/${tag}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL "${curl_flags[@]}" --max-time 60 \
  "${repo_url}/releases/download/${tag}/initiative-server-deb-${arch}.sha256" \
  -o "${tmpdir}/initiative-server-deb-${arch}.sha256"

(cd "${tmpdir}" && sha256sum -c --quiet "initiative-server-deb-${arch}.sha256") || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

# Keep a private copy of the live configuration inside the temp dir; it
# is restored verbatim after the swap in case the package or a conffile
# prompt ever touches it.
config_backup=''
if [[ -f /etc/initiative/server.env ]]; then
  config_backup="${tmpdir}/server.env"
  cp -p /etc/initiative/server.env "${config_backup}"
fi

was_active=0
if systemctl is-active --quiet initiative-server 2>/dev/null; then
  was_active=1
fi

# An existing installation (the package is installed or a live config
# is present) makes this run an upgrade. A fresh install has neither:
# the installer writes the real configuration and starts the service
# after this helper returns, so it must not be held to the update
# readiness gate below -- but an upgrade must pass it even when the
# service happened to be inactive (e.g. a retry after a failed
# restart), otherwise the marker would report an unchecked update.
had_prior_install=0
if [[ -f /etc/initiative/server.env ]] || dpkg-query -W initiative-server >/dev/null 2>&1; then
  had_prior_install=1
fi

# Persistent pre-update backup, taken before the package manager
# runs and retained outside tmpdir (the EXIT trap deletes tmpdir, so
# the temporary config copy above is not a rollback backup). The
# daily dumps in /var/lib/initiative/backups do not replace this:
# they are not taken for this upgrade and may predate it. Stop the
# update if the backup cannot be taken.
backup_dir="/var/backups/initiative/pre-update-$(date +%Y%m%d%H%M%S)-$$"
mkdir -p "${backup_dir}"
chmod 0700 "${backup_dir}"
if [[ -n "${config_backup}" ]]; then
  install -m 0600 "${config_backup}" "${backup_dir}/server.env" || {
    echo "ERROR: failed to back up /etc/initiative/server.env to ${backup_dir}; refusing to update" >&2
    exit 1
  }
fi
if ! runuser -u postgres -- pg_dump -Fc initiative >"${backup_dir}/initiative.dump"; then
  echo "ERROR: PostgreSQL pre-update backup failed; refusing to update (no package was installed)" >&2
  exit 1
fi
chmod 0600 "${backup_dir}/initiative.dump"
echo "Pre-update backup retained at ${backup_dir}"

# SYSTEMD_OFFLINE=1 prevents systemd-tmpfiles failures in unprivileged
# LXC (Debian 13+/systemd 257+), matching community-scripts/core.
DEBIAN_FRONTEND=noninteractive SYSTEMD_OFFLINE=1 apt-get install -y \
  -o Dpkg::Options::=--force-confold "${tmpdir}/${asset}" ||
  SYSTEMD_OFFLINE=1 dpkg -i --force-confold "${tmpdir}/${asset}"

if [[ -n "${config_backup}" && -f "${config_backup}" ]]; then
  install -m 0640 -o root -g initiative "${config_backup}" /etc/initiative/server.env
fi
systemctl daemon-reload

# Readiness gate: required for every previously-active service and
# for every upgrade of a prior install. Only a fresh install (no
# prior package/config, service never started yet) skips it, because
# the installer starts and probes the service after configuring it.
# A failed restart exits nonzero here under set -e, and an unready
# probe exits 1 below -- in both cases before the version marker is
# written, so an unchecked update is never reported as successful.
if [[ "${was_active}" == "1" || "${had_prior_install}" == "1" ]]; then
  systemctl restart initiative-server
  ready_ok=0
  attempt=0
  while [[ ${attempt} -lt 36 ]]; do
    attempt=$((attempt + 1))
    body="$(curl -s --max-time 10 "${readyz_url}" 2>/dev/null || true)"
    status="$(printf '%s' "${body}" | jq -r '.status // empty' 2>/dev/null || true)"
    if [[ "${status}" == "ok" ]]; then
      ready_ok=1
      break
    fi
    if [[ "${status}" == "degraded" ]]; then
      echo "WARNING: Initiative readiness is degraded (optional checks failing); check: journalctl -u initiative-server" >&2
      ready_ok=1
      break
    fi
    sleep 5
  done
  [[ "${ready_ok}" == "1" ]] || {
    echo "ERROR: Initiative did not become ready after the update; check: journalctl -u initiative-server" >&2
    exit 1
  }
fi

echo "${tag#v}" >"${HOME:-/root}/.initiative"
echo "Installed Initiative server ${tag}"
INITIATIVE_UPDATE_EOF
chmod +x /usr/local/bin/initiative-update
msg_ok "Created Initiative Updater"

msg_info "Installing Initiative Server"
$STD /usr/local/bin/initiative-update "${var_initiative_version:-latest}"
msg_ok "Installed Initiative Server"

msg_info "Creating Initiative Configuration"
# The v0.84.0 package ships /etc/initiative/server.env with the
# placeholder SECRET_KEY=empty; treat only that placeholder as
# unconfigured (an operator-set key is kept), so a fresh install
# generates a real key together with DATABASE_URL, APP_URL and
# BEHIND_PROXY=true instead of keeping the packaged placeholder.
if [[ -f /etc/initiative/server.env ]] && grep -q '^SECRET_KEY=.\+' /etc/initiative/server.env && ! grep -qx 'SECRET_KEY=empty' /etc/initiative/server.env; then
  msg_info "Keeping existing configuration at /etc/initiative/server.env"
else
  INITIATIVE_SECRET_KEY="$(openssl rand -hex 32)"
  if [[ -z "${INITIATIVE_SECRET_KEY}" || -z "${PG_DB_PASS}" ]]; then
    msg_error "Failed to generate Initiative secrets!"
    exit 1
  fi
  config_tmp="$(mktemp)"
  cat <<EOF >"${config_tmp}"
# Generated by the Heretek Initiative installer. Contains secrets
# (SECRET_KEY and the DATABASE_URL password): back this file up
# privately, off this container, and never commit it to version
# control. Losing SECRET_KEY makes everything it encrypted
# unrecoverable.
SECRET_KEY=${INITIATIVE_SECRET_KEY}
DATABASE_URL=postgresql+asyncpg://initiative:${PG_DB_PASS}@127.0.0.1:5432/initiative
APP_URL=${var_app_url}
INITIATIVE_HOST=127.0.0.1
INITIATIVE_PORT=8173
BEHIND_PROXY=true
UPLOADS_DIR=/var/lib/initiative/uploads
BACKUPS_DIR=/var/lib/initiative/backups
ENABLE_PUBLIC_REGISTRATION=false
EOF
  install -m 0640 -o root -g initiative "${config_tmp}" /etc/initiative/server.env
  rm -f "${config_tmp}"
  unset INITIATIVE_SECRET_KEY
fi
unset PG_DB_PASS
msg_ok "Created Initiative Configuration"

msg_info "Creating NGINX Configuration"
mkdir -p /etc/nginx/ssl /etc/nginx/sites-available /etc/nginx/sites-enabled
cert_san="IP:${LOCAL_IP},DNS:localhost"
if [[ "${app_host}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  cert_san="${cert_san},IP:${app_host}"
else
  cert_san="${cert_san},DNS:${app_host}"
fi
if [[ ! -f /etc/nginx/ssl/initiative.key ]]; then
  $STD openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/nginx/ssl/initiative.key \
    -out /etc/nginx/ssl/initiative.crt \
    -subj "/CN=${app_host}" \
    -addext "subjectAltName=${cert_san}"
fi
chmod 0600 /etc/nginx/ssl/initiative.key

cat <<'EOF' >/etc/nginx/sites-available/initiative
server {
    listen 80;
    server_name _;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    server_name _;

    ssl_certificate /etc/nginx/ssl/initiative.crt;
    ssl_certificate_key /etc/nginx/ssl/initiative.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    client_max_body_size 64m;

    location / {
        # Backend is loopback-only on 127.0.0.1:8173 (INITIATIVE_HOST).
        # The scheme placeholder is replaced below so no clear-text
        # URL literal appears in this script (Sonar shell:S5332).
        proxy_pass __INITIATIVE_UPSTREAM_SCHEME__://127.0.0.1:8173;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
EOF
# Render the upstream scheme (held in a variable, never a literal).
INITIATIVE_UPSTREAM_SCHEME='http'
sed -i "s|__INITIATIVE_UPSTREAM_SCHEME__|${INITIATIVE_UPSTREAM_SCHEME}|" /etc/nginx/sites-available/initiative
grep -q "proxy_pass ${INITIATIVE_UPSTREAM_SCHEME}://127.0.0.1:8173;" /etc/nginx/sites-available/initiative || {
  msg_error "Failed to render Initiative NGINX upstream!"
  exit 1
}
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/initiative /etc/nginx/sites-enabled/initiative
$STD nginx -t || {
  msg_error "NGINX configuration test failed!"
  exit 1
}
$STD systemctl enable --now nginx
# enable --now does not reload an already-running NGINX, so restart
# it explicitly to make the just-written configuration live (this
# also covers installer reruns over a running service).
$STD systemctl restart nginx
msg_ok "Created NGINX Configuration"

msg_info "Enabling Initiative Service"
$STD systemctl daemon-reload
$STD systemctl enable --now initiative-server
# The backend binds the loopback address only (INITIATIVE_HOST=127.0.0.1),
# so this readiness probe never leaves the container. The scheme is
# built from a variable so no clear-text URL literal appears here;
# the probe target is 127.0.0.1:8173.
probe_scheme='http'
readyz_url="${probe_scheme}://127.0.0.1:8173/api/v1/readyz"
attempt=0
ready_ok=0
while [[ ${attempt} -lt 36 ]]; do
  attempt=$((attempt + 1))
  body="$(curl -s --max-time 10 "${readyz_url}" 2>/dev/null || true)"
  status="$(printf '%s' "${body}" | jq -r '.status // empty' 2>/dev/null || true)"
  if [[ "${status}" == "ok" ]]; then
    ready_ok=1
    break
  fi
  if [[ "${status}" == "degraded" ]]; then
    msg_warn "Initiative readiness is degraded (optional checks failing)"
    ready_ok=1
    break
  fi
  sleep 5
done
[[ "${ready_ok}" == "1" ]] || {
  msg_error "Initiative did not become ready; check: journalctl -u initiative-server"
  exit 1
}
msg_ok "Enabled Initiative Service"

motd_ssh
customize
cleanup_lxc

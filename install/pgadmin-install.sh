#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.pgadmin.org

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# pgAdmin 4 (web/server mode) from the official pgAdmin APT repository.
# Upstream publishes pgadmin4-server (the Python/JS server + bundled
# /usr/pgadmin4 venv) and pgadmin4-desktop in its signed repo at
# https://ftp.postgresql.org/pub/pgadmin/pgadmin4/apt/<codename>
# (Suite: pgadmin4). The older pgadmin4 meta package and pgadmin4-web
# (Apache/mod_wsgi) are built by upstream but are NOT published in the
# current signed index, so the web UI is served with upstream's
# documented standalone Gunicorn hosting instead (single worker process,
# which pgAdmin's connection affinity requires). The repository is
# amd64-only (x86_64), so arm64/armhf containers are refused up front.
PGADMIN_ARCH="$(dpkg --print-architecture 2>/dev/null || true)"
if [[ "${PGADMIN_ARCH}" != "amd64" ]]; then
  msg_error "pgAdmin 4 APT packages are amd64-only (got: ${PGADMIN_ARCH:-unknown}). Run this installer on an x86_64 container."
  exit 1
fi

# HTTPS-only curl options shared by the key download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  python3-gunicorn
msg_ok "Installed Dependencies"

msg_info "Setting Up pgAdmin APT Repository"
PGADMIN_CODENAME="$(
  . /etc/os-release
  echo "${VERSION_CODENAME:-}"
)"
case "${PGADMIN_CODENAME}" in
trixie | bookworm) ;;
*)
  msg_error "Unsupported Debian codename: ${PGADMIN_CODENAME:-unknown} (pgAdmin publishes trixie/bookworm). Install on Debian 12 or 13."
  exit 1
  ;;
esac
mkdir -p /etc/apt/keyrings
if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" "https://www.pgadmin.org/static/packages_pgadmin_org.pub" | gpg --batch --yes --dearmor -o /etc/apt/keyrings/packages-pgadmin-org.gpg; then
  msg_error "Failed to download the pgAdmin repository signing key; refusing to continue."
  exit 1
fi
chmod 644 /etc/apt/keyrings/packages-pgadmin-org.gpg
cat <<EOF >/etc/apt/sources.list.d/pgadmin4.sources
Types: deb
URIs: https://ftp.postgresql.org/pub/pgadmin/pgadmin4/apt/${PGADMIN_CODENAME}
Suites: pgadmin4
Components: main
Signed-By: /etc/apt/keyrings/packages-pgadmin-org.gpg
EOF
# Drop the legacy one-line list format if a previous manual setup left it;
# apt would otherwise read the same repo twice with different trust pins.
rm -f /etc/apt/sources.list.d/pgadmin4.list
apt_update_safe
msg_ok "Set Up pgAdmin APT Repository"

msg_info "Installing pgAdmin 4"
export DEBIAN_FRONTEND=noninteractive
if ! $STD apt-get install -y pgadmin4-server; then
  msg_error "pgAdmin 4 installation failed. Check: apt-get install pgadmin4-server"
  exit 1
fi
msg_ok "Installed pgAdmin 4"

# Web-mode state lives exactly where upstream's own setup-web.sh puts it:
# /var/lib/pgadmin (SQLite config DB, sessions, per-user storage) and
# /var/log/pgadmin (log file). Running the installer a second time (or
# the update path) must never reset an operator's password or servers.
PGADMIN_DATA_DIR="/var/lib/pgadmin"
PGADMIN_LOG_DIR="/var/log/pgadmin"
PGADMIN_CREDS_FILE="/root/.pgadmin-credentials"
PGADMIN_ADMIN_EMAIL="admin@pgadmin.local"
PGADMIN_DB_WAS_MISSING=0
if [[ ! -f "${PGADMIN_DATA_DIR}/pgadmin4.db" ]]; then
  PGADMIN_DB_WAS_MISSING=1
fi

# First-run administrator password, obtained BEFORE setup-db so a fresh
# database initialization receives PGADMIN_SETUP_EMAIL/PASSWORD through
# its environment (pgAdmin 9.20 otherwise prompts for credentials during
# the initial migration and fails with closed stdin). The password is
# never committed, never rotated for a live account, and only written
# to the root-only credentials file after provisioning actually applied
# it (see the add-user handling below). When the credentials file
# already exists its password is reused, so recreating a lost database
# restores the same administrator password instead of rotating it.
# pgAdmin enforces a 6+ character password; 24 random bytes
# base64url-encoded also keeps the value safe to paste into the login
# form (no quotes or backslashes).
PGADMIN_ADMIN_PASSWORD=""
PGADMIN_TEMP_CRED=""
if [[ "${PGADMIN_DB_WAS_MISSING}" == 1 || ! -f "${PGADMIN_CREDS_FILE}" ]]; then
  if [[ -f "${PGADMIN_CREDS_FILE}" ]]; then
    PGADMIN_ADMIN_PASSWORD="$(awk '/^Password: / { print $2; exit }' "${PGADMIN_CREDS_FILE}")"
  fi
  if [[ -z "${PGADMIN_ADMIN_PASSWORD}" ]]; then
    PGADMIN_TEMP_CRED="$(mktemp)"
    chmod 600 "${PGADMIN_TEMP_CRED}"
    if ! openssl rand -base64 24 | tr -d '\n' | tr '+/' '-_' >"${PGADMIN_TEMP_CRED}"; then
      msg_error "Failed to generate the pgAdmin administrator password; refusing to continue."
      rm -f "${PGADMIN_TEMP_CRED}"
      exit 1
    fi
    PGADMIN_ADMIN_PASSWORD="$(cat "${PGADMIN_TEMP_CRED}")"
    if [[ -z "${PGADMIN_ADMIN_PASSWORD}" || "${#PGADMIN_ADMIN_PASSWORD}" -lt 12 ]]; then
      msg_error "Generated pgAdmin administrator password is too short; refusing to continue."
      rm -f "${PGADMIN_TEMP_CRED}"
      exit 1
    fi
  fi
fi

if [[ ! -f "${PGADMIN_DATA_DIR}/pgadmin4.db" ]]; then
  msg_info "Setting Up pgAdmin Database"
  mkdir -p "${PGADMIN_DATA_DIR}" "${PGADMIN_LOG_DIR}"
  chmod 700 "${PGADMIN_DATA_DIR}" "${PGADMIN_LOG_DIR}"
  # PGADMIN_SETUP_* travel in the environment only: process arguments
  # are world-readable via /proc/<pid>/cmdline, environment is not.
  if ! (
    export PGADMIN_SETUP_EMAIL="${PGADMIN_ADMIN_EMAIL}" PGADMIN_SETUP_PASSWORD="${PGADMIN_ADMIN_PASSWORD}"
    $STD /usr/pgadmin4/venv/bin/python3 /usr/pgadmin4/web/setup.py setup-db
  ); then
    msg_error "pgAdmin database setup failed. Re-run setup-db with PGADMIN_SETUP_EMAIL/PASSWORD set in its environment."
    if [[ -n "${PGADMIN_TEMP_CRED}" ]]; then
      rm -f "${PGADMIN_TEMP_CRED}"
    fi
    unset PGADMIN_ADMIN_PASSWORD
    exit 1
  fi
  # setup-db ran as root above; the server must own its state. Upstream's
  # setup-web.sh chowns the trees to www-data, which is also the user
  # the systemd unit below runs as.
  chown -R www-data:www-data "${PGADMIN_DATA_DIR}" "${PGADMIN_LOG_DIR}"
  msg_ok "Set Up pgAdmin Database"
else
  msg_info "pgAdmin Database Already Exists — Preserving It"
  mkdir -p "${PGADMIN_DATA_DIR}" "${PGADMIN_LOG_DIR}"
  chown -R www-data:www-data "${PGADMIN_DATA_DIR}" "${PGADMIN_LOG_DIR}"
  msg_ok "Preserved pgAdmin Database"
fi

# Create the administrator when the credentials file is missing, or
# re-apply the preserved password when this run recreated the database.
# add-user is the upstream CLI (web/setup.py), but its password argument
# must not travel in argv (world-readable via /proc/<pid>/cmdline): the
# password is exported into the environment of a tiny in-process
# wrapper that sets setup.py's argv itself via runpy, so no process
# argument list ever contains it. add-user exits 0 both when it creates
# the user and when the user already exists (printing "User already
# exists." without changing the password); a genuine failure exits
# non-zero. Treat the exit status as the verdict, then branch on the
# already-exists result: with a database recreated this run, setup-db
# already applied this password, so saving it is correct; with a
# pre-existing database the generated password was NOT applied and must
# never be saved as if it were the live password.
if [[ "${PGADMIN_DB_WAS_MISSING}" == 1 || ! -f "${PGADMIN_CREDS_FILE}" ]]; then
  PGADMIN_ADD_USER_RC=0
  PGADMIN_ADD_USER_OUT="$(
    export PGADMIN_SETUP_EMAIL="${PGADMIN_ADMIN_EMAIL}"
    export PGADMIN_SETUP_PASSWORD="${PGADMIN_ADMIN_PASSWORD}"
    runuser -u www-data -- env HOME=/var/lib/pgadmin /usr/pgadmin4/venv/bin/python3 -c 'import os,runpy,sys; sys.argv=["/usr/pgadmin4/web/setup.py","add-user",sys.argv[1],os.environ["PGADMIN_SETUP_PASSWORD"],"--admin"]; runpy.run_path("/usr/pgadmin4/web/setup.py",run_name="__main__")' "${PGADMIN_ADMIN_EMAIL}" 2>&1
  )" || PGADMIN_ADD_USER_RC=$?
  if [[ "${PGADMIN_ADD_USER_RC}" =~ ^[0-9]+$ && "${PGADMIN_ADD_USER_RC}" != 0 ]]; then
    msg_error "Failed to create the pgAdmin administrator (exit ${PGADMIN_ADD_USER_RC}). Output: ${PGADMIN_ADD_USER_OUT}"
    if [[ -n "${PGADMIN_TEMP_CRED}" ]]; then
      rm -f "${PGADMIN_TEMP_CRED}"
    fi
    unset PGADMIN_ADMIN_PASSWORD
    exit 1
  fi
  PGADMIN_WRITE_CREDS=0
  if [[ "${PGADMIN_ADD_USER_OUT}" == *"User already exists"* ]]; then
    if [[ "${PGADMIN_DB_WAS_MISSING}" == 1 ]]; then
      msg_ok "pgAdmin Administrator Already Exists (password applied by this install)"
      PGADMIN_WRITE_CREDS=1
    else
      msg_warn "pgAdmin Administrator Already Exists: the generated password was NOT applied and will not be saved (the existing password is unchanged). If you have lost it, set a new one with: /usr/pgadmin4/venv/bin/python3 /usr/pgadmin4/web/setup.py update-user ${PGADMIN_ADMIN_EMAIL} --password <new-password>"
    fi
  else
    msg_ok "Created pgAdmin Administrator"
    PGADMIN_WRITE_CREDS=1
  fi
  if [[ "${PGADMIN_WRITE_CREDS}" == 1 ]]; then
    {
      printf 'pgAdmin 4 administrator credentials (generated at install)\n'
      printf 'Email: %s\n' "${PGADMIN_ADMIN_EMAIL}"
      printf 'Password: %s\n' "${PGADMIN_ADMIN_PASSWORD}"
      printf '\nChange this password immediately after first login:\n'
      printf '  pgAdmin UI: File > Preferences, or\n'
      printf '  /usr/pgadmin4/venv/bin/python3 /usr/pgadmin4/web/setup.py update-user %s --password <new-password>\n' "${PGADMIN_ADMIN_EMAIL}"
    } >"${PGADMIN_CREDS_FILE}"
    chmod 600 "${PGADMIN_CREDS_FILE}"
    msg_ok "Wrote pgAdmin Credentials to ${PGADMIN_CREDS_FILE} (mode 600)"
  fi
  if [[ -n "${PGADMIN_TEMP_CRED}" ]]; then
    rm -f "${PGADMIN_TEMP_CRED}"
  fi
  unset PGADMIN_ADMIN_PASSWORD
fi

msg_info "Configuring pgAdmin Service"
# Upstream standalone hosting (docs: "Standalone Gunicorn Configuration"):
# ONE worker process is mandatory — pgAdmin keeps per-connection state
# (e.g. an open transaction in the Query Tool) in-process, so a second
# worker would break session affinity. 25 threads matches upstream's
# Apache mod_wsgi daemon configuration.
cat <<'EOF' >/etc/systemd/system/pgadmin4.service
[Unit]
Description=pgAdmin 4 web interface (PostgreSQL administration)
Documentation=https://www.pgadmin.org/docs/pgadmin4/latest/server_deployment.html
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=/usr/pgadmin4/web
Environment=HOME=/var/lib/pgadmin
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/pgadmin4/venv/bin/python3 -m gunicorn --bind 0.0.0.0:5050 --workers=1 --threads=25 --chdir /usr/pgadmin4/web pgAdmin4:app
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/var/lib/pgadmin /var/log/pgadmin

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Configured pgAdmin Service"

msg_info "Starting pgAdmin 4"
$STD systemctl enable -q --now pgadmin4
# Bounded readiness probe: the login page must answer HTTP 200 within
# 90s (a 5xx answer means the page is broken, not ready).
PGADMIN_READY=0
PGADMIN_DEADLINE=$((SECONDS + 90))
while ((SECONDS < PGADMIN_DEADLINE)); do
  PGADMIN_CODE="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 http://127.0.0.1:5050/login 2>/dev/null || true)"
  if [[ "${PGADMIN_CODE}" == "200" ]]; then
    PGADMIN_READY=1
    break
  fi
  sleep 2
done
if [[ "${PGADMIN_READY}" != 1 ]]; then
  msg_error "pgAdmin 4 did not answer on http://127.0.0.1:5050/login within 90 seconds. Check: journalctl -u pgadmin4"
  exit 1
fi
msg_ok "Started pgAdmin 4 (${LOCAL_IP:-127.0.0.1}:5050)"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.gnuhealth.org

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# GNU Health HIS 5.0 installer: deterministic replication of the
# underlying steps of upstream gnuhealth-control, inside an
# unprivileged Debian 13 LXC. Automation assessment, re-verified
# against pinned upstream sources on 2026-12-15:
#   - gnuhealth-control 5.0.4 (PyPI sdist, gnuhealth_control/
#     ghcontrol.py) has NO unattended mode. Its argparse surface is
#     only --basedir, --release, --ignore-bashrc, --update-config,
#     --test and --pre, and main() always enters the curses menu via
#     wrapper(GHControl, arguments). Driving that curses UI with
#     expect would mean scripting menu keystrokes and window geometry
#     against an unsupported interface, so this installer does not
#     do it. What ghcontrol does underneath the menu is plain,
#     testable commands, and those are what runs here, pinned:
#     setup_dirs (basedir, his-50, etc/log/local/attach/backup),
#     setup_virtualenv (python3 -m venv), install_core (pip install
#     into the venv), gnuhealthrc/trytond_cfg file generation, then
#     Instance.new tasks: createdb, trytond-admin --all, health
#     package activation, country and currency imports.
#   - trytond-admin 7.0.63 supports exactly the non-interactive
#     instance creation ghcontrol uses: --email on the command line
#     plus the admin password read from the file named by the
#     TRYTONPASSFILE environment variable (trytond/admin.py). No
#     prompts are answered by this installer.
#   - Upstream Ansible (codeberg gnuhealth/ansible) automates the
#     same steps for VM fleets, but as a single-LXC installer it is
#     the wrong shape: it needs an inventory with SSH hosts and
#     vault secrets, creates its own certificate authority, installs
#     a desktop client role and LibreOffice by default, and its
#     defaults still pin gh_version 5.0.4 with a demo-password
#     fallback. Rebuilding that fleet machinery inside one container
#     would be inventing the deployment it claims to automate.
#   - The stack resolves with pg_config present and fails without
#     it (verified locally on Python 3.13: pip dry-run reaches the
#     source-only psycopg2 build, which needs libpq-dev). The apt
#     step below therefore installs libpq-dev, python3-dev and gcc
#     before pip runs, exactly as upstream's Debian requirement list
#     (docs appendix, operating-system notes) prescribes.
#
# Deliberate, documented deviations from a verbatim ghcontrol run:
#   1. Pins instead of ghcontrol ranges: gnuhealth exactly 5.0.6
#      (ghcontrol would take gnuhealth>=5.0.0a1,<5.1 at run time),
#      gnuhealth-control 5.0.4, the latest Tryton 7.0.x patches and
#      gunicorn 23.0.0 (the version upstream lists as required),
#      all recorded in a pip constraints file under etc/. The
#      constraints were verified resolvable on Python 3.13 (the
#      Debian 13 interpreter) on 2026-12-15.
#   2. PostgreSQL authentication is a generated password over TCP
#      loopback (SCRAM), with the credential in trytond.conf mode
#      0600, instead of the vanilla peer socket. The upstream docs
#      explicitly allow other auth methods adapted in the config,
#      and upstream Ansible uses a password URI for remote
#      PostgreSQL. Consequence: ghcontrol createdb-style flows run
#      outside this config (a second instance) need PGPASSWORD set
#      from /root/gnu-health.creds; flows that read TRYTOND_CONFIG
#      through his-50/ghis_env (refresh, package activation) use
#      the configured URI and need nothing extra.
#   3. trytond.conf listens on 127.0.0.1:8000 instead of
#      ghcontrol's 0.0.0.0:8000. The listen setting only affects
#      the built-in werkzeug server, which production use must not
#      serve from directly; gunicorn ignores it (upstream docs say
#      so) and nginx is the only public listener here anyway.
#   4. The TRYTONPASSFILE is created mode 0600 under etc/ and
#      removed on both success and failure. ghcontrol writes it to
#      a predictable /tmp dotfile with the process umask.
#   5. Production serving is gunicorn (unix socket, 2 workers,
#      timeout 300, per the upstream production sample) behind
#      nginx on HTTPS 443 with a self-signed certificate, instead
#      of the default werkzeug 0.0.0.0:8000. Install a real
#      certificate for anything beyond a first look.
#   6. Only the core health package is activated in the initial
#      instance, as upstream prescribes for a first install. The
#      50+ optional packages are an operator decision afterwards
#      via ghcontrol (installed in the venv by the gnuhealth
#      dependency) plus an instance refresh; the special all
#      package is documented upstream as training-only.
#
# Scope limits stated plainly: this container is the server only.
# The usable client is the separate GTK gnuhealth-client on staff
# workstations (own venv, system GTK packages); there is no bundled
# web UI (Sao is an optional add-on this installer does not wire).
# Patient data at rest needs LUKS/ZFS encryption and NTP sync per
# upstream guidance; the Proxmox host storage and timezone settings
# are the operator's part of that, not this script's.
GNUHEALTH_PIN_VERSION="5.0.6"
GNUHEALTH_CONTROL_VERSION="5.0.4"
GUNICORN_VERSION="23.0.0"
TRYTOND_VERSION="7.0.63"
TRYTOND_COMPANY_VERSION="7.0.5"
TRYTOND_CURRENCY_VERSION="7.0.1"
TRYTOND_PARTY_VERSION="7.0.8"
TRYTOND_PRODUCT_VERSION="7.0.6"
PG_MAJOR="17"
GNUHEALTH_VERSION="${var_gnu_health_version:-${GNUHEALTH_PIN_VERSION}}"
BASE_DIR="/opt/gnuhealth"
HIS_DIR="${BASE_DIR}/his-50"
VENV_DIR="${HIS_DIR}/venv"
ETC_DIR="${HIS_DIR}/etc"
LOG_DIR="${HIS_DIR}/log"
RUN_DIR="${HIS_DIR}/run"
TLS_DIR="${ETC_DIR}/tls"
CONF_FILE="${ETC_DIR}/trytond.conf"
LOG_CONF_FILE="${ETC_DIR}/server_log.conf"
CONSTRAINTS_FILE="${ETC_DIR}/pip-constraints.txt"
CREDS_FILE="/root/gnu-health.creds"
STATE_DIR="/opt/gnu-health"
DB_NAME="health"
DB_USER="gnuhealth"

gnu_health_version_shape_ok() {
  [[ "$1" =~ ^5\.0\.[0-9]+$ ]]
}

gnu_health_name_shape_ok() {
  local name="$1"
  if ((${#name} > 253)); then
    return 1
  fi
  [[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && return 0
  [[ "$name" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}

gnu_health_email_shape_ok() {
  [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

# Bounded readiness probe: the gunicorn service and nginx are active
# under systemd and the HTTPS listener answers with any HTTP status
# (the Tryton root is not a public web page; a TLS+HTTP answer from
# trytond itself through nginx is the signal available without
# credentials). Anything else keeps the loop going.
gnu_health_wait_for_ready() {
  local deadline http_code
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet gnuhealth.service && systemctl is-active --quiet nginx.service; then
      http_code="$(curl -ksS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1/" 2>/dev/null || true)"
      case "$http_code" in
      200 | 301 | 302 | 401 | 403 | 404 | 405) return 0 ;;
      *)
        # Listener not answering yet (still starting up).
        ;;
      esac
    fi
    sleep 5
  done
  return 1
}

# Pre-create a mode-0600 log owned by the gnuhealth user so the
# captured output of admin commands is never world-readable.
gnu_health_prepare_log() {
  install -o gnuhealth -g gnuhealth -m 0600 /dev/null "$1"
}

if ! gnu_health_version_shape_ok "$GNUHEALTH_VERSION"; then
  msg_error "Invalid GNU Health version pin: ${GNUHEALTH_VERSION} (expected a 5.0.x release such as ${GNUHEALTH_PIN_VERSION})"
  exit 1
fi

# The TRYTONPASSFILE created below carries the generated admin
# password; refuse to run near a previous attempt's leftovers.
if [[ -s "${CREDS_FILE}" ]]; then
  msg_error "${CREDS_FILE} already exists; refusing to overwrite the operator credential copy. This installer targets a fresh container; use /usr/bin/update to upgrade an existing one."
  exit 1
fi
if [[ -e "${HIS_DIR}" ]]; then
  msg_error "${HIS_DIR} already exists; refusing to install over an existing GNU Health tree. This installer targets a fresh container."
  exit 1
fi

GNUHEALTH_ADMIN_EMAIL="${var_gnu_health_admin_email:-admin@example.com}"
if ! gnu_health_email_shape_ok "$GNUHEALTH_ADMIN_EMAIL"; then
  msg_error "Invalid var_gnu_health_admin_email: ${GNUHEALTH_ADMIN_EMAIL} (expected an address such as admin@example.com)"
  exit 1
fi

SERVER_NAME="${var_gnu_health_fqdn:-}"
if [[ -n "${SERVER_NAME}" ]]; then
  if ! gnu_health_name_shape_ok "$SERVER_NAME"; then
    msg_error "Invalid var_gnu_health_fqdn: ${SERVER_NAME} (expected a dotted hostname or IPv4 literal such as his.example.com)"
    exit 1
  fi
else
  SERVER_NAME="$(hostname -I 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}')"
  if [[ -z "${SERVER_NAME}" ]]; then
    SERVER_NAME="localhost"
    msg_warn "No preset var_gnu_health_fqdn and no IPv4 address found on this container right now. The self-signed certificate will be issued for localhost; GTK clients will warn or refuse on name mismatch. Recreate with var_gnu_health_fqdn set for anything beyond a first look."
  else
    msg_warn "No var_gnu_health_fqdn preset; the self-signed certificate is issued for the container IP ${SERVER_NAME}. For workstation clients, recreate with var_gnu_health_fqdn set to a name that resolves to this container, or replace the certificate in ${TLS_DIR} afterwards."
  fi
fi

msg_info "Installing Dependencies"
if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y \
  ca-certificates \
  curl \
  gcc \
  gettext \
  graphviz \
  libpq-dev \
  libreoffice-nogui \
  nginx \
  openssl \
  patch \
  "postgresql-${PG_MAJOR}" \
  "postgresql-client-${PG_MAJOR}" \
  python3 \
  python3-dev \
  python3-pip \
  python3-venv \
  util-linux; then
  msg_error "apt dependency install failed (see output above). Check: journalctl -n 100 and /var/log/dpkg.log. The system user and generated credentials have not been created yet, so fix the cause (often a transient mirror or index error) and reinstall the container."
  exit 1
fi
if ! command -v runuser >/dev/null 2>&1; then
  msg_error "runuser is missing after installing util-linux; cannot drop privileges to the gnuhealth and postgres users. Check: dpkg -L util-linux | grep runuser"
  exit 1
fi
msg_ok "Installed Dependencies"

msg_info "Starting PostgreSQL ${PG_MAJOR} (Debian 13 native cluster, pinned major)"
systemctl enable -q postgresql.service
systemctl restart postgresql.service
PG_READY_DEADLINE=$((SECONDS + 120))
until runuser -u postgres -- pg_isready -q 2>/dev/null; do
  if ((SECONDS >= PG_READY_DEADLINE)); then
    msg_error "PostgreSQL ${PG_MAJOR} did not become ready within 120 seconds. Check: journalctl -u postgresql -n 50 and pg_lsclusters."
    exit 1
  fi
  sleep 5
done
PG_VERSION_NUM="$(runuser -u postgres -- psql -tAc 'SHOW server_version_num' 2>/dev/null | tr -d '[:space:]')"
if [[ ! "$PG_VERSION_NUM" =~ ^[0-9]+$ ]] || ((PG_VERSION_NUM < 150000)); then
  msg_error "PostgreSQL server version check failed (server_version_num=${PG_VERSION_NUM:-empty}); GNU Health requires PostgreSQL 15 or newer. Check: pg_lsclusters."
  exit 1
fi
msg_ok "PostgreSQL server is ready (server_version_num ${PG_VERSION_NUM})"
unset PG_VERSION_NUM PG_READY_DEADLINE

msg_info "Creating the gnuhealth operating system user and directory tree"
if id gnuhealth >/dev/null 2>&1; then
  msg_info "OS user gnuhealth already exists; reusing it (upstream docs skip creation in this case)"
else
  $STD useradd --create-home --shell /bin/bash gnuhealth
fi
mkdir -p \
  "${BASE_DIR}/cache/pip" \
  "${ETC_DIR}" \
  "${LOG_DIR}" \
  "${HIS_DIR}/local" \
  "${HIS_DIR}/attach" \
  "${HIS_DIR}/backup" \
  "${RUN_DIR}" \
  "${TLS_DIR}"
chown -R gnuhealth:gnuhealth "${BASE_DIR}"
chmod 0755 "${BASE_DIR}"
chmod 0750 "${ETC_DIR}" "${LOG_DIR}" "${HIS_DIR}/local" "${HIS_DIR}/attach" "${HIS_DIR}/backup" "${RUN_DIR}" "${TLS_DIR}"
msg_ok "Created directory tree under ${BASE_DIR}"

msg_info "Generating GNU Health credentials"
GNUHEALTH_DB_PASSWORD="$(openssl rand -hex 16)"
GNUHEALTH_ADMIN_PASSWORD="$(openssl rand -hex 16)"
if [[ ! "$GNUHEALTH_DB_PASSWORD" =~ ^[0-9a-f]{32}$ || ! "$GNUHEALTH_ADMIN_PASSWORD" =~ ^[0-9a-f]{32}$ ]]; then
  msg_error "Generated credential failed its shape check; refusing to continue"
  exit 1
fi
(
  umask 077
  {
    printf 'GNU Health HIS Credentials (generated at install time; keep private)\n'
    printf 'Server name (self-signed HTTPS certificate issued for it): %s\n' "$SERVER_NAME"
    printf 'Tryton admin login user: admin\n'
    printf 'Tryton admin password: %s\n' "$GNUHEALTH_ADMIN_PASSWORD"
    printf 'Admin email recorded at instance creation: %s\n' "$GNUHEALTH_ADMIN_EMAIL"
    printf 'Database: %s (user %s, TCP loopback 127.0.0.1:5432, SCRAM password auth)\n' "$DB_NAME" "$DB_USER"
    printf 'Database password: %s\n' "$GNUHEALTH_DB_PASSWORD"
    printf 'gnuhealth pin installed: %s (pip constraints in %s)\n' "$GNUHEALTH_VERSION" "$CONSTRAINTS_FILE"
    printf 'PostgreSQL major: %s (Debian 13 package postgresql-%s, loopback only)\n' "$PG_MAJOR" "$PG_MAJOR"
    printf 'Note: change the admin password after first login and after creating your company. The database password also lives in %s (mode 0600, owner gnuhealth). This container is the server only; install gnuhealth-client on staff workstations.\n' "$CONF_FILE"
  } >"$CREDS_FILE"
)
chmod 600 "$CREDS_FILE"
msg_ok "Wrote operator credential copy to ${CREDS_FILE} (mode 0600, values never printed)"

msg_info "Creating the PostgreSQL role and verifying loopback SCRAM authentication"
if [[ "$(runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = '${DB_USER}'" 2>/dev/null | tr -d '[:space:]')" == "1" ]]; then
  msg_error "PostgreSQL role ${DB_USER} already exists; refusing to guess its password or privileges on a supposedly fresh container. Check: runuser -u postgres -- psql -c '\\du'"
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
# The SQL goes over stdin, never a file: a file under /root would be
# unreadable to the postgres user (/root is mode 0700), which is how
# the dockur E2E caught this. The role name is a fixed constant and
# the password is hex-only (shape-checked above), so interpolating
# both into the statement cannot break out of it.
if ! printf "CREATE ROLE %s LOGIN CREATEDB NOSUPERUSER NOCREATEROLE PASSWORD '%s';\n" "$DB_USER" "$GNUHEALTH_DB_PASSWORD" | runuser -u postgres -- psql -v ON_ERROR_STOP=1 >/dev/null 2>&1; then
  msg_error "Creating the PostgreSQL role ${DB_USER} failed. Check: journalctl -u postgresql -n 50."
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
for pg_hba_line in "127.0.0.1/32" "::1/128"; do
  if ! grep -Eq "^host[[:space:]]+all[[:space:]]+all[[:space:]]+${pg_hba_line}[[:space:]]+scram-sha-256" "/etc/postgresql/${PG_MAJOR}/main/pg_hba.conf"; then
    msg_error "pg_hba.conf has no scram-sha-256 host line for ${pg_hba_line}; the loopback password login this installer configures would not be accepted. Edit /etc/postgresql/${PG_MAJOR}/main/pg_hba.conf, reload PostgreSQL, and reinstall."
    unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
    exit 1
  fi
done
msg_ok "PostgreSQL role ${DB_USER} created (CREATEDB, no superuser, no createrole; loopback SCRAM lines verified)"

msg_info "Writing GNU Health configuration (the files ghcontrol generates, pinned)"
{
  printf 'gnuhealth==%s\n' "$GNUHEALTH_VERSION"
  printf 'gnuhealth-control==%s\n' "$GNUHEALTH_CONTROL_VERSION"
  printf 'trytond==%s\n' "$TRYTOND_VERSION"
  printf 'trytond-company==%s\n' "$TRYTOND_COMPANY_VERSION"
  printf 'trytond-currency==%s\n' "$TRYTOND_CURRENCY_VERSION"
  printf 'trytond-party==%s\n' "$TRYTOND_PARTY_VERSION"
  printf 'trytond-product==%s\n' "$TRYTOND_PRODUCT_VERSION"
  printf 'gunicorn==%s\n' "$GUNICORN_VERSION"
} >"$CONSTRAINTS_FILE"
chown gnuhealth:gnuhealth "$CONSTRAINTS_FILE"
chmod 0644 "$CONSTRAINTS_FILE"

(
  umask 077
  cat >"$CONF_FILE" <<EOF
# Generated by the GNU Health LXC installer (same shape as gnuhealth-control)
[database]
uri = postgresql://${DB_USER}:${GNUHEALTH_DB_PASSWORD}@localhost:5432
path = ${HIS_DIR}/attach

[web]
# Loopback only; this affects the built-in werkzeug server, which
# production traffic must not use directly. Gunicorn ignores it.
listen = 127.0.0.1:8000
EOF
)
chown gnuhealth:gnuhealth "$CONF_FILE"
chmod 0600 "$CONF_FILE"

cat >"$LOG_CONF_FILE" <<EOF
[formatters]
keys=simple

[handlers]
keys=rotate,console

[loggers]
keys=root

[formatter_simple]
format=[%(asctime)s] %(levelname)s:%(name)s:%(message)s
datefmt=%a %b %d %H:%M:%S %Y

[handler_rotate]
class=handlers.TimedRotatingFileHandler
args=('${LOG_DIR}/his_server.log', 'D', 1, 30)
formatter=simple

[handler_console]
class=StreamHandler
formatter=simple
args=(sys.stdout,)

[logger_root]
level=WARNING
handlers=rotate,console
EOF
chown gnuhealth:gnuhealth "$LOG_CONF_FILE"
chmod 0644 "$LOG_CONF_FILE"

cat >"${ETC_DIR}/gnuhealthrc" <<EOF
export VIRTUAL_ENV=${VENV_DIR}
export PATH=${HIS_DIR}:${VENV_DIR}/bin:\$PATH
export TRYTOND_CONFIG=${CONF_FILE}
export TRYTOND_LOGGING_CONFIG=${LOG_CONF_FILE}
export GNUHEALTH_HIS_BASE=${HIS_DIR}

alias cdlogs='cd ${LOG_DIR}'
alias cdbase='cd ${HIS_DIR}'

# Avoid accidental execution of rm, mv or cp
alias | grep rm= &> /dev/null || alias rm='rm -i'
alias | grep mv= &> /dev/null || alias mv='mv -i'
alias | grep cp= &> /dev/null || alias cp='cp -i'
EOF
cat >"${HIS_DIR}/ghis_env" <<EOF
#!/usr/bin/env bash

[[ -f ${VENV_DIR}/bin/activate ]] && source ${VENV_DIR}/bin/activate
[[ -f ${ETC_DIR}/gnuhealthrc ]] && source ${ETC_DIR}/gnuhealthrc

export GNUHEALTH_ENV=1

exec "\$@"
EOF
cat >"${HIS_DIR}/start_gnuhealth" <<EOF
#!/usr/bin/env bash

${HIS_DIR}/ghis_env trytond "\$@"
EOF
cat >"${HIS_DIR}/editconf" <<EOF
#!/usr/bin/env bash

if command -v nano &> /dev/null; then
    export EDITOR=nano
else
    export EDITOR=vi
fi

\$EDITOR ${CONF_FILE} "\$@"
EOF
chown gnuhealth:gnuhealth "${ETC_DIR}/gnuhealthrc" "${HIS_DIR}/ghis_env" "${HIS_DIR}/start_gnuhealth" "${HIS_DIR}/editconf"
chmod 0644 "${ETC_DIR}/gnuhealthrc"
chmod 0755 "${HIS_DIR}/ghis_env" "${HIS_DIR}/start_gnuhealth" "${HIS_DIR}/editconf"
if [[ -f /home/gnuhealth/.bashrc ]] && ! grep -q "GNUHEALTH_BEGIN_SETTING" /home/gnuhealth/.bashrc; then
  {
    printf '\n### GNUHEALTH_BEGIN_SETTING ###\n'
    printf '[[ -f %s/etc/gnuhealthrc ]] && source %s/etc/gnuhealthrc\n' "$HIS_DIR" "$HIS_DIR"
    printf '### GNUHEALTH_END_SETTING ###\n'
  } >>/home/gnuhealth/.bashrc
  chown gnuhealth:gnuhealth /home/gnuhealth/.bashrc
fi
msg_ok "Wrote trytond.conf (mode 0600), server_log.conf, gnuhealthrc and the ghis_env/start_gnuhealth/editconf wrappers"

msg_info "Creating the GNU Health virtual environment"
if ! runuser -u gnuhealth -- env HOME=/home/gnuhealth /usr/bin/python3 -m venv "$VENV_DIR"; then
  msg_error "Creating the virtual environment at ${VENV_DIR} failed (python3-venv missing or unwritable target). Check: runuser -u gnuhealth -- /usr/bin/python3 --version"
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
if [[ ! -x "${VENV_DIR}/bin/python" ]]; then
  msg_error "Virtual environment python missing at ${VENV_DIR}/bin/python after venv creation; refusing to continue."
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
msg_ok "Created virtual environment"

msg_info "Installing GNU Health ${GNUHEALTH_VERSION} into the virtual environment (pinned by pip constraints; psycopg2 builds from source against libpq-dev)"
gnu_health_prepare_log "${LOG_DIR}/install_deps.log"
if ! runuser -u gnuhealth -- env HOME=/home/gnuhealth "${VENV_DIR}/bin/python" -m pip install \
  --cache-dir "${BASE_DIR}/cache/pip" \
  --constraint "$CONSTRAINTS_FILE" \
  --upgrade \
  "gnuhealth==${GNUHEALTH_VERSION}" \
  "trytond[postgresql]" \
  "gunicorn==${GUNICORN_VERSION}" \
  >"${LOG_DIR}/install_deps.log" 2>&1; then
  msg_error "pip install of the pinned GNU Health stack failed. The captured pip output is at ${LOG_DIR}/install_deps.log (mode 0600). A frequent cause is a missing pg_config: this installer installs libpq-dev, so re-check apt output and reinstall the container if that package failed."
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
if [[ ! -x "${VENV_DIR}/bin/trytond-admin" || ! -x "${VENV_DIR}/bin/gunicorn" ]]; then
  msg_error "pip reported success but trytond-admin or gunicorn is missing from ${VENV_DIR}/bin; refusing to claim a working server (pip log: ${LOG_DIR}/install_deps.log, mode 0600)."
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
msg_ok "Installed the pinned stack ($(runuser -u gnuhealth -- env HOME=/home/gnuhealth "${VENV_DIR}/bin/python" -m pip show gnuhealth 2>/dev/null | awk '/^Version:/ {print $2}'))"

msg_info "Creating the ${DB_NAME} database instance (ghcontrol task sequence, non-interactively)"
gnu_health_prepare_log "${LOG_DIR}/createdb.log"
if ! PGPASSWORD="$GNUHEALTH_DB_PASSWORD" createdb -h localhost -p 5432 -U "$DB_USER" "$DB_NAME" >"${LOG_DIR}/createdb.log" 2>&1; then
  msg_error "createdb for ${DB_NAME} failed. Captured output: ${LOG_DIR}/createdb.log (mode 0600). Check loopback SCRAM login as ${DB_USER} from ${CREDS_FILE}."
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
msg_ok "Created database ${DB_NAME} owned by ${DB_USER}"

GNUHEALTH_PASSFILE="${ETC_DIR}/.tryton-admin-pass"
install -o gnuhealth -g gnuhealth -m 0600 /dev/null "$GNUHEALTH_PASSFILE"
printf '%s\n' "$GNUHEALTH_ADMIN_PASSWORD" >"$GNUHEALTH_PASSFILE"
chmod 0600 "$GNUHEALTH_PASSFILE"
gnu_health_prepare_log "${LOG_DIR}/create_instance.log"
if ! runuser -u gnuhealth -- env \
  HOME=/home/gnuhealth \
  TRYTOND_CONFIG="$CONF_FILE" \
  TRYTOND_LOGGING_CONFIG="$LOG_CONF_FILE" \
  TRYTONPASSFILE="$GNUHEALTH_PASSFILE" \
  "${VENV_DIR}/bin/trytond-admin" -d "$DB_NAME" --email "$GNUHEALTH_ADMIN_EMAIL" --all -vv \
  >"${LOG_DIR}/create_instance.log" 2>&1; then
  rm -f "$GNUHEALTH_PASSFILE"
  msg_error "trytond-admin initialisation of ${DB_NAME} failed. Captured output: ${LOG_DIR}/create_instance.log (mode 0600)."
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
rm -f "$GNUHEALTH_PASSFILE"
msg_ok "Initialised instance ${DB_NAME} with admin user admin (TRYTONPASSFILE removed)"

gnu_health_prepare_log "${LOG_DIR}/install_health_package.log"
if ! runuser -u gnuhealth -- env \
  HOME=/home/gnuhealth \
  TRYTOND_CONFIG="$CONF_FILE" \
  TRYTOND_LOGGING_CONFIG="$LOG_CONF_FILE" \
  "${VENV_DIR}/bin/trytond-admin" -d "$DB_NAME" --update health --activate-dependencies -vv \
  >"${LOG_DIR}/install_health_package.log" 2>&1; then
  msg_error "Activating the core health package failed. Captured output: ${LOG_DIR}/install_health_package.log (mode 0600)."
  unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
  exit 1
fi
msg_ok "Activated the core health package"

for import_step in trytond_import_countries trytond_import_currencies; do
  gnu_health_prepare_log "${LOG_DIR}/${import_step}.log"
  if ! runuser -u gnuhealth -- env \
    HOME=/home/gnuhealth \
    TRYTOND_CONFIG="$CONF_FILE" \
    TRYTOND_LOGGING_CONFIG="$LOG_CONF_FILE" \
    "${VENV_DIR}/bin/${import_step}" -d "$DB_NAME" \
    >"${LOG_DIR}/${import_step}.log" 2>&1; then
    msg_error "${import_step} failed. Captured output: ${LOG_DIR}/${import_step}.log (mode 0600)."
    unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD
    exit 1
  fi
  msg_ok "Ran ${import_step}"
done
unset GNUHEALTH_DB_PASSWORD GNUHEALTH_ADMIN_PASSWORD

msg_info "Issuing the self-signed nginx certificate for ${SERVER_NAME}"
if [[ "$SERVER_NAME" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  CERT_SAN="IP:${SERVER_NAME}"
else
  CERT_SAN="DNS:${SERVER_NAME}"
fi
# OpenSSL caps the CN at 64 characters, but the name validator
# accepts hostnames up to 253; keep a short fixed CN and carry the
# full name (or IP) only in subjectAltName above.
if ! $STD openssl req -x509 -nodes -newkey rsa:2048 -sha256 -days 825 \
  -keyout "${TLS_DIR}/gnu-health.key" \
  -out "${TLS_DIR}/gnu-health.crt" \
  -subj "/CN=GNU Health HIS" \
  -addext "subjectAltName=${CERT_SAN}"; then
  msg_error "Self-signed certificate generation failed (openssl). Check: openssl version"
  exit 1
fi
if [[ ! -s "${TLS_DIR}/gnu-health.crt" || ! -s "${TLS_DIR}/gnu-health.key" ]]; then
  msg_error "Certificate files are missing or empty after openssl ran; refusing to configure nginx on a broken certificate."
  exit 1
fi
chown gnuhealth:gnuhealth "${TLS_DIR}/gnu-health.key"
chmod 0600 "${TLS_DIR}/gnu-health.key"
chmod 0644 "${TLS_DIR}/gnu-health.crt"
unset CERT_SAN
msg_ok "Issued self-signed certificate (CN=GNU Health HIS, subjectAltName for ${SERVER_NAME}, 825 days; replace ${TLS_DIR}/gnu-health.crt and .key with a real certificate for production)"

msg_info "Configuring gunicorn (upstream production shape)"
cat >"${ETC_DIR}/gunicorn.cfg.py" <<EOF
bind = "unix:${RUN_DIR}/gunicorn-his.socket"
workers = 2
timeout = 300
pidfile = "${RUN_DIR}/gunicorn-his.pid"
errorlog = "${LOG_DIR}/gunicorn-error.log"
accesslog = "${LOG_DIR}/gunicorn-access.log"
umask = 0o007
EOF
chown gnuhealth:gnuhealth "${ETC_DIR}/gunicorn.cfg.py"
chmod 0644 "${ETC_DIR}/gunicorn.cfg.py"
# nginx workers run as www-data and must traverse the run directory
# and connect to the socket (mode 0770 via the gunicorn umask).
usermod -aG gnuhealth www-data

cat >"/etc/systemd/system/gnuhealth.service" <<EOF
[Unit]
Description=GNU Health HIS Server (Tryton via Gunicorn)
After=network.target postgresql.service
Requires=postgresql.service

[Service]
Type=simple
User=gnuhealth
Group=gnuhealth
WorkingDirectory=${HIS_DIR}
Environment=TRYTOND_CONFIG=${CONF_FILE}
Environment=TRYTOND_LOGGING_CONFIG=${LOG_CONF_FILE}
ExecStartPre=/bin/mkdir -p ${RUN_DIR}
ExecStart=${VENV_DIR}/bin/gunicorn -c ${ETC_DIR}/gunicorn.cfg.py trytond.application:app
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/gnuhealth.service
msg_ok "Wrote gunicorn configuration and the gnuhealth systemd service"

msg_info "Configuring nginx as the HTTPS reverse proxy"
cat >"/etc/nginx/sites-available/gnu-health" <<EOF
server {
    listen 443 ssl;
    server_name ${SERVER_NAME};

    ssl_certificate ${TLS_DIR}/gnu-health.crt;
    ssl_certificate_key ${TLS_DIR}/gnu-health.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    location / {
        # Attachment uploads travel as base64 JSON-RPC in the request
        # body, so nginx's 1m default would reject them with 413
        # before Tryton sees them. 100M is bounded and stays far
        # below Tryton's own authenticated request cap.
        client_max_body_size 100M;
        proxy_pass http://unix:${RUN_DIR}/gunicorn-his.socket;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_redirect off;
        proxy_read_timeout 300s;
    }
}
EOF
chmod 0644 /etc/nginx/sites-available/gnu-health
ln -sf /etc/nginx/sites-available/gnu-health /etc/nginx/sites-enabled/gnu-health
rm -f /etc/nginx/sites-enabled/default
if ! $STD nginx -t; then
  msg_error "nginx configuration test failed after installing the gnu-health site. Check: nginx -T"
  exit 1
fi
msg_ok "Configured nginx (HTTPS 443 proxying to the gunicorn unix socket; Debian default site removed)"

msg_info "Recording installed GNU Health pin"
mkdir -p "$STATE_DIR"
printf '%s\n' "$GNUHEALTH_VERSION" >"${STATE_DIR}/.version"
printf '%s\n' "$PG_MAJOR" >"${STATE_DIR}/.pg-major"
{
  printf 'gnuhealth %s\n' "$GNUHEALTH_VERSION"
  printf 'trytond %s\n' "$TRYTOND_VERSION"
  printf 'gunicorn %s\n' "$GUNICORN_VERSION"
  printf 'postgresql %s (Debian package)\n' "$PG_MAJOR"
} >"${STATE_DIR}/.versions"
chmod 0644 "${STATE_DIR}/.version" "${STATE_DIR}/.pg-major" "${STATE_DIR}/.versions"
msg_ok "Recorded installed versions in ${STATE_DIR}/.versions"

msg_info "Creating GNU Health Updater"
cat <<'EOF' >/usr/local/bin/gnu-health-update
#!/usr/bin/env bash
# gnu-health-update [latest | 5.0.x]
# Upgrades gnuhealth inside the existing venv from the recorded pip
# constraints (Tryton 7.0 pins, gunicorn pin), snapshots the
# database, the etc tree and the pip freeze first, refreshes the
# instance with trytond-admin --all (the refresh ghcontrol runs),
# restarts the gunicorn service and gates on the HTTPS probe. On
# failure it reinstalls the previous pin, refreshes again and
# re-probes, reporting the outcome either way and always exiting
# nonzero when the update itself failed. Database migrations run
# by newer Tryton modules may not be reversible by a downgrade:
# if the rollback probe fails, the snapshot dump in
# /var/backups/gnu-health is the restore point. Snapshots contain
# the database password (etc copy); protect and prune by hand.
set -u

PIN_VERSION="5.0.6"
CONTROL_VERSION="5.0.4"
GUNICORN_VERSION="23.0.0"
TRYTOND_VERSION="7.0.63"
TRYTOND_COMPANY_VERSION="7.0.5"
TRYTOND_CURRENCY_VERSION="7.0.1"
TRYTOND_PARTY_VERSION="7.0.8"
TRYTOND_PRODUCT_VERSION="7.0.6"
HIS_DIR="/opt/gnuhealth/his-50"
VENV_DIR="${HIS_DIR}/venv"
ETC_DIR="${HIS_DIR}/etc"
CONF_FILE="${ETC_DIR}/trytond.conf"
LOG_CONF_FILE="${ETC_DIR}/server_log.conf"
DB_NAME="health"
DB_USER="gnuhealth"
STATE_DIR="/opt/gnu-health"
BACKUP_ROOT="/var/backups/gnu-health"
LOCK_FILE="/var/lock/gnu-health-update.lock"

log() { printf '%s\n' "$*"; }
die() { printf 'gnu-health-update: %s\n' "$*" >&2; exit 1; }

[[ -x "${VENV_DIR}/bin/trytond-admin" ]] || die "no GNU Health venv found at ${VENV_DIR}; no installation here"
[[ -f "${CONF_FILE}" ]] || die "no trytond.conf at ${CONF_FILE}"
for tool in curl flock pg_dump runuser sed systemctl; do
  command -v "${tool}" >/dev/null 2>&1 || die "required tool missing: ${tool}"
done

run_gnuhealth() {
  runuser -u gnuhealth -- env HOME=/home/gnuhealth "$@"
}

gnu_health_wait_for_ready() {
  local deadline http_code
  deadline=$((SECONDS + 180))
  while ((SECONDS < deadline)); do
    if systemctl is-active --quiet gnuhealth.service && systemctl is-active --quiet nginx.service; then
      http_code="$(curl -ksS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1/" 2>/dev/null || true)"
      case "${http_code}" in
      200 | 301 | 302 | 401 | 403 | 404 | 405) return 0 ;;
      *)
        # Listener not answering yet (still starting up).
        ;;
      esac
    fi
    sleep 5
  done
  return 1
}

write_constraints() {
  local version="$1" file="$2"
  {
    printf 'gnuhealth==%s\n' "${version}"
    printf 'gnuhealth-control==%s\n' "${CONTROL_VERSION}"
    printf 'trytond==%s\n' "${TRYTOND_VERSION}"
    printf 'trytond-company==%s\n' "${TRYTOND_COMPANY_VERSION}"
    printf 'trytond-currency==%s\n' "${TRYTOND_CURRENCY_VERSION}"
    printf 'trytond-party==%s\n' "${TRYTOND_PARTY_VERSION}"
    printf 'trytond-product==%s\n' "${TRYTOND_PRODUCT_VERSION}"
    printf 'gunicorn==%s\n' "${GUNICORN_VERSION}"
  } >"${file}"
  # pip reads this file as gnuhealth; root's umask (077/027) must not
  # make it unreadable. It holds version pins only, no credentials.
  chmod 0644 "${file}"
}

write_series_constraints() {
  local file="$1"
  {
    printf 'gnuhealth-control==%s\n' "${CONTROL_VERSION}"
    printf 'trytond==%s\n' "${TRYTOND_VERSION}"
    printf 'trytond-company==%s\n' "${TRYTOND_COMPANY_VERSION}"
    printf 'trytond-currency==%s\n' "${TRYTOND_CURRENCY_VERSION}"
    printf 'trytond-party==%s\n' "${TRYTOND_PARTY_VERSION}"
    printf 'trytond-product==%s\n' "${TRYTOND_PRODUCT_VERSION}"
    printf 'gunicorn==%s\n' "${GUNICORN_VERSION}"
  } >"${file}"
  # Readable by gnuhealth regardless of root's umask (pins only).
  chmod 0644 "${file}"
}

pip_install_pin() {
  local version="$1" logfile="$2"
  run_gnuhealth "${VENV_DIR}/bin/python" -m pip install \
    --cache-dir /opt/gnuhealth/cache/pip \
    --constraint "${WORK}/constraints.txt" \
    --upgrade \
    "gnuhealth==${version}" \
    "trytond[postgresql]" \
    "gunicorn==${GUNICORN_VERSION}" \
    >"${logfile}" 2>&1
}

refresh_instance() {
  local logfile="$1"
  runuser -u gnuhealth -- env \
    HOME=/home/gnuhealth \
    TRYTOND_CONFIG="${CONF_FILE}" \
    TRYTOND_LOGGING_CONFIG="${LOG_CONF_FILE}" \
    "${VENV_DIR}/bin/trytond-admin" -d "${DB_NAME}" --all -vv \
    >"${logfile}" 2>&1
}

target="${1:-latest}"
if [[ "${target}" != "latest" && ! "${target}" =~ ^5\.0\.[0-9]+$ ]]; then
  die "invalid version '${target}' (want latest or a 5.0.x gnuhealth version such as ${PIN_VERSION})"
fi

# Take the lock before observing the installed version: an
# overlapping invocation that read the current version before
# acquiring it could act on a stale value after the lock holder
# finishes.
exec 9>"${LOCK_FILE}"
flock -n 9 || die "another gnu-health-update is running"

current="$(run_gnuhealth "${VENV_DIR}/bin/python" -m pip show gnuhealth 2>/dev/null | awk '/^Version:/ {print $2}')"
[[ -n "${current}" ]] || die "gnuhealth is not installed in ${VENV_DIR}"

db_pass="$(sed -n 's|^[[:space:]]*uri[[:space:]]*=[[:space:]]*postgresql://gnuhealth:\([^@]*\)@.*|\1|p' "${CONF_FILE}" | head -n 1)"
[[ "${db_pass}" =~ ^[0-9a-f]+$ ]] || die "could not read the database password from ${CONF_FILE}; refusing to upgrade without a snapshot"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
# The pip steps run as the gnuhealth user and must read the
# constraints and logs inside WORK; mktemp creates mode 0700.
chmod 0755 "${WORK}"

if [[ "${target}" == "latest" ]]; then
  log "Resolving the newest gnuhealth in the 5.0 series (constraints pin Tryton ${TRYTOND_VERSION} and gunicorn ${GUNICORN_VERSION})"
  write_series_constraints "${WORK}/series-constraints.txt"
  # --upgrade is load-bearing: without it pip accepts an installed
  # matching 5.0.x as already satisfied and selects nothing, even
  # when a newer 5.0.x exists (probed with pip: installed 5.0.6,
  # available 5.0.7 -- no candidate without --upgrade, candidate
  # with it). The candidate is read from pip's machine-readable
  # --report JSON, pre-created gnuhealth-owned so the dropped-
  # privilege pip can write it inside the root-owned WORK dir.
  install -o gnuhealth -g gnuhealth -m 0644 /dev/null "${WORK}/pip-report.json"
  if ! run_gnuhealth "${VENV_DIR}/bin/python" -m pip install --dry-run --upgrade \
    --report "${WORK}/pip-report.json" \
    --cache-dir /opt/gnuhealth/cache/pip \
    --constraint "${WORK}/series-constraints.txt" \
    'gnuhealth>=5.0.0,<5.1' \
    'trytond[postgresql]' \
    "gunicorn==${GUNICORN_VERSION}" >/dev/null 2>&1; then
    die "could not resolve the newest gnuhealth 5.0.x from the package index; refusing to continue before any mutation (selecting the recorded pin instead could downgrade a newer install)"
  fi
  if ! resolved="$("${VENV_DIR}/bin/python" -c 'import json, sys
report = json.load(open(sys.argv[1]))
print(next((item["metadata"]["version"] for item in report["install"] if item["metadata"]["name"].lower() == "gnuhealth"), ""))' "${WORK}/pip-report.json")"; then
    die "could not parse the pip resolution report for the newest gnuhealth 5.0.x; refusing to continue before any mutation"
  fi
  if [[ "${resolved}" =~ ^5\.0\.[0-9]+$ ]]; then
    if [[ "${resolved}" != "${current}" && "${current}" =~ ^5\.0\.[0-9]+$ ]] && ((10#${resolved##*.} < 10#${current##*.})); then
      die "resolved gnuhealth ${resolved} is older than the installed ${current}; refusing to downgrade via latest resolution"
    fi
    target="${resolved}"
  elif [[ -z "${resolved}" ]]; then
    # The --upgrade dry-run succeeded but its report installs
    # nothing: the installed version is already the newest 5.0.x,
    # so the refresh-only path below is the correct outcome.
    target="${current}"
    log "gnuhealth ${current} is already the newest 5.0.x; refreshing the instance only"
  else
    die "resolved gnuhealth '${resolved}' is not a 5.0.x version; refusing to continue"
  fi
fi
[[ "${target}" =~ ^5\.0\.[0-9]+$ ]] || die "resolved target '${target}' is not a 5.0.x version; refusing to continue"
write_constraints "${target}" "${WORK}/constraints.txt"

stamp="$(date +%Y%m%d%H%M%S)"
snapshot="${BACKUP_ROOT}/${stamp}"
mkdir -p "${snapshot}" || die "could not create snapshot directory ${snapshot}"
chmod 700 "${BACKUP_ROOT}" "${snapshot}" 2>/dev/null || true

log "Snapshotting database, etc tree and pip freeze to ${snapshot}"
cp -a "${ETC_DIR}" "${snapshot}/etc" || die "could not snapshot ${ETC_DIR}"
run_gnuhealth "${VENV_DIR}/bin/python" -m pip freeze >"${snapshot}/pip-freeze.txt" \
  || die "pip freeze snapshot failed; nothing was upgraded"
PGPASSWORD="${db_pass}" pg_dump -h localhost -p 5432 -U "${DB_USER}" -d "${DB_NAME}" -f "${snapshot}/health.sql" \
  || die "database snapshot failed (see above); nothing was upgraded"
unset db_pass
[[ -s "${snapshot}/health.sql" ]] || die "database snapshot is empty; refusing to continue"
chmod 600 "${snapshot}/health.sql" "${snapshot}/pip-freeze.txt"
log "Snapshot complete: ${snapshot} (database dump, etc copy, pip freeze; contains the database password, prune by hand)"

rollback() {
  local rb_log="${WORK}/rollback.log"
  log "Attempting rollback to gnuhealth ${current}"
  write_constraints "${current}" "${WORK}/constraints.txt"
  if ! pip_install_pin "${current}" "${rb_log}"; then
    cp "${rb_log}" "${snapshot}/rollback-pip.log" 2>/dev/null || true
    log "WARNING: rollback pip install failed; captured output kept at ${snapshot}/rollback-pip.log"
    return 1
  fi
  if ! refresh_instance "${WORK}/rollback-refresh.log"; then
    cp "${WORK}/rollback-refresh.log" "${snapshot}/rollback-refresh.log" 2>/dev/null || true
    log "WARNING: rollback instance refresh failed; captured output kept at ${snapshot}/rollback-refresh.log"
    return 1
  fi
  systemctl restart gnuhealth.service || true
  if gnu_health_wait_for_ready; then
    log "Rolled back to gnuhealth ${current} and the HTTPS probe passes again"
    return 0
  fi
  log "WARNING: rollback also failed the probe. The snapshot at ${snapshot} is the restore point; newer database migrations may be irreversible by downgrade alone, so restoring ${snapshot}/health.sql with pg_restore or psql may be required before restarting gnuhealth"
  return 1
}

if [[ "${target}" == "${current}" ]]; then
  log "gnuhealth ${target} is already installed; refreshing the instance and re-probing"
  refresh_instance "${snapshot}/refresh.log" || die "instance refresh failed (log: ${snapshot}/refresh.log)"
  systemctl restart gnuhealth.service || die "restarting gnuhealth failed (no version change was made; check journalctl -u gnuhealth)"
  gnu_health_wait_for_ready || die "gnuhealth did not pass the HTTPS probe after refresh (no version change was made; check journalctl -u gnuhealth -u nginx)"
  log "gnuhealth ${target} refreshed successfully"
  exit 0
fi

log "Upgrading gnuhealth ${current} -> ${target} inside ${VENV_DIR}"
if ! pip_install_pin "${target}" "${WORK}/pip-install.log"; then
  cp "${WORK}/pip-install.log" "${snapshot}/pip-install.log" 2>/dev/null || true
  log "WARNING: pip upgrade failed; captured output kept at ${snapshot}/pip-install.log"
  rollback || true
  die "upgrade to ${target} failed; see the rollback outcome above and the snapshot at ${snapshot}"
fi

log "Refreshing instance ${DB_NAME} (trytond-admin --all) and restarting gnuhealth"
if ! refresh_instance "${snapshot}/refresh.log"; then
  log "WARNING: instance refresh failed"
  rollback || true
  die "instance refresh after upgrade to ${target} failed; see the rollback outcome above and the snapshot at ${snapshot} (log: ${snapshot}/refresh.log)"
fi
systemctl restart gnuhealth.service || true
if ! gnu_health_wait_for_ready; then
  log "WARNING: gnuhealth ${target} did not pass the HTTPS probe"
  rollback || true
  die "update to ${target} failed the readiness probe; see the rollback outcome above and the snapshot at ${snapshot}"
fi

printf '%s\n' "${target}" >"${STATE_DIR}/.version"
log "Updated gnuhealth to ${target} (snapshot kept at ${snapshot})"
EOF
chmod +x /usr/local/bin/gnu-health-update
msg_ok "Created GNU Health Updater"

msg_info "Enabling and starting GNU Health services"
systemctl enable -q gnuhealth.service
systemctl enable -q nginx.service
systemctl restart gnuhealth.service
systemctl restart nginx.service
msg_ok "Restarted gnuhealth and nginx"

msg_info "Waiting for GNU Health readiness (gunicorn and nginx active, HTTPS 443 answering)"
if ! gnu_health_wait_for_ready; then
  msg_error "GNU Health did not become ready within 180 seconds (gnuhealth and nginx active plus HTTPS probe). Check: journalctl -u gnuhealth -u nginx -n 50 and journalctl -u postgresql -n 50. Operator credentials: ${CREDS_FILE} (mode 0600)."
  exit 1
fi
msg_ok "GNU Health is serving (gunicorn active behind nginx HTTPS 443)"

msg_info "Note: this is the SERVER only. Install the GTK gnuhealth-client on staff workstations (upstream: system GTK packages plus a venv with pip install gnuhealth-client), point it at this container, and log in as admin with the password from ${CREDS_FILE}. The first-login wizard asks you to create your company (health centre); extra users come after that. There is no bundled web UI: Sao is an optional add-on this installer does not wire."
msg_info "Note: only the core health package is activated. To add department packages later, run ghcontrol inside the venv as the gnuhealth user (his-50/ghis_env ghcontrol, or su - gnuhealth), add the package, refresh the instance, then activate modules per database in the client. Upstream reserves the all package for training. ghcontrol flows that create a new database with bare createdb need PGPASSWORD exported from ${CREDS_FILE} first, because this installer uses SCRAM password auth instead of the vanilla peer socket."
msg_info "Note: allow 443/tcp to this container in the Proxmox host firewall. PostgreSQL 5432 stays on loopback inside the container and must not be published. The certificate is self-signed for ${SERVER_NAME}; replace ${TLS_DIR}/gnu-health.crt and ${TLS_DIR}/gnu-health.key with a real certificate (and restart nginx) for anything beyond a first look."
msg_info "Note: patient data needs encrypted storage for PostgreSQL data and ${HIS_DIR}/attach (LUKS/ZFS on the Proxmox host side) and NTP sync on server and clients, per upstream guidance. Back up the PostgreSQL database plus ${HIS_DIR} (they contain the attachments and the database password in etc/trytond.conf); snapshot dumps from updates land in /var/backups/gnu-health and are secret-bearing."
msg_info "Note: updates run through /usr/bin/update (gnu-health-update): it snapshots the database, etc tree and pip freeze, pip-upgrades gnuhealth inside the venv under the recorded constraints, refreshes the instance with trytond-admin --all, restarts gunicorn and gates on the HTTPS probe, reinstalling the previous pin and re-refreshing on failure. Database migrations may be irreversible by downgrade; the snapshot dump is the restore point."

motd_ssh
customize
cleanup_lxc

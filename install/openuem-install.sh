#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://openuem.eu

# Install scripts run inside the container via core's
# FUNCTIONS_FILE_PATH injection (install.func), like every other
# install/*-install.sh (e.g. install/ztnet-install.sh); the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenUEM server (console + workers + NATS + OCSP) is published natively
# for Debian as the `openuem-server` package in upstream's signed apt
# repository (https://apt.openuem.eu, suite "stable"). The .rpm asset in
# the GitHub release of open-uem/openuem-console is the RedHat build and
# must not be installed on Debian. This installer follows upstream's
# documented Linux install (docs/Installation/Server/linux): add the
# signed repository, provision a local PostgreSQL database (upstream
# requires a Postgres reachable before install), preseed the debconf
# questions so the all-components single-host install runs unattended,
# and let the package postinst generate the CA and component
# certificates. See docs/02-Installation/01-Server/03-linux.md upstream.
#
# Hostname: upstream issues the console (and NATS/OCSP) certificates for
# the DNS names given in debconf, and the console refuses plain-IP
# access because the certificate is bound to a name. The CT hostname is
# used as the single DNS name for every component, so set
# var_hostname (or the container hostname) to a name that resolves to
# this container before installing. The Debian default hostname of a
# fresh LXC is not a DNS name, so it is rejected below rather than
# silently minting unusable certificates.

OPENUEM_DB_NAME="openuem"
OPENUEM_DB_USER="openuem"
OPENUEM_DB_HOST="127.0.0.1"
OPENUEM_DB_PORT="5432"
OPENUEM_SECRETS_FILE="/root/.openuem-secrets"

# --- arch abcd (repo publishes amd64/arm64 only) ------------------------------
arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
case "$arch" in
amd64 | x86_64) OPENUEM_ARCH="amd64" ;;
arm64 | aarch64) OPENUEM_ARCH="arm64" ;;
*)
  msg_error "Unsupported architecture: ${arch} (upstream publishes openuem-server for amd64 and arm64 only)"
  exit 1
  ;;
esac

# --- hostname / DNS name -------------------------------------------------------
# Explicit override wins (var_openuem_domain / OPENUEM_DOMAIN); otherwise
# use the container's FQDN. `hostname -s` would truncate an FQDN hostname
# to its first label, so it is deliberately not used here. When the CT
# was created with a bare hostname, try expanding it with the first
# search domain from /etc/resolv.conf and accept the result only if it
# resolves. Single-label names that do not resolve are refused: upstream
# binds the console certificate to a DNS name, so an unresolvable name
# would mint a certificate no browser can ever validate.
openuem_hostname="${var_openuem_domain:-${OPENUEM_DOMAIN:-}}"
if [[ -z "$openuem_hostname" ]]; then
  openuem_hostname="$(hostname -f 2>/dev/null || true)"
fi
if [[ -z "$openuem_hostname" || "$openuem_hostname" != *.* ]]; then
  openuem_nodename="$(hostname 2>/dev/null || true)"
  if [[ "$openuem_nodename" == *.* ]]; then
    openuem_hostname="$openuem_nodename"
  fi
fi
if [[ -z "$openuem_hostname" || "$openuem_hostname" != *.* ]]; then
  openuem_short="$(hostname -s 2>/dev/null || true)"
  openuem_search_domain="$(awk '/^search[[:space:]]+/ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
  if [[ -n "$openuem_short" && -n "$openuem_search_domain" ]]; then
    openuem_fqdn="${openuem_short}.${openuem_search_domain}"
    if getent hosts "$openuem_fqdn" >/dev/null 2>&1; then
      openuem_hostname="$openuem_fqdn"
    fi
  fi
fi
if [[ -z "$openuem_hostname" || "$openuem_hostname" != *.* ]]; then
  msg_error "No resolvable DNS name for this container (hostname: '$(hostname 2>/dev/null || echo unknown)'). OpenUEM issues its console certificate for a DNS name and IP access fails TLS verification. Re-run the CT script with var_hostname set to a resolvable FQDN (e.g. openuem.example.com), set var_openuem_domain, or add the name to DNS//etc/hosts pointing at this container."
  exit 1
fi
case "$openuem_hostname" in
*[!A-Za-z0-9.-]* | "" | -* | .*)
  msg_error "Invalid OpenUEM hostname/DNS name: '${openuem_hostname}'"
  exit 1
  ;;
esac
# A trailing dot is legal DNS but breaks the debconf string compares for
# the certificate SAN list upstream builds, so normalize it away.
openuem_hostname="${openuem_hostname%.}"

# --- dependencies --------------------------------------------------------------
msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  debconf \
  gnupg \
  jq \
  openssl \
  postgresql \
  sudo
msg_ok "Installed Dependencies"

# --- upstream signed apt repository --------------------------------------------
msg_info "Adding OpenUEM Repository"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
  https://apt.openuem.eu/pgp-key.public | gpg --batch --yes --dearmor -o /usr/share/keyrings/openuem.gpg
printf 'deb [arch=%s signed-by=/usr/share/keyrings/openuem.gpg] https://apt.openuem.eu stable main\n' \
  "$OPENUEM_ARCH" >/etc/apt/sources.list.d/openuem.list
$STD apt-get update
if ! apt-cache policy openuem-server 2>/dev/null | grep -q "https://apt.openuem.eu"; then
  msg_error "openuem-server is not offered by the OpenUEM apt repository (apt.openuem.eu) for ${OPENUEM_ARCH}; refusing to continue."
  exit 1
fi
msg_ok "Added OpenUEM Repository"

# --- local PostgreSQL database -------------------------------------------------
# Re-running the installer (or a resumed install) must not rotate the
# password out from under the already-written openuem.ini, and must not
# drop an existing database. Generate once, persist root-only, reuse.
msg_info "Provisioning PostgreSQL Database"
$STD systemctl enable --now postgresql
umask 077
if [[ -f "$OPENUEM_SECRETS_FILE" ]]; then
  # shellcheck disable=SC1090
  . "$OPENUEM_SECRETS_FILE"
fi
# Recovery before generation (PRRT_kwDOT3k7I87EVb4j): on a re-run over
# an existing install the secrets file may be empty/missing while
# /etc/openuem-server/openuem.ini still holds the live credentials
# ([DB] PostgresPassword, [JWT] Key). Generating a replacement here was
# then persisted, applied via ALTER ROLE below, and — when the apt
# candidate matched the installed package — the INI was left unchanged,
# so the running server kept authenticating with the OLD password
# against a database that now expected the NEW one. Recover the
# configured values into the secrets file instead; if the INI yields
# nothing usable, stop BEFORE touching PostgreSQL and let the operator
# restore the secrets file (fresh installs have no INI and skip this).
ini_db_val=""
ini_jwt_val=""
if [[ -f /etc/openuem-server/openuem.ini ]]; then
  ini_db_val="$(awk -F'=' '/^[[:space:]]*PostgresPassword[[:space:]]*=/ {v=$2; sub(/^[[:space:]]+/,"",v); sub(/[[:space:]]+$/,"",v)} END {print v}' /etc/openuem-server/openuem.ini 2>/dev/null || true)"
  ini_jwt_val="$(awk -F'=' '/^[[:space:]]*Key[[:space:]]*=/ && in_jwt {v=$2; sub(/^[[:space:]]+/,"",v); sub(/[[:space:]]+$/,"",v)} /^\[JWT\]/ {in_jwt=1} /^\[/ && !/^\[JWT\]/ {in_jwt=0} END {print v}' /etc/openuem-server/openuem.ini 2>/dev/null || true)"
fi
if [[ -z "${OPENUEM_DB_PASSWORD:-}" && -n "$ini_db_val" ]]; then
  OPENUEM_DB_PASSWORD="$ini_db_val"
fi
if [[ -z "${OPENUEM_JWT_KEY:-}" && -n "$ini_jwt_val" ]]; then
  OPENUEM_JWT_KEY="$ini_jwt_val"
fi
if [[ -f /etc/openuem-server/openuem.ini && -z "${OPENUEM_DB_PASSWORD:-}" ]]; then
  msg_error "Existing OpenUEM configuration found (/etc/openuem-server/openuem.ini) but no database password could be recovered from ${OPENUEM_SECRETS_FILE} or the INI ([DB] PostgresPassword). Refusing to generate a replacement, persist it, and ALTER ROLE — that would strand the installed server authenticating with the old password. Restore the password in ${OPENUEM_SECRETS_FILE} (OPENUEM_DB_PASSWORD=...) or in the INI, then re-run; PostgreSQL has not been touched."
  exit 1
fi
if [[ -z "${OPENUEM_DB_PASSWORD:-}" ]]; then
  OPENUEM_DB_PASSWORD="$(openssl rand -hex 24)"
fi
if [[ -z "${OPENUEM_JWT_KEY:-}" ]]; then
  OPENUEM_JWT_KEY="$(openssl rand -hex 16)"
fi
# DB/JWT values flow into debconf-set-selections heredocs below: keep
# them to hex/alnum so a poisoned secrets file cannot inject extra
# debconf answers or break the SQL literal quoting. Validate first, then
# persist, then touch PostgreSQL.
if [[ ! "$OPENUEM_DB_PASSWORD" =~ ^[A-Za-z0-9]{8,128}$ ]]; then
  msg_error "Refusing unsafe database password value in ${OPENUEM_SECRETS_FILE}."
  exit 1
fi
if [[ ! "$OPENUEM_JWT_KEY" =~ ^[A-Za-z0-9]{32}$ ]]; then
  msg_error "Refusing unsafe JWT key value in ${OPENUEM_SECRETS_FILE}."
  exit 1
fi

# Persist the effective values for re-runs BEFORE PostgreSQL is touched:
# an interrupted earlier write can leave the file empty or half-written,
# and a later run must never generate a fresh password it then applies
# via ALTER ROLE while openuem.ini still holds the previous one. Write
# both values atomically (temp file in the same directory + rename);
# existing values are preserved because they were sourced above and only
# missing ones were generated. Each write runs under the restrictive
# umask set above.
{
  printf 'OPENUEM_DB_PASSWORD=%s\n' "$OPENUEM_DB_PASSWORD"
  printf 'OPENUEM_JWT_KEY=%s\n' "$OPENUEM_JWT_KEY"
} >"${OPENUEM_SECRETS_FILE}.tmp.$$"
chmod 0600 "${OPENUEM_SECRETS_FILE}.tmp.$$"
mv -f "${OPENUEM_SECRETS_FILE}.tmp.$$" "$OPENUEM_SECRETS_FILE"
chmod 0600 "$OPENUEM_SECRETS_FILE"
# Deliberately no `umask 022` reset here (PRRT_kwDOT3k7I87EVb4o): the
# restrictive 077 mask stays in force through the openuem-server package
# install below, whose postinst creates the CA and component private
# keys without setting a mask. Under 022 they would be created 0644 in
# 0755 directories — world-readable until the postinst's final
# chmod -R ug+rwX,o-rwx — letting any local account copy the CA key and
# sign trusted certificates. Under 077 they are born 0600 in 0700 dirs.
# Later writes that need broader access set modes explicitly (e.g. the
# install -d -m 0755 systemd drop-in dirs below).

# Create the role + database idempotently as the postgres superuser.
runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${OPENUEM_DB_USER}') THEN
    CREATE ROLE ${OPENUEM_DB_USER} LOGIN PASSWORD '${OPENUEM_DB_PASSWORD}';
  ELSE
    ALTER ROLE ${OPENUEM_DB_USER} WITH LOGIN PASSWORD '${OPENUEM_DB_PASSWORD}';
  END IF;
END
\$\$;
SQL
db_exists="$(runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname = '${OPENUEM_DB_NAME}'" 2>/dev/null || true)"
if [[ "$db_exists" != "1" ]]; then
  runuser -u postgres -- createdb -O "$OPENUEM_DB_USER" "$OPENUEM_DB_NAME"
fi
# Upstream requires the connecting user to create the schema: grant
# CREATE on the public schema (PostgreSQL 15+ removed public CREATE).
runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q -c \
  "GRANT ALL ON SCHEMA public TO ${OPENUEM_DB_USER}; ALTER DATABASE ${OPENUEM_DB_NAME} OWNER TO ${OPENUEM_DB_USER};" \
  "$OPENUEM_DB_NAME"
# PostgreSQL's default Debian pg_hba.conf uses peer/scram for host
# connections from localhost; a TCP password login as the app user must
# work at install time (cert-manager in the postinst connects over TCP).
if ! PGPASSWORD="${OPENUEM_DB_PASSWORD}" psql \
  "host=${OPENUEM_DB_HOST} port=${OPENUEM_DB_PORT} user=${OPENUEM_DB_USER} dbname=${OPENUEM_DB_NAME}" \
  -v ON_ERROR_STOP=1 -q -c "SELECT 1;" >/dev/null 2>&1; then
  msg_error "PostgreSQL TCP login as ${OPENUEM_DB_USER} failed. Check pg_hba.conf allows scram-sha-256 host authentication for 127.0.0.1/32, then re-run."
  exit 1
fi
msg_ok "Provisioned PostgreSQL Database"

# --- preseed debconf: all components, one host --------------------------------
# Question keys verified against the templates of
# openuem-server_0.12.0_amd64.deb (open-uem/openuem-console v0.12.0).
# certificate-generation=true makes the postinst create the CA and all
# component certificates; reverse-proxy name/auth-port stay empty (no
# proxy in this LXC). nats-cluster stays false (single node).
msg_info "Preseeding OpenUEM Configuration"
debconf-set-selections <<EOF
openuem-server openuem-server/select-components multiselect OpenUEM Web Console, OpenUEM NATS Server, OpenUEM Agent Worker, OpenUEM Notification Worker, OpenUEM Cert Manager Worker, OpenUEM OCSP Responder
openuem-server openuem-server/postgres-host string ${OPENUEM_DB_HOST}
openuem-server openuem-server/postgres-port string ${OPENUEM_DB_PORT}
openuem-server openuem-server/postgres-username string ${OPENUEM_DB_USER}
openuem-server openuem-server/postgres-password password ${OPENUEM_DB_PASSWORD}
openuem-server openuem-server/postgres-database string ${OPENUEM_DB_NAME}
openuem-server openuem-server/domain string ${openuem_hostname}
openuem-server openuem-server/certificate-generation boolean true
openuem-server openuem-server/certificate-generation-for-reverse-proxy string
openuem-server openuem-server/certificate-org-name string OpenUEM
openuem-server openuem-server/certificate-org-country string ES
openuem-server openuem-server/certificate-org-province string OpenUEM
openuem-server openuem-server/certificate-org-locality string OpenUEM
openuem-server openuem-server/certificate-org-address string OpenUEM
openuem-server openuem-server/nats-server string ${openuem_hostname}
openuem-server openuem-server/nats-port string 4433
openuem-server openuem-server/nats-cluster boolean false
openuem-server openuem-server/ocsp-server string ${openuem_hostname}
openuem-server openuem-server/ocsp-port string 8000
openuem-server openuem-server/console-server string ${openuem_hostname}
openuem-server openuem-server/console-port string 1323
openuem-server openuem-server/auth-port string 1324
openuem-server openuem-server/reverse-proxy-auth-port string
openuem-server openuem-server/console-jwt-key password ${OPENUEM_JWT_KEY}
openuem-server openuem-server/console-jwt-key-repeat password ${OPENUEM_JWT_KEY}
openuem-server openuem-server/admin-cert-password password
openuem-server openuem-server/admin-cert-password-again password
openuem-server openuem-server/admin-add-cert-username string
EOF
msg_ok "Preseeded OpenUEM Configuration"

# --- install the server package ------------------------------------------------
msg_info "Installing OpenUEM Server (certificate generation can take several minutes)"
if [[ -f /etc/openuem-server/openuem.ini ]]; then
  # Re-run of the installer over an existing install: the postinst only
  # writes openuem.ini on a fresh install, so this is a package upgrade.
  openuem_candidate="$(apt-cache policy openuem-server 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
  if [[ -z "$openuem_candidate" || "$openuem_candidate" == "(none)" ]]; then
    msg_error "No openuem-server candidate offered by apt.openuem.eu; refusing to continue."
    exit 1
  fi
  openuem_installed="$(dpkg-query -W -f='${Version}' openuem-server 2>/dev/null || echo '')"
  if [[ "$openuem_candidate" != "$openuem_installed" ]]; then
    DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "openuem-server=${openuem_candidate}"
  else
    printf '%s\n' "${openuem_installed}" >"$HOME/.openuem"
    msg_ok "OpenUEM Server ${openuem_installed} already installed; skipping package install"
  fi
else
  DEBIAN_FRONTEND=noninteractive $STD apt-get install -y openuem-server
fi
printf '%s\n' "$(dpkg-query -W -f='${Version}' openuem-server 2>/dev/null || echo '')" >"$HOME/.openuem"
msg_ok "Installed OpenUEM Server"

# --- restart-on-failure drop-ins ----------------------------------------------
# Upstream units ship no Restart= policy, so a crashed worker stays
# down until manual intervention. Add the repository-standard
# drop-in to every OpenUEM unit that exists after install.
msg_info "Adding Restart-On-Failure Policy"
for openuem_unit in \
  openuem-console.service \
  openuem-agent-worker.service \
  openuem-cert-manager-worker.service \
  openuem-notification-worker.service \
  openuem-nats.service \
  openuem-ocsp-responder.service \
  openuem-server-updater.service; do
  if [[ -f "/etc/systemd/system/${openuem_unit}" ]]; then
    install -d -m 0755 "/etc/systemd/system/${openuem_unit}.d"
    cat >"/etc/systemd/system/${openuem_unit}.d/override.conf" <<'DROPIN'
[Service]
Restart=on-failure
RestartSec=5
DROPIN
  fi
done
$STD systemctl daemon-reload
msg_ok "Added Restart-On-Failure Policy"

# --- verify services came up ----------------------------------------------------
msg_info "Verifying OpenUEM Services"
openuem_services_failed=""
declare -A openuem_component_of=(
  [openuem-console]="Console"
  [openuem-agent-worker]="AgentWorker"
  [openuem-cert-manager-worker]="CertManagerWorker"
  [openuem-notification-worker]="NotificationWorker"
  [openuem-nats]="NATS"
  [openuem-ocsp-responder]="OCSP"
)
for openuem_unit in \
  openuem-console \
  openuem-agent-worker \
  openuem-cert-manager-worker \
  openuem-notification-worker \
  openuem-nats \
  openuem-ocsp-responder; do
  openuem_ini_key="${openuem_component_of[$openuem_unit]}"
  if grep -Eq "^[[:space:]]*${openuem_ini_key}[[:space:]]*=[[:space:]]*yes" /etc/openuem-server/openuem.ini 2>/dev/null; then
    if ! systemctl is-active --quiet "${openuem_unit}"; then
      openuem_services_failed="${openuem_services_failed} ${openuem_unit}"
    fi
  fi
done
if systemctl list-unit-files --no-legend "openuem-server-updater.service" 2>/dev/null | grep -q .; then
  if ! systemctl is-active --quiet openuem-server-updater; then
    openuem_services_failed="${openuem_services_failed} openuem-server-updater"
  fi
fi
if [[ -n "$openuem_services_failed" ]]; then
  msg_error "OpenUEM service(s) failed to start:${openuem_services_failed}. Check: journalctl -u 'openuem-*' --no-pager -n 100"
  exit 1
fi
if [[ ! -s /etc/openuem-server/certificates/users/admin.pfx ]]; then
  msg_error "Admin client certificate was not generated (/etc/openuem-server/certificates/users/admin.pfx missing or empty). Without it the console cannot be logged into. Check: journalctl -u openuem-cert-manager-worker --no-pager -n 100"
  exit 1
fi
chmod 0600 /etc/openuem-server/certificates/users/admin.pfx 2>/dev/null || true
msg_ok "Verified OpenUEM Services"

motd_ssh
customize
cleanup_lxc

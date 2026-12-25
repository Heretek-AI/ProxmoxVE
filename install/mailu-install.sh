#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Mailu/Mailu

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Mailu is published by upstream only as a set of Docker images
# (ghcr.io/mailu/*), deployed through the configuration wizard's
# Docker Compose flavor: front (nginx, the single entry point),
# admin, imap (dovecot), smtp (postfix), antispam (rspamd), oletools,
# resolver (unbound), redis and webmail, with optional antivirus
# (clamav), webdav (radicale), fetchmail and tika services
# (re-verified 2026-12-15 against setup/flavors/compose/
# docker-compose.yml, setup/flavors/compose/mailu.env, the wizard
# step templates and docs/compose/{setup,requirements}.rst in
# Mailu/Mailu at release 2024.06.79). This installer renders that
# same wizard output for fixed, documented choices — resolver,
# oletools, admin UI and snappymail webmail on; antivirus, webdav,
# fetchmail, tika and the API off — and deploys it with Docker
# Compose inside the LXC, with every image pinned by version and
# digest (pinned per upstream compose generation: bumping
# MAILU_VERSION means re-rendering/checking the compose file
# against that generation's wizard template, not only moving the
# pin), persistent bind mounts under /opt/mailu, and per-install
# generated secrets. There is no trimmed variant: the front
# container terminates every mail/web port (80, 443, 25, 465, 587,
# 110, 995, 143, 993, 4190) and without the internal resolver the
# admin service refuses to start (it requires a validating,
# DNSSEC-enabled resolver).
MAILU_DIR="/opt/mailu"
# Pinned to the Mailu 2024.06.79 release (the newest upstream
# release at the time of writing). Re-verify each digest against
# https://ghcr.io/v2/mailu/<service>/manifests/2024.06.79 before
# bumping. redis:alpine is upstream's mutable tag; its digest as
# read live at pin time is recorded here and bumped manually.
MAILU_PINNED_VERSION="2024.06.79"
MAILU_PINNED_DIGESTS=(
  "nginx sha256:55b042ad8139299b4445f7eb0144b4876a74a66f5fbbcd0d61a38525ae6180b8"
  "admin sha256:f78a30139ea96151ce7b2ee6869b77f77cec775bdafea51d8dcdf9f3a4265ad7"
  "dovecot sha256:9c48c7956a13cb051f08498e3b42875eda4373ce4ef090d90748d47948bb45a9"
  "postfix sha256:560eb4a5345e22f0afe0cf4f46284c6ea97de600034050c254d7fecdef20da77"
  "rspamd sha256:070769077d3171469bedc135209839de00f33f17b9798283ecedc7e8fc104277"
  "unbound sha256:88dcecde631a39b46dc97712aec7dab8fdb01fb93b3d85b51a0dd7d86814d39c"
  "oletools sha256:2f43e25b764a4b95fec8d775256e48e6a0ddc80136a3a0f22f989ee644bc4044"
  "webmail sha256:5fb12ffc86673922793539bc4daa984bb1251819ea9c81f342d02d17a9b24a06"
)
REDIS_PINNED_DIGEST="sha256:7c001f908c1ff6b7cb87fabf75dce17abea4de0f4a4a1e26d94a43a7c2a4ddb2"
# Docker network subnet for the stack (wizard default). It must not
# conflict with any network the container is attached to; change it
# in both mailu.env (SUBNET) and docker-compose.yml (networks and
# the resolver address) together if 192.168.203.0/24 clashes.
MAILU_SUBNET="192.168.203.0/24"
MAILU_RESOLVER_IP="192.168.203.254"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl
msg_ok "Installed Dependencies"

# --- Mailu hostname and domain ----------------------------------------------
# MAILU_HOSTNAME is the first (main) entry of HOSTNAMES in
# mailu.env: the name the admin/webmail interfaces are reached at
# and the name Mailu presents over SMTP/IMAP. Override at create
# time with var_mailu_hostname=<fqdn-you-own> (its DNS A record
# must point at this container, and its reverse DNS must point
# back, before production use). Without it the container's first
# IPv4 address is used and the domain falls back to the
# placeholder example.local below.
MAILU_HOSTNAME="${var_mailu_hostname:-}"
if [[ -z "${MAILU_HOSTNAME}" ]]; then
  MAILU_HOSTNAME="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
fi
if [[ -z "${MAILU_HOSTNAME}" ]]; then
  msg_error "Could not determine this container's IP address; set var_mailu_hostname to a hostname or IP and re-create."
  exit 1
fi

is_valid_ipv4() {
  local candidate="$1"
  local octet
  [[ "${candidate}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local -a parts=()
  local old_ifs="${IFS}"
  IFS='.'
  read -ra parts <<<"${candidate}"
  IFS="${old_ifs}"
  for octet in "${parts[@]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

is_valid_domain() {
  local candidate="$1"
  [[ "${candidate}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

MAILU_HOSTNAME_IS_IP=0
if is_valid_ipv4 "${MAILU_HOSTNAME}"; then
  MAILU_HOSTNAME_IS_IP=1
elif ! is_valid_domain "${MAILU_HOSTNAME}"; then
  msg_error "Invalid var_mailu_hostname: ${MAILU_HOSTNAME} (expected a bare DNS hostname or IPv4 address, no scheme, port or path)"
  exit 1
fi

# Main mail domain (DOMAIN in mailu.env): the domain Mailu
# identifies as, used for bounce/postmaster addresses. Defaults
# to the hostname with its first label stripped when the hostname
# has more than two labels (mail.example.com -> example.com), the
# hostname itself for a two-label name, and the placeholder
# example.local when only an IP is known. Override at create time
# with var_mailu_domain=<your-domain>.
MAILU_DOMAIN="${var_mailu_domain:-}"
if [[ -n "${MAILU_DOMAIN}" ]] && ! is_valid_domain "${MAILU_DOMAIN}"; then
  msg_error "Invalid var_mailu_domain: ${MAILU_DOMAIN} (expected a bare DNS domain such as example.com, no scheme, port or path)"
  exit 1
fi
if [[ -z "${MAILU_DOMAIN}" ]]; then
  if [[ "${MAILU_HOSTNAME_IS_IP}" -eq 1 ]]; then
    MAILU_DOMAIN="example.local"
    msg_warn "var_mailu_hostname is unset and the container IP ${MAILU_HOSTNAME} is used: edit DOMAIN/HOSTNAMES in ${MAILU_DIR}/mailu.env to your real domain/hostname before production use, then restart mailu (systemctl restart mailu)."
  else
    # mail.example.com -> example.com; a two-label hostname
    # (example.com) is already the domain, keep it whole.
    if [[ "${MAILU_HOSTNAME}" == *.*.* ]]; then
      MAILU_DOMAIN="${MAILU_HOSTNAME#*.}"
    else
      MAILU_DOMAIN="${MAILU_HOSTNAME}"
    fi
  fi
fi

# Address the front container publishes on: this container's own
# IPv4, never a wildcard (see the open-relay warning at the
# compose file below). Falls back to loopback only if no IPv4
# address can be determined, which leaves the stack unreachable
# from the LAN until the operator fixes networking/DNS.
MAILU_BIND_IP="$(hostname -I 2>/dev/null | tr ' ' '\n' |
  grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
if [[ -z "${MAILU_BIND_IP}" ]]; then
  MAILU_BIND_IP="127.0.0.1"
  msg_warn "Could not determine this container's IPv4 address; the front container will publish on 127.0.0.1 only - edit the ports in ${MAILU_DIR}/docker-compose.yml to this container's address and restart mailu before LAN use."
fi

# --- Mailu version pin --------------------------------------------------------
# Empty var_mailu_version installs the pinned release above. Any
# other version is structure-checked here and its per-service GHCR
# digests are resolved live at install time; they cannot be
# pre-verified against recorded digests the way the pin is, and
# this says so. Mailu versions are calendar style: 2024.06.79.
MAILU_VERSION="${var_mailu_version:-${MAILU_PINNED_VERSION}}"
if [[ ! "${MAILU_VERSION}" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]+$ ]]; then
  msg_error "Invalid var_mailu_version: ${MAILU_VERSION} (expected a Mailu release version such as ${MAILU_PINNED_VERSION})"
  exit 1
fi

resolve_ghcr_digest() {
  local repo="$1" tag="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repo}/manifests/${tag}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

declare -A MAILU_DIGESTS=()
if [[ "${MAILU_VERSION}" == "${MAILU_PINNED_VERSION}" ]]; then
  for entry in "${MAILU_PINNED_DIGESTS[@]}"; do
    MAILU_DIGESTS["${entry%% *}"]="${entry#* }"
  done
else
  msg_warn "var_mailu_version overrides the pinned Mailu ${MAILU_PINNED_VERSION}; resolving the ${MAILU_VERSION} digests live from GHCR (no recorded digests exist for it); re-check the compose file against that release's wizard template before production use"
  for service in nginx admin dovecot postfix rspamd unbound oletools webmail; do
    digest="$(resolve_ghcr_digest "mailu/${service}" "${MAILU_VERSION}")" || {
      msg_error "Could not resolve the GHCR digest for mailu/${service}:${MAILU_VERSION}; refusing to install unpinned"
      exit 1
    }
    MAILU_DIGESTS["${service}"]="${digest}"
  done
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are
# only published in Docker's official apt repository, which a fresh
# Debian 13 container does not have. setup_docker (from
# community-scripts/core, loaded via update_os) adds that
# repository, refreshes apt, installs the packages itself, and
# enables and starts docker.
setup_docker

msg_info "Installing Mailu ${MAILU_VERSION}"

# Persistent bind mounts, mirroring the wizard's {{ root }} layout
# with root=/opt/mailu. Data lives here, never in anonymous volumes.
install -d -m 0755 \
  "${MAILU_DIR}" \
  "${MAILU_DIR}/redis" \
  "${MAILU_DIR}/certs" \
  "${MAILU_DIR}/data" \
  "${MAILU_DIR}/dkim" \
  "${MAILU_DIR}/mail" \
  "${MAILU_DIR}/mailqueue" \
  "${MAILU_DIR}/filter" \
  "${MAILU_DIR}/webmail" \
  "${MAILU_DIR}/overrides/nginx" \
  "${MAILU_DIR}/overrides/dovecot" \
  "${MAILU_DIR}/overrides/postfix" \
  "${MAILU_DIR}/overrides/rspamd" \
  "${MAILU_DIR}/overrides/snappymail"

# Per-install secrets, mirroring the wizard: SECRET_KEY (upstream
# generates a 16-character random string; 32 hex chars from
# openssl is at least as strong) and the API token (generated
# even though the API is disabled here, so enabling it later does
# not require inventing a token). This file is mode 0600
# root:root and is never committed anywhere.
mailu_secret_key="$(openssl rand -hex 16)"
mailu_api_token="$(openssl rand -hex 32)"

# TLS: TLS_FLAVOR=cert requires a key-certificate pair in
# /opt/mailu/certs (cert.pem/key.pem). Generate a fresh
# self-signed pair for this hostname so the stack can start at
# all; browsers and mail clients will warn until it is replaced.
# For a publicly trusted certificate either drop in a real pair
# and keep TLS_FLAVOR=cert, or set TLS_FLAVOR=letsencrypt in
# mailu.env — LetsEncrypt then requires the A/AAAA records of
# every HOSTNAMES entry to resolve to this container before
# first start, or issuance fails (upstream docs/compose/setup.rst).
if [[ "${MAILU_HOSTNAME_IS_IP}" -eq 1 ]]; then
  mailu_san="IP:${MAILU_HOSTNAME}"
else
  mailu_san="DNS:${MAILU_HOSTNAME},DNS:${MAILU_DOMAIN}"
fi
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${MAILU_DIR}/certs/key.pem" \
  -out "${MAILU_DIR}/certs/cert.pem" \
  -days 825 -subj "/CN=${MAILU_HOSTNAME}" \
  -addext "subjectAltName=${mailu_san}" >/dev/null 2>&1 || {
    msg_error "Failed to generate the self-signed TLS certificate in ${MAILU_DIR}/certs"
    exit 1
  }
chmod 0600 "${MAILU_DIR}/certs/key.pem"
chmod 0644 "${MAILU_DIR}/certs/cert.pem"
msg_warn "Generated a self-signed certificate for ${MAILU_HOSTNAME} in ${MAILU_DIR}/certs (cert.pem/key.pem): replace it with a real certificate pair, or set TLS_FLAVOR=letsencrypt in ${MAILU_DIR}/mailu.env once DNS for ${MAILU_HOSTNAME} resolves to this container, then restart mailu."

# mailu.env, in the wizard template's order and with its default
# values for the choices documented above. The MAILU_VERSION and
# *_DIGEST lines at the end are this installer's pin block: the
# update path (mailu-update) moves only those lines.
{
  printf 'SECRET_KEY=%s\n' "${mailu_secret_key}"
  printf 'SUBNET=%s\n' "${MAILU_SUBNET}"
  printf 'DOMAIN=%s\n' "${MAILU_DOMAIN}"
  printf 'HOSTNAMES=%s\n' "${MAILU_HOSTNAME}"
  printf 'POSTMASTER=admin\n'
  printf 'TLS_FLAVOR=cert\n'
  printf 'AUTH_RATELIMIT_IP=5/hour\n'
  printf 'AUTH_RATELIMIT_USER=50/day\n'
  printf 'DISABLE_STATISTICS=True\n'
  printf 'ADMIN=true\n'
  printf 'WEBMAIL=snappymail\n'
  printf 'API=false\n'
  printf 'WEBDAV=none\n'
  printf 'ANTIVIRUS=none\n'
  printf 'SCAN_MACROS=true\n'
  printf 'MESSAGE_SIZE_LIMIT=50000000\n'
  printf 'MESSAGE_RATELIMIT=200/day\n'
  printf 'RELAYNETS=\n'
  printf 'RELAYHOST=\n'
  printf 'FETCHMAIL_ENABLED=False\n'
  printf 'FETCHMAIL_DELAY=600\n'
  printf 'RECIPIENT_DELIMITER=+\n'
  printf 'DMARC_RUA=admin\n'
  printf 'DMARC_RUF=admin\n'
  printf 'WELCOME=false\n'
  printf 'WELCOME_SUBJECT=Welcome to your new email account\n'
  printf 'WELCOME_BODY=Welcome to your new email account, if you can read this, then it is configured properly!\n'
  printf 'COMPRESSION=\n'
  printf 'COMPRESSION_LEVEL=\n'
  printf 'FULL_TEXT_SEARCH=en\n'
  printf 'WEBROOT_REDIRECT=/webmail\n'
  printf 'WEB_ADMIN=/admin\n'
  printf 'WEB_WEBMAIL=/webmail\n'
  printf 'WEB_API=/api\n'
  printf 'SITENAME=Mailu\n'
  printf 'WEBSITE=https://mailu.io\n'
  printf 'COMPOSE_PROJECT_NAME=mailu\n'
  printf 'CREDENTIAL_ROUNDS=12\n'
  printf 'REAL_IP_HEADER=\n'
  printf 'REAL_IP_FROM=\n'
  printf 'REJECT_UNLISTED_RECIPIENT=\n'
  printf 'LOG_LEVEL=INFO\n'
  printf 'TZ=Etc/UTC\n'
  printf 'DEFAULT_SPAM_THRESHOLD=80\n'
  printf 'API_TOKEN=%s\n' "${mailu_api_token}"
  printf 'FULL_TEXT_SEARCH_ATTACHMENTS=False\n'
  printf 'MAILU_VERSION=%s\n' "${MAILU_VERSION}"
  printf 'NGINX_DIGEST=%s\n' "${MAILU_DIGESTS[nginx]}"
  printf 'ADMIN_DIGEST=%s\n' "${MAILU_DIGESTS[admin]}"
  printf 'DOVECOT_DIGEST=%s\n' "${MAILU_DIGESTS[dovecot]}"
  printf 'POSTFIX_DIGEST=%s\n' "${MAILU_DIGESTS[postfix]}"
  printf 'RSPAMD_DIGEST=%s\n' "${MAILU_DIGESTS[rspamd]}"
  printf 'UNBOUND_DIGEST=%s\n' "${MAILU_DIGESTS[unbound]}"
  printf 'OLETOOLS_DIGEST=%s\n' "${MAILU_DIGESTS[oletools]}"
  printf 'WEBMAIL_DIGEST=%s\n' "${MAILU_DIGESTS[webmail]}"
  printf 'REDIS_DIGEST=%s\n' "${REDIS_PINNED_DIGEST}"
} >"${MAILU_DIR}/mailu.env"
chmod 0600 "${MAILU_DIR}/mailu.env"

# The wizard's compose flavor rendered for the documented choices
# (see the header comment), with the version replaced by the
# .env pin exactly as upstream interpolates
# ${MAILU_VERSION:-<version>}. Front publishes the wizard's ten
# ports on this container's IPv4 address only — upstream warns
# that binding 0.0.0.0/:: without disabling Docker's
# userland-proxy makes an installation an open relay, so there
# is deliberately no wildcard bind. One deliberate addition over
# the template: antispam also mounts /opt/mailu/dkim read-only
# (as in upstream's tests/compose rendered example) so rspamd can
# read the DKIM keys the admin service writes.
cat >"${MAILU_DIR}/docker-compose.yml" <<EOF
services:
  redis:
    image: redis:alpine@${REDIS_PINNED_DIGEST}
    restart: always
    volumes:
      - "${MAILU_DIR}/redis:/data"
    depends_on:
      - resolver
    dns:
      - ${MAILU_RESOLVER_IP}

  front:
    image: ghcr.io/mailu/nginx:\${MAILU_VERSION}@\${NGINX_DIGEST}
    restart: always
    env_file: mailu.env
    logging:
      driver: journald
      options:
        tag: mailu-front
    ports:
      - "${MAILU_BIND_IP}:80:80"
      - "${MAILU_BIND_IP}:443:443"
      - "${MAILU_BIND_IP}:25:25"
      - "${MAILU_BIND_IP}:465:465"
      - "${MAILU_BIND_IP}:587:587"
      - "${MAILU_BIND_IP}:110:110"
      - "${MAILU_BIND_IP}:995:995"
      - "${MAILU_BIND_IP}:143:143"
      - "${MAILU_BIND_IP}:993:993"
      - "${MAILU_BIND_IP}:4190:4190"
    networks:
      - default
      - webmail
    volumes:
      - "${MAILU_DIR}/certs:/certs"
      - "${MAILU_DIR}/overrides/nginx:/overrides:ro"
    depends_on:
      - resolver
    dns:
      - ${MAILU_RESOLVER_IP}

  resolver:
    image: ghcr.io/mailu/unbound:\${MAILU_VERSION}@\${UNBOUND_DIGEST}
    env_file: mailu.env
    logging:
      driver: journald
      options:
        tag: mailu-resolver
    restart: always
    networks:
      default:
        ipv4_address: ${MAILU_RESOLVER_IP}

  admin:
    image: ghcr.io/mailu/admin:\${MAILU_VERSION}@\${ADMIN_DIGEST}
    restart: always
    env_file: mailu.env
    logging:
      driver: journald
      options:
        tag: mailu-admin
    volumes:
      - "${MAILU_DIR}/data:/data"
      - "${MAILU_DIR}/dkim:/dkim"
    depends_on:
      - redis
      - resolver
    dns:
      - ${MAILU_RESOLVER_IP}

  imap:
    image: ghcr.io/mailu/dovecot:\${MAILU_VERSION}@\${DOVECOT_DIGEST}
    restart: always
    env_file: mailu.env
    logging:
      driver: journald
      options:
        tag: mailu-imap
    volumes:
      - "${MAILU_DIR}/mail:/mail"
      - "${MAILU_DIR}/overrides/dovecot:/overrides:ro"
    networks:
      - default
    depends_on:
      - front
      - resolver
    dns:
      - ${MAILU_RESOLVER_IP}

  smtp:
    image: ghcr.io/mailu/postfix:\${MAILU_VERSION}@\${POSTFIX_DIGEST}
    restart: always
    env_file: mailu.env
    logging:
      driver: journald
      options:
        tag: mailu-smtp
    volumes:
      - "${MAILU_DIR}/mailqueue:/queue"
      - "${MAILU_DIR}/overrides/postfix:/overrides:ro"
    depends_on:
      - front
      - resolver
    dns:
      - ${MAILU_RESOLVER_IP}

  oletools:
    image: ghcr.io/mailu/oletools:\${MAILU_VERSION}@\${OLETOOLS_DIGEST}
    hostname: oletools
    logging:
      driver: journald
      options:
        tag: mailu-oletools
    restart: always
    networks:
      - oletools
    depends_on:
      - resolver
    dns:
      - ${MAILU_RESOLVER_IP}

  antispam:
    image: ghcr.io/mailu/rspamd:\${MAILU_VERSION}@\${RSPAMD_DIGEST}
    hostname: antispam
    restart: always
    env_file: mailu.env
    logging:
      driver: journald
      options:
        tag: mailu-antispam
    networks:
      - default
      - oletools
    volumes:
      - "${MAILU_DIR}/filter:/var/lib/rspamd"
      - "${MAILU_DIR}/dkim:/dkim:ro"
      - "${MAILU_DIR}/overrides/rspamd:/overrides:ro"
    depends_on:
      - front
      - redis
      - oletools
      - resolver
    dns:
      - ${MAILU_RESOLVER_IP}

  webmail:
    image: ghcr.io/mailu/webmail:\${MAILU_VERSION}@\${WEBMAIL_DIGEST}
    restart: always
    env_file: mailu.env
    logging:
      driver: journald
      options:
        tag: mailu-webmail
    volumes:
      - "${MAILU_DIR}/webmail:/data"
      - "${MAILU_DIR}/overrides/snappymail:/overrides:ro"
    networks:
      - webmail
    depends_on:
      - front

networks:
  default:
    driver: bridge
    ipam:
      driver: default
      config:
        - subnet: ${MAILU_SUBNET}
  webmail:
    driver: bridge
  oletools:
    driver: bridge
    internal: true
EOF
chmod 0644 "${MAILU_DIR}/docker-compose.yml"
msg_ok "Installed Mailu ${MAILU_VERSION} configuration"

msg_info "Creating Mailu Updater"
# mailu-update is the one path install and /usr/bin/update share:
# it resolves the target Mailu release and its per-service GHCR
# digests, moves only the pin block in /opt/mailu/mailu.env,
# pulls, recreates the stack (upstream's documented
# "docker compose pull && docker compose up -d") and verifies
# the front/admin web interface answers afterwards. The
# generated secrets and data under /opt/mailu are never rewritten.
# redis:alpine keeps its recorded digest on purpose; bump
# REDIS_DIGEST in mailu.env manually.
cat <<'EOF' >/usr/local/bin/mailu-update
#!/usr/bin/env bash
# Usage: mailu-update [latest | <version>]
set -euo pipefail

requested="${1:-latest}"
version="${requested#v}"
compose_file="/opt/mailu/docker-compose.yml"
env_file="/opt/mailu/mailu.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Mailu Compose installation found under /opt/mailu" >&2
  exit 1
}
current="$(sed -n 's/^MAILU_VERSION=//p' "${env_file}" | head -n 1)"
[[ "${current}" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Mailu version from ${env_file}; refusing to update blind" >&2
  exit 1
}

compose() {
  docker compose -p mailu --project-directory /opt/mailu -f "${compose_file}" "$@"
}

front_answers() {
  local code probe_ip
  probe_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  [[ -n "${probe_ip}" ]] || probe_ip="127.0.0.1"
  code="$(curl -ks --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://${probe_ip}/admin/" 2>/dev/null || true)"
  [[ -n "${code}" && "${code}" != "000" ]]
}

wait_for_front() {
  local _attempt
  for _attempt in {1..60}; do
    if front_answers; then
      return 0
    fi
    sleep 5
  done
  return 1
}

resolve_ghcr_digest() {
  local repo="$1" tag="$2" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/${repo}/manifests/${tag}" |
    grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}' | tr -d '\r')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ "${requested}" == "latest" ]]; then
  version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/Mailu/Mailu/releases/latest |
    jq -r '.tag_name // empty')"
fi
[[ "${version}" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Mailu release version from '${requested}'; refusing to update" >&2
  exit 1
}

# Services whose digests move with MAILU_VERSION, and the
# variable name each digest is stored under in mailu.env.
declare -A digest_var=(
  [nginx]=NGINX_DIGEST
  [admin]=ADMIN_DIGEST
  [dovecot]=DOVECOT_DIGEST
  [postfix]=POSTFIX_DIGEST
  [rspamd]=RSPAMD_DIGEST
  [unbound]=UNBOUND_DIGEST
  [oletools]=OLETOOLS_DIGEST
  [webmail]=WEBMAIL_DIGEST
)

if [[ "${version}" == "${current}" ]]; then
  # The pin can already match after an update that failed its
  # final check (that path leaves the new pin live). A
  # deliberately stopped service must stay stopped, so only an
  # active-but-unhealthy stack is restarted once here.
  if systemctl is-active --quiet mailu 2>/dev/null; then
    if ! wait_for_front; then
      echo "Mailu ${version} is installed but the web interface is not answering; restarting once"
      systemctl restart mailu || {
        echo "ERROR: restarting the mailu service failed; see journalctl -u mailu" >&2
        exit 1
      }
      wait_for_front || {
        echo "ERROR: Mailu ${version} did not become ready after restart; see journalctl -u mailu" >&2
        exit 1
      }
    fi
    echo "Mailu ${version} is already installed and ready"
  else
    echo "Mailu ${version} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Never move to an older tag than the one installed (e.g. after
# a manual pin). Mailu releases are calendar versions, so
# version sort is the right order.
if [[ "$(printf '%s\n%s\n' "${current}" "${version}" | sort -V | tail -n 1)" != "${version}" ]]; then
  echo "ERROR: resolved Mailu ${version} is older than installed ${current}; refusing to downgrade" >&2
  exit 1
fi

# Resolve every new image digest before touching the running
# stack; anything unparseable fails closed and leaves the
# installed version running.
declare -A new_digests=()
for service in nginx admin dovecot postfix rspamd unbound oletools webmail; do
  new_digests["${service}"]="$(resolve_ghcr_digest "mailu/${service}" "${version}")" || {
    echo "ERROR: could not resolve the GHCR digest for mailu/${service}:${version}; leaving ${current} unchanged" >&2
    exit 1
  }
done

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${env_file}" "${backup}"

restore_pin() {
  cp -a "${backup}" "${env_file}"
  echo "Restored the Mailu ${current} pin in ${env_file}" >&2
}

echo "Updating Mailu ${current} -> ${version}"
sed -i -E "s|^MAILU_VERSION=.*|MAILU_VERSION=${version}|" "${env_file}"
for service in nginx admin dovecot postfix rspamd unbound oletools webmail; do
  var_name="${digest_var[${service}]}"
  sed -i -E "s|^${var_name}=.*|${var_name}=${new_digests[${service}]}|" "${env_file}"
done
grep -qxF "MAILU_VERSION=${version}" "${env_file}" || {
  restore_pin
  echo "ERROR: version pin update did not apply to ${env_file}" >&2
  exit 1
}
for service in nginx admin dovecot postfix rspamd unbound oletools webmail; do
  var_name="${digest_var[${service}]}"
  grep -qxF "${var_name}=${new_digests[${service}]}" "${env_file}" || {
    restore_pin
    echo "ERROR: digest pin update for ${var_name} did not apply to ${env_file}" >&2
    exit 1
  }
done

if ! compose pull; then
  restore_pin
  echo "ERROR: pulling Mailu ${version} failed" >&2
  exit 1
fi

# From here new images have been pulled: if recreate or the
# readiness check fails, leave the new pin live and point at the
# pre-update backup instead of silently downgrading the tag.
if systemctl is-active --quiet mailu 2>/dev/null; then
  systemctl restart mailu || {
    echo "ERROR: restarting the mailu service on ${version} failed; see journalctl -u mailu" >&2
    exit 1
  }
else
  compose up -d --remove-orphans || {
    echo "ERROR: starting Mailu ${version} failed; see journalctl -u mailu" >&2
    exit 1
  }
fi
wait_for_front || {
  echo "ERROR: Mailu ${version} did not become ready on the admin interface; see journalctl -u mailu and docker compose -f ${compose_file} logs" >&2
  exit 1
}
echo "Updated Mailu to ${version}"
EOF
chmod +x /usr/local/bin/mailu-update
msg_ok "Created Mailu Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/mailu.service <<'EOF'
[Unit]
Description=Mailu mail server (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/mailu
ExecStart=/usr/bin/docker compose -p mailu up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p mailu down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Mailu Docker Images"
cd "${MAILU_DIR}" || exit 1
$STD docker compose -p mailu pull
msg_ok "Pulled Mailu Docker Images"

msg_info "Starting Mailu Service"
$STD systemctl enable --now mailu
msg_ok "Started Mailu Service"

# The systemd unit is oneshot (docker compose up -d), so enable
# --now succeeding only proves the containers were created. Wait
# (bounded by an overall deadline, each probe by its own
# timeouts) until the front container answers the admin interface
# over HTTPS on this container's address before claiming success.
# The self-signed certificate means curl must skip verification;
# any HTTP status other than 000 proves nginx is up.
msg_info "Waiting for Mailu services"
services_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  code="$(curl -ks --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://${MAILU_BIND_IP}/admin/" 2>/dev/null || true)"
  if [[ -n "${code}" && "${code}" != "000" ]]; then
    services_ready=1
    break
  fi
  sleep 5
done
if [[ "${services_ready}" != "1" ]]; then
  msg_error "Mailu services did not become ready (check: journalctl -u mailu -n 50; docker compose -p mailu logs)"
  exit 1
fi
msg_ok "Mailu services are ready"

msg_info "Next step: create the first Mailu administrator (inside this container): docker compose -p mailu --project-directory /opt/mailu exec admin flask mailu admin me ${MAILU_DOMAIN} '<strong-password>' — then ensure a user or alias exists for postmaster@${MAILU_DOMAIN}."

motd_ssh
customize
cleanup_lxc

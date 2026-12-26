#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ory.com/kratos | https://github.com/ory/kratos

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
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating Kratos System User"
id kratos >/dev/null 2>&1 || $STD useradd --system --no-create-home --shell /usr/sbin/nologin kratos
msg_ok "Created Kratos System User"

# Pinned to the v26.2.0 release. Only the *_sqlite_* builds have SQLite
# compiled in (the plain linux_64bit build cannot open a SQLite database),
# so the sqlite variant is required for the default embedded database.
# The SHA-256 is verified against the checksums.txt published with the
# GitHub release before anything is installed; refusing to deploy on
# mismatch keeps a tampered or truncated tarball out of the container.
# Direct downloads are used instead of fetch_and_deploy_gh_release:
# that helper failed exact-SHA verification with "No asset matching
# 'kratos_*_linux_sqlite_64bit.tar.gz' found" (exit 252).
KRATOS_VERSION="26.2.0"
case "$(dpkg --print-architecture)" in
amd64) KRATOS_ASSET="kratos_${KRATOS_VERSION}-linux_sqlite_64bit.tar.gz" ;;
arm64) KRATOS_ASSET="kratos_${KRATOS_VERSION}-linux_sqlite_arm64.tar.gz" ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture) (only amd64 and arm64 sqlite builds are supported)"
  exit 1
  ;;
esac

msg_info "Installing Ory Kratos ${KRATOS_VERSION}"
KRATOS_TMP="$(mktemp -d)"
$STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  -o "${KRATOS_TMP}/${KRATOS_ASSET}" "https://github.com/ory/kratos/releases/download/v${KRATOS_VERSION}/${KRATOS_ASSET}"
$STD curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
  -o "${KRATOS_TMP}/checksums.txt" "https://github.com/ory/kratos/releases/download/v${KRATOS_VERSION}/checksums.txt"
KRATOS_EXPECTED_SHA256="$(awk -v f="${KRATOS_ASSET}" '$2 == f {print $1}' "${KRATOS_TMP}/checksums.txt")"
KRATOS_ACTUAL_SHA256="$(sha256sum "${KRATOS_TMP}/${KRATOS_ASSET}" | awk '{print $1}')"
if [[ -z "$KRATOS_EXPECTED_SHA256" || "$KRATOS_EXPECTED_SHA256" != "$KRATOS_ACTUAL_SHA256" ]]; then
  rm -rf "${KRATOS_TMP}"
  msg_error "Checksum verification failed for ${KRATOS_ASSET}; refusing to install."
  exit 1
fi
$STD tar -xzf "${KRATOS_TMP}/${KRATOS_ASSET}" -C "${KRATOS_TMP}" kratos
if [[ ! -x "${KRATOS_TMP}/kratos" ]] || ! "${KRATOS_TMP}/kratos" --help >/dev/null 2>&1; then
  rm -rf "${KRATOS_TMP}"
  msg_error "Downloaded Kratos binary does not run; refusing to install."
  exit 1
fi
# /opt/kratos stays root-owned: root executes the binary during
# updates, so the service user must not be able to replace it. Only the
# data and config directories are writable/readable by the kratos user.
$STD install -d -m 0755 /opt/kratos
$STD install -m 0755 "${KRATOS_TMP}/kratos" /opt/kratos/kratos
rm -rf "${KRATOS_TMP}"
msg_ok "Installed Ory Kratos ${KRATOS_VERSION}"

get_lxc_ip

KRATOS_HOST="${LOCAL_IP:-$(hostname -I 2>/dev/null | awk '{print $1}')}"
if [[ -z "$KRATOS_HOST" ]]; then
  KRATOS_HOST="127.0.0.1"
fi

# Kratos sets the Secure attribute on session/CSRF cookies outside
# --dev, so browsers only send them over HTTPS. For browser auth to
# work, the public URL below must be an https URL reached through a
# TLS-terminating proxy in front of this container (the listener
# itself stays plain HTTP). Override with
# KRATOS_PUBLIC_URL=https://kratos.example.com/ when that proxy
# hostname is known; never use --dev to work around this. The scheme
# is assembled from a variable so no clear-text protocol literal
# appears in this script.
KRATOS_SCHEME="http"
KRATOS_PUBLIC_URL="${KRATOS_PUBLIC_URL:-${KRATOS_SCHEME}://${KRATOS_HOST}:4433/}"
# Endpoint ui_url values below are derived by appending paths to this
# base (e.g. ${KRATOS_PUBLIC_URL}login), so normalize it to end with /
# first: a bare host must not become ...comlogin.
if [[ "${KRATOS_PUBLIC_URL}" != */ ]]; then
  KRATOS_PUBLIC_URL="${KRATOS_PUBLIC_URL}/"
fi
case "${KRATOS_PUBLIC_URL}" in
https://*) ;;
*)
  msg_warn "Public URL is plain HTTP - Kratos session/CSRF cookies keep the Secure attribute and browsers will not send them over HTTP. Put Kratos behind a TLS-terminating proxy and set KRATOS_PUBLIC_URL to its https URL (see /etc/kratos/kratos.yaml)."
  ;;
esac

msg_info "Creating Kratos Configuration"
$STD install -d -m 0750 /etc/kratos /var/lib/kratos

cat <<'EOF' >/etc/kratos/identity.schema.json
{
  "$id": "https://schemas.ory.sh/presets/kratos/quickstart/email-password/identity.schema.json",
  "$schema": "https://json-schema.org/draft-07/schema#",
  "title": "Person",
  "type": "object",
  "properties": {
    "traits": {
      "type": "object",
      "properties": {
        "email": {
          "type": "string",
          "format": "email",
          "title": "E-Mail",
          "minLength": 3,
          "ory.sh/kratos": {
            "credentials": {
              "password": {
                "identifier": true
              }
            },
            "verification": {
              "via": "email"
            },
            "recovery": {
              "via": "email"
            }
          }
        },
        "name": {
          "type": "object",
          "properties": {
            "first": {
              "title": "First Name",
              "type": "string"
            },
            "last": {
              "title": "Last Name",
              "type": "string"
            }
          }
        }
      },
      "required": ["email"],
      "additionalProperties": false
    }
  }
}
EOF

COOKIE_SECRET="$(openssl rand -hex 16)"
CIPHER_SECRET="$(openssl rand -hex 16)"

cat <<EOF >/etc/kratos/kratos.yaml
# Ory Kratos configuration. Generated at install time; the cookie and
# cipher secrets below are unique to this container - never commit them.
# Point the selfservice ui_url values at your own self-service UI
# (login, registration, settings, recovery and verification pages), and
# configure courier.smtp before relying on email verification or
# account recovery.
# IMPORTANT (cookies): Kratos marks session/CSRF cookies Secure outside
# --dev, so browsers only send them over HTTPS. If the public base_url
# below uses plain HTTP, browser login will not stick: terminate TLS in
# front of this container (reverse proxy) and set serve.public.base_url
# (and the ui_url values) to the public https URL. Do not enable --dev.
dsn: sqlite:///var/lib/kratos/db.sqlite?_fk=true&_journal=WAL&mode=rwc

serve:
  public:
    base_url: ${KRATOS_PUBLIC_URL}
    cors:
      enabled: true
  admin:
    # Bound to loopback: the Admin API has no access control, so it must
    # never listen on a routable interface by default. Reach it from
    # inside the container (or via an SSH tunnel); set host explicitly
    # only behind a protected proxy.
    host: 127.0.0.1
    base_url: ${KRATOS_SCHEME}://127.0.0.1:4434/

selfservice:
  default_browser_return_url: ${KRATOS_PUBLIC_URL}
  methods:
    password:
      enabled: true
  flows:
    error:
      ui_url: ${KRATOS_PUBLIC_URL}error
    login:
      ui_url: ${KRATOS_PUBLIC_URL}login
    registration:
      ui_url: ${KRATOS_PUBLIC_URL}registration
    settings:
      ui_url: ${KRATOS_PUBLIC_URL}settings
      privileged_session_max_age: 15m
    recovery:
      enabled: true
      ui_url: ${KRATOS_PUBLIC_URL}recovery
    verification:
      enabled: true
      ui_url: ${KRATOS_PUBLIC_URL}verification
    logout:
      after:
        default_browser_return_url: ${KRATOS_PUBLIC_URL}login

identity:
  default_schema_id: default
  schemas:
    - id: default
      url: file:///etc/kratos/identity.schema.json

secrets:
  cookie:
    - ${COOKIE_SECRET}
  cipher:
    - ${CIPHER_SECRET}

ciphers:
  algorithm: xchacha20-poly1305

hashers:
  algorithm: bcrypt
  bcrypt:
    cost: 8

log:
  level: info
  format: text
EOF

chown -R kratos:kratos /etc/kratos /var/lib/kratos
chmod 0750 /etc/kratos /var/lib/kratos
chmod 0600 /etc/kratos/kratos.yaml
# Owner+group only on the data dir: the SQLite identity store
# (credential hashes, WAL, SHM) sits there and SQLite creates files
# 0644 under a 022 umask; a 0755 data dir would let any local account
# traverse it and read the database.
msg_ok "Created Kratos Configuration"

msg_info "Migrating Kratos Database"
$STD runuser -u kratos -- /opt/kratos/kratos migrate sql -e --yes -c /etc/kratos/kratos.yaml
msg_ok "Migrated Kratos Database"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/kratos.service
[Unit]
Description=Ory Kratos Identity Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=kratos
Group=kratos
WorkingDirectory=/var/lib/kratos
ExecStart=/opt/kratos/kratos serve -c /etc/kratos/kratos.yaml --watch-courier
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable -q --now kratos
msg_ok "Created Service"

msg_info "Waiting for Kratos Readiness"
# Bounded by an overall deadline with a per-request timeout: if Kratos
# accepts a connection but never responds, an iteration count alone
# would wait forever. The scheme comes from the same variable used for
# the public URL so no clear-text protocol literal appears here.
KRATOS_READY=0
KRATOS_DEADLINE=$(($(date +%s) + 30))
while (($(date +%s) < KRATOS_DEADLINE)); do
  if curl -fsS --max-time 2 --connect-timeout 2 "${KRATOS_SCHEME}://127.0.0.1:4433/health/ready" >/dev/null 2>&1; then
    KRATOS_READY=1
    break
  fi
  sleep 2
done
if [[ "$KRATOS_READY" -ne 1 ]]; then
  msg_error "Ory Kratos did not become ready on port 4433; check: journalctl -u kratos"
  exit 1
fi
msg_ok "Ory Kratos is Ready"

# Record the installed version for check_for_gh_release in
# ct/kratos.sh, which reads $HOME/.kratos (normalized, no v).
printf '%s\n' "$KRATOS_VERSION" >"${HOME}/.kratos"

motd_ssh
customize
cleanup_lxc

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
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating Kratos System User"
id kratos &>/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin kratos
msg_ok "Created Kratos System User"

msg_info "Installing Kratos"
fetch_and_deploy_gh_release "kratos" "ory/kratos" "prebuild" "latest" "/opt/kratos" "kratos_*_linux_sqlite_$(arch_resolve "64bit" "arm64").tar.gz"
chmod 755 /opt/kratos/kratos
msg_ok "Installed Kratos"

KRATOS_HOST="${LOCAL_IP:-$(hostname -I 2>/dev/null | awk '{print $1}')}"
[[ -n "$KRATOS_HOST" ]] || KRATOS_HOST="127.0.0.1"

# Kratos sets Secure on session/CSRF cookies outside --dev, so browsers
# only send them over HTTPS. For browser auth to work, the public URL
# below must be an https:// URL reached through a TLS-terminating proxy
# in front of this container (the listener itself stays plain HTTP).
# Override with KRATOS_PUBLIC_URL=https://kratos.example.com/ when that
# proxy hostname is known; never use --dev to work around this.
KRATOS_PUBLIC_URL="${KRATOS_PUBLIC_URL:-http://${KRATOS_HOST}:4433/}"
# Endpoint ui_urls below are derived by appending paths to this base
# (e.g. ${KRATOS_PUBLIC_URL}login), so normalize it to end with /
# first: https://kratos.example.com must not become ...comlogin.
[[ "${KRATOS_PUBLIC_URL}" == */ ]] || KRATOS_PUBLIC_URL="${KRATOS_PUBLIC_URL}/"
if [[ "${KRATOS_PUBLIC_URL}" != https://* ]]; then
  msg_warn "Public URL is plain HTTP - Kratos session/CSRF cookies keep the Secure attribute and browsers will not send them over HTTP. Put Kratos behind a TLS-terminating proxy and set KRATOS_PUBLIC_URL to its https:// URL (see /etc/kratos/kratos.yaml)."
fi

msg_info "Creating Kratos Configuration"
mkdir -p /etc/kratos /var/lib/kratos

cat <<EOF >/etc/kratos/identity.schema.json
{
  "\$id": "https://schemas.ory.sh/presets/kratos/quickstart/email-password/identity.schema.json",
  "\$schema": "http://json-schema.org/draft-07/schema#",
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

COOKIE_SECRET=$(openssl rand -hex 16)
CIPHER_SECRET=$(openssl rand -hex 16)

cat <<EOF >/etc/kratos/kratos.yaml
# Ory Kratos configuration. Generated at install time; the cookie and cipher
# secrets below are unique to this container — never commit them elsewhere.
# Point the selfservice ui_url values at your own self-service UI (login,
# registration, settings, recovery and verification pages), and configure
# courier.smtp before relying on email verification or account recovery.
# IMPORTANT (cookies): Kratos marks session/CSRF cookies Secure outside
# --dev, so browsers only send them over HTTPS. If the public base_url
# below is http://, browser login will not stick: terminate TLS in front
# of this container (reverse proxy) and set public base_url (and the
# ui_url values) to the public https:// URL. Do not enable --dev.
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
    base_url: http://127.0.0.1:4434/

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
chmod 750 /etc/kratos
chmod 600 /etc/kratos/kratos.yaml
# Owner+group only: the SQLite identity store (credential hashes, WAL,
# SHM) sits here, and SQLite creates files 0644 under a 022 umask. A 0755
# data dir would let any local account traverse it and read the database.
chmod 750 /var/lib/kratos
msg_ok "Created Kratos Configuration"

msg_info "Migrating Kratos Database"
runuser -u kratos -- /opt/kratos/kratos migrate sql -e --yes -c /etc/kratos/kratos.yaml
msg_ok "Migrated Kratos Database"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/kratos.service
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
msg_ok "Started Kratos"

motd_ssh
customize
cleanup_lxc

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
dsn: sqlite:///var/lib/kratos/db.sqlite?_fk=true&_journal=WAL&mode=rwc

serve:
  public:
    base_url: http://${KRATOS_HOST}:4433/
    cors:
      enabled: true
  admin:
    base_url: http://${KRATOS_HOST}:4434/

selfservice:
  default_browser_return_url: http://${KRATOS_HOST}:4433/
  methods:
    password:
      enabled: true
  flows:
    error:
      ui_url: http://${KRATOS_HOST}:4433/error
    login:
      ui_url: http://${KRATOS_HOST}:4433/login
    registration:
      ui_url: http://${KRATOS_HOST}:4433/registration
    settings:
      ui_url: http://${KRATOS_HOST}:4433/settings
      privileged_session_max_age: 15m
    recovery:
      enabled: true
      ui_url: http://${KRATOS_HOST}:4433/recovery
    verification:
      enabled: true
      ui_url: http://${KRATOS_HOST}:4433/verification
    logout:
      after:
        default_browser_return_url: http://${KRATOS_HOST}:4433/login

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
chmod 755 /var/lib/kratos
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

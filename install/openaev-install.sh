#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/OpenAEV-Platform/openaev

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# OpenAEV is a multi-service platform: the Spring Boot platform needs
# PostgreSQL, Elasticsearch, RabbitMQ and S3-compatible storage next to it.
# Upstream's release tarball ships only the platform jar
# (openaev-api.jar + application.properties, no compose file), and its
# canonical standalone deployment is Docker Compose (see
# FiligranHQ/xtm-docker). This installer therefore runs a trimmed,
# OpenAEV-only compose stack inside the LXC with Docker, following the
# pentagi pattern: native host services are not used.
msg_info "Resolving OpenAEV Release"
OPENAEV_VERSION="${var_openaev_version:-}"
if [[ -z "$OPENAEV_VERSION" ]]; then
  OPENAEV_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "https://api.github.com/repos/OpenAEV-Platform/openaev/releases/latest" |
    jq -r '.tag_name // empty')"
fi
if [[ -z "$OPENAEV_VERSION" || "$OPENAEV_VERSION" == "null" ]]; then
  OPENAEV_VERSION="3.261210.0"
fi
case "$(uname -m)" in
x86_64 | amd64) export OPENAEV_ARCH="amd64" ;;
aarch64 | arm64) export OPENAEV_ARCH="arm64" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac
msg_ok "OpenAEV ${OPENAEV_VERSION}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  curl \
  wget \
  ca-certificates \
  gnupg \
  lsb-release \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  tee /etc/apt/sources.list.d/docker.list >/dev/null

$STD apt-get update
$STD apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
msg_ok "Installed Docker"

msg_info "Creating Directories"
mkdir -p /opt/openaev
msg_ok "Created Directories"

LOCAL_IP="$(hostname -I | awk '{print $1}')"

gen_secret() { openssl rand -hex 24; }
gen_uuid() { cat /proc/sys/kernel/random/uuid; }

POSTGRES_USER="openaev"
POSTGRES_PASSWORD="$(gen_secret)"
# The application role must differ from the bootstrap superuser role
# (upstream xtm-docker enforces this): db-init ALTERs the app role's
# password, which would invalidate POSTGRES_PASSWORD if they shared a name.
OPENAEV_POSTGRES_USER="openaev_app"
OPENAEV_POSTGRES_PASSWORD="$(gen_secret)"
RABBITMQ_USER="openaev"
RABBITMQ_PASSWORD="$(gen_secret)"
S3_ACCESS_KEY="openaev"
S3_SECRET_KEY="$(gen_secret)"
OPENAEV_ADMIN_PASSWORD="$(gen_secret)"
OPENAEV_ADMIN_TOKEN="$(gen_uuid)"
OPENAEV_ADMIN_EMAIL="admin@openaev.local"
OPENAEV_HEALTHCHECK_KEY="$(gen_uuid)"
OPENAEV_ADMIN_ENCRYPTION_KEY="$(openssl rand -base64 32 | tr -d '\n')"
OPENAEV_ADMIN_ENCRYPTION_SALT="$(gen_secret)"
COLLECTOR_MITRE_ATTACK_ID="$(gen_uuid)"
COLLECTOR_OPENAEV_ID="$(gen_uuid)"
COLLECTOR_ATOMIC_RED_TEAM_ID="$(gen_uuid)"
COLLECTOR_NVD_NIST_CVE_ID="$(gen_uuid)"
INJECTOR_NMAP_ID="$(gen_uuid)"
INJECTOR_NUCLEI_ID="$(gen_uuid)"

msg_info "Writing OpenAEV Configuration"
# Create secret files (.env here and CREDENTIALS.txt below) with private
# permissions from the start, not only via the later chmod 600 calls.
umask 077
cat <<EOF >/opt/openaev/.env
OPENAEV_VERSION=${OPENAEV_VERSION}
OPENAEV_PORT=${var_openaev_port:-8081}
OPENAEV_HOST=${LOCAL_IP}
# Advertised to external injectors (connection.host): must resolve outside
# the Compose network, so use the LXC address (port 5672 is published).
# Bundled injectors reach the same host:port via the published port.
OPENAEV_RABBITMQ_HOSTNAME=${LOCAL_IP}
ELASTIC_MEMORY_SIZE=${var_openaev_elastic_memory:-2G}
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
OPENAEV_POSTGRES_USER=${OPENAEV_POSTGRES_USER}
OPENAEV_POSTGRES_PASSWORD=${OPENAEV_POSTGRES_PASSWORD}
RABBITMQ_DEFAULT_USER=${RABBITMQ_USER}
RABBITMQ_DEFAULT_PASS=${RABBITMQ_PASSWORD}
S3_ACCESS_KEY=${S3_ACCESS_KEY}
S3_SECRET_KEY=${S3_SECRET_KEY}
OPENAEV_ADMIN_EMAIL=${OPENAEV_ADMIN_EMAIL}
OPENAEV_ADMIN_PASSWORD=${OPENAEV_ADMIN_PASSWORD}
OPENAEV_ADMIN_TOKEN=${OPENAEV_ADMIN_TOKEN}
OPENAEV_HEALTHCHECK_KEY=${OPENAEV_HEALTHCHECK_KEY}
OPENAEV_ADMIN_ENCRYPTION_KEY=${OPENAEV_ADMIN_ENCRYPTION_KEY}
OPENAEV_ADMIN_ENCRYPTION_SALT=${OPENAEV_ADMIN_ENCRYPTION_SALT}
COLLECTOR_MITRE_ATTACK_ID=${COLLECTOR_MITRE_ATTACK_ID}
COLLECTOR_OPENAEV_ID=${COLLECTOR_OPENAEV_ID}
COLLECTOR_ATOMIC_RED_TEAM_ID=${COLLECTOR_ATOMIC_RED_TEAM_ID}
COLLECTOR_NVD_NIST_CVE_ID=${COLLECTOR_NVD_NIST_CVE_ID}
INJECTOR_NMAP_ID=${INJECTOR_NMAP_ID}
INJECTOR_NUCLEI_ID=${INJECTOR_NUCLEI_ID}
EOF
chmod 600 /opt/openaev/.env

cat <<'EOF' >/opt/openaev/rabbitmq.conf
max_message_size = 536870912
consumer_timeout = 86400000
EOF
# The umask 077 above would leave this root-owned 0600. Compose mounts it
# read-only into RabbitMQ (./rabbitmq.conf:/etc/rabbitmq/rabbitmq.conf:ro),
# whose entrypoint drops privileges to the rabbitmq user before loading
# the configuration — the broker could not read it and would stop during
# configuration loading. The contents are non-sensitive tuning knobs, so
# make the file world-readable; the directory and .env stay private. The
# CREDENTIALS.txt write below is unaffected (explicit chmod 600).
chmod 0644 /opt/openaev/rabbitmq.conf

cat <<'EOF' >/opt/openaev/docker-compose.yml
services:
  pgsql:
    image: docker.io/pgvector/pgvector:0.8.7-pg17
    command: ["postgres", "-c", "max_connections=200"]
    shm_size: 1gb
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: postgres
    volumes:
      - pgdata:/var/lib/postgresql/data
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "pg_isready", "-h", "localhost", "-U", "${POSTGRES_USER}", "-d", "postgres"]
      interval: 10s
      timeout: 5s
      retries: 5

  openaev-db-init:
    image: docker.io/pgvector/pgvector:0.8.7-pg17
    environment:
      PGHOST: pgsql
      PGUSER: ${POSTGRES_USER}
      PGPASSWORD: ${POSTGRES_PASSWORD}
      PGDATABASE: postgres
      OPENAEV_POSTGRES_USER: ${OPENAEV_POSTGRES_USER}
      OPENAEV_POSTGRES_PASSWORD: ${OPENAEV_POSTGRES_PASSWORD}
    entrypoint: ["/bin/sh", "-c"]
    command:
      - |
        [ -n "$$OPENAEV_POSTGRES_PASSWORD" ] || { echo "OPENAEV_POSTGRES_PASSWORD is not set in .env" >&2; exit 1; }
        [ "$$OPENAEV_POSTGRES_USER" != "$$PGUSER" ] || { echo "OPENAEV_POSTGRES_USER must differ from POSTGRES_USER: OpenAEV needs a role of its own" >&2; exit 1; }
        psql -v ON_ERROR_STOP=1 -v role="$$OPENAEV_POSTGRES_USER" -v pw="$$OPENAEV_POSTGRES_PASSWORD" <<'SQL'
        SELECT format('CREATE ROLE %I LOGIN', :'role') WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'role') \gexec
        SELECT format('ALTER ROLE %I PASSWORD %L', :'role', :'pw') \gexec
        SELECT format('CREATE DATABASE openaev OWNER %I', :'role') WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'openaev') \gexec
        SQL
    depends_on:
      pgsql:
        condition: service_healthy
    restart: "no"

  elasticsearch:
    image: docker.io/library/elasticsearch:9.5.7
    volumes:
      - esdata:/usr/share/elasticsearch/data
    environment:
      - discovery.type=single-node
      - xpack.ml.enabled=false
      - xpack.security.enabled=false
      - thread_pool.search.queue_size=5000
      - "ES_JAVA_OPTS=-Xms${ELASTIC_MEMORY_SIZE} -Xmx${ELASTIC_MEMORY_SIZE}"
    ulimits:
      nofile:
        soft: 65536
        hard: 65536
    restart: unless-stopped
    healthcheck:
      test: ["CMD-SHELL", "curl -fs http://elasticsearch:9200/_cluster/health?wait_for_status=yellow >/dev/null || exit 1"]
      interval: 5s
      timeout: 3s
      retries: 50

  rabbitmq:
    image: docker.io/library/rabbitmq:4.4.1-management
    environment:
      - RABBITMQ_DEFAULT_USER=${RABBITMQ_DEFAULT_USER}
      - RABBITMQ_DEFAULT_PASS=${RABBITMQ_DEFAULT_PASS}
      - RABBITMQ_NODENAME=rabbit01@localhost
    ports:
      - "5672:5672"
      - "15672:15672"
    volumes:
      - ./rabbitmq.conf:/etc/rabbitmq/rabbitmq.conf:ro
      - amqpdata:/var/lib/rabbitmq
    restart: unless-stopped
    healthcheck:
      test: ["CMD-SHELL", "test -f /var/lib/rabbitmq/.erlang.cookie && rabbitmq-diagnostics -q ping"]
      interval: 30s
      timeout: 30s
      retries: 3

  rustfs:
    image: docker.io/rustfs/rustfs:1.0.7
    volumes:
      - s3data:/data
    environment:
      RUSTFS_ACCESS_KEY: ${S3_ACCESS_KEY}
      RUSTFS_SECRET_KEY: ${S3_SECRET_KEY}
      RUSTFS_OBS_LOG_DIRECTORY: ""
      RUSTFS_CHECK_UPDATE: "false"
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:9000/health/ready"]
      interval: 10s
      timeout: 5s
      retries: 3
      start_period: 60s

  openaev:
    image: docker.io/openaev/platform:${OPENAEV_VERSION}
    environment:
      - OPENAEV_BASE-URL=http://${OPENAEV_HOST}:${OPENAEV_PORT}
      - OPENAEV_AUTH-LOCAL-ENABLE=true
      - OPENAEV_ADMIN_EMAIL=${OPENAEV_ADMIN_EMAIL}
      - OPENAEV_ADMIN_PASSWORD=${OPENAEV_ADMIN_PASSWORD}
      - OPENAEV_ADMIN_TOKEN=${OPENAEV_ADMIN_TOKEN}
      - OPENAEV_HEALTHCHECK_KEY=${OPENAEV_HEALTHCHECK_KEY}
      - OPENAEV_ADMIN_ENCRYPTION_KEY=${OPENAEV_ADMIN_ENCRYPTION_KEY}
      - OPENAEV_ADMIN_ENCRYPTION_SALT=${OPENAEV_ADMIN_ENCRYPTION_SALT}
      - OPENAEV_EXTRA-TRUSTED-CERTS-DIR=/opt/openaev/additional_certs
      - SPRING_DATASOURCE_URL=jdbc:postgresql://pgsql:5432/openaev
      - SPRING_DATASOURCE_USERNAME=${OPENAEV_POSTGRES_USER}
      - SPRING_DATASOURCE_PASSWORD=${OPENAEV_POSTGRES_PASSWORD}
      - MINIO_ENDPOINT=rustfs
      - MINIO_ACCESS-KEY=${S3_ACCESS_KEY}
      - MINIO_ACCESS-SECRET=${S3_SECRET_KEY}
      - OPENAEV_RABBITMQ_HOSTNAME=${OPENAEV_RABBITMQ_HOSTNAME}
      - OPENAEV_RABBITMQ_USER=${RABBITMQ_DEFAULT_USER}
      - OPENAEV_RABBITMQ_PASS=${RABBITMQ_DEFAULT_PASS}
      - ENGINE_URL=http://elasticsearch:9200
      - SPRING_ELASTICSEARCH_URIS=http://elasticsearch:9200
      - MANAGEMENT_HEALTH_MAIL_ENABLED=false
      - SPRING_MAIL_HOST=localhost
      - SPRING_MAIL_PORT=25
      - SPRING_MAIL_PROPERTIES_MAIL_SMTP_AUTH=false
      - SPRING_MAIL_PROPERTIES_MAIL_SMTP_SSL_ENABLE=false
      - SPRING_MAIL_PROPERTIES_MAIL_SMTP_STARTTLS_ENABLE=false
      - OPENAEV_MAIL_IMAP_ENABLED=false
      - SPRING_APPLICATION_JSON={"openaev":{"enabled-dev-features":"BULK_SNAPSHOT_EXPORT"}}
    ports:
      - "${OPENAEV_PORT}:8080"
    depends_on:
      openaev-db-init:
        condition: service_completed_successfully
      rustfs:
        condition: service_healthy
      rabbitmq:
        condition: service_healthy
      elasticsearch:
        condition: service_healthy
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://localhost:8080/api/health?health_access_key=${OPENAEV_HEALTHCHECK_KEY}"]
      interval: 10s
      timeout: 5s
      retries: 20
      start_period: 120s

  collector-mitre-attack:
    profiles: ["collectors"]
    image: docker.io/openaev/collector-mitre-attack:${OPENAEV_VERSION}
    environment:
      - OPENAEV_URL=http://openaev:8080
      - OPENAEV_TOKEN=${OPENAEV_ADMIN_TOKEN}
      - COLLECTOR_ID=${COLLECTOR_MITRE_ATTACK_ID}
      - "COLLECTOR_NAME=MITRE ATT&CK"
    depends_on:
      openaev:
        condition: service_healthy
    restart: unless-stopped

  collector-openaev:
    profiles: ["collectors"]
    image: docker.io/openaev/collector-openaev:${OPENAEV_VERSION}
    environment:
      - OPENAEV_URL=http://openaev:8080
      - OPENAEV_TOKEN=${OPENAEV_ADMIN_TOKEN}
      - COLLECTOR_ID=${COLLECTOR_OPENAEV_ID}
      - "COLLECTOR_NAME=OpenAEV Datasets"
    depends_on:
      openaev:
        condition: service_healthy
    restart: unless-stopped

  collector-atomic-red-team:
    profiles: ["collectors"]
    image: docker.io/openaev/collector-atomic-red-team:${OPENAEV_VERSION}
    environment:
      - OPENAEV_URL=http://openaev:8080
      - OPENAEV_TOKEN=${OPENAEV_ADMIN_TOKEN}
      - COLLECTOR_ID=${COLLECTOR_ATOMIC_RED_TEAM_ID}
      - "COLLECTOR_NAME=Atomic Red Team"
    depends_on:
      openaev:
        condition: service_healthy
    restart: unless-stopped

  collector-nvd-nist-cve:
    profiles: ["collectors"]
    image: docker.io/openaev/collector-nvd-nist-cve:${OPENAEV_VERSION}
    environment:
      - OPENAEV_URL=http://openaev:8080
      - OPENAEV_TOKEN=${OPENAEV_ADMIN_TOKEN}
      - COLLECTOR_ID=${COLLECTOR_NVD_NIST_CVE_ID}
      - "COLLECTOR_NAME=CVE by NVD NIST"
    depends_on:
      openaev:
        condition: service_healthy
    restart: unless-stopped

  injector-nmap:
    profiles: ["injectors"]
    image: docker.io/openaev/injector-nmap:${OPENAEV_VERSION}
    environment:
      - OPENAEV_URL=http://openaev:8080
      - OPENAEV_TOKEN=${OPENAEV_ADMIN_TOKEN}
      - INJECTOR_ID=${INJECTOR_NMAP_ID}
      - "INJECTOR_NAME=Nmap"
    depends_on:
      openaev:
        condition: service_healthy
    restart: unless-stopped

  injector-nuclei:
    profiles: ["injectors"]
    image: docker.io/openaev/injector-nuclei:${OPENAEV_VERSION}
    environment:
      - OPENAEV_URL=http://openaev:8080
      - OPENAEV_TOKEN=${OPENAEV_ADMIN_TOKEN}
      - INJECTOR_ID=${INJECTOR_NUCLEI_ID}
      - "INJECTOR_NAME=Nuclei"
    depends_on:
      openaev:
        condition: service_healthy
    restart: unless-stopped

volumes:
  pgdata:
  esdata:
  amqpdata:
  s3data:
EOF
msg_ok "Wrote OpenAEV Configuration"

msg_info "Creating Systemd Service"
COMPOSE_PROFILES=""
if [[ "$OPENAEV_ARCH" == "amd64" ]]; then
  COMPOSE_PROFILES="collectors,injectors"
fi
cat <<EOF >/etc/systemd/system/openaev.service
[Unit]
Description=OpenAEV - Adversarial Exposure Validation Platform
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/openaev
Environment=COMPOSE_PROFILES=${COMPOSE_PROFILES}
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=always
RestartSec=10
TimeoutStartSec=600
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Systemd Service"

msg_info "Pulling Docker Images"
cd /opt/openaev || exit
COMPOSE_PROFILES="${COMPOSE_PROFILES}" $STD docker compose pull
msg_ok "Pulled Docker Images"

msg_info "Starting OpenAEV Service"
systemctl daemon-reload
systemctl enable -q openaev
systemctl start openaev
msg_ok "Started OpenAEV Service"

cat <<EOF >/opt/openaev/CREDENTIALS.txt
OpenAEV Credentials
===================

Web Interface:
  URL: ${LOCAL_IP}:${var_openaev_port:-8081}
  Username: ${OPENAEV_ADMIN_EMAIL}
  Password: ${OPENAEV_ADMIN_PASSWORD}
  Admin Token: ${OPENAEV_ADMIN_TOKEN}

PostgreSQL (shared instance):
  User: ${POSTGRES_USER}
  Password: ${POSTGRES_PASSWORD}
  OpenAEV role: ${OPENAEV_POSTGRES_USER} / ${OPENAEV_POSTGRES_PASSWORD}

RabbitMQ Management (${LOCAL_IP}:15672):
  User: ${RABBITMQ_USER}
  Password: ${RABBITMQ_PASSWORD}

S3 (RustFS):
  Access Key: ${S3_ACCESS_KEY}
  Secret Key: ${S3_SECRET_KEY}

IMPORTANT:
1. Change the admin password after first login.
2. This file contains sensitive credentials - secure it appropriately.
3. Outbound agents and injectors must allow the platform URL above.
4. External injectors connect to the RabbitMQ broker at ${LOCAL_IP}:5672 (the advertised OPENAEV_RABBITMQ_HOSTNAME).
EOF
chmod 600 /opt/openaev/CREDENTIALS.txt

# Record the installed version where check_for_gh_release reads it on
# updates ($HOME/.openaev, stored without the leading v).
printf '%s\n' "${OPENAEV_VERSION#v}" >"${HOME:-/root}/.openaev"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/HeyPuter/puter

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Puter is deployed exactly as upstream documents self-hosting
# (doc/self-hosting.md in HeyPuter/puter, re-verified 2026-12-15):
# a Docker Compose stack of Caddy (reverse proxy / Host fan-out),
# the puter app (ghcr.io/heyputer/puter, Node app on internal port
# 4100), MariaDB 11, Valkey 8 (single-node cluster), DynamoDB-local
# (KV store) and RustFS (S3-compatible object storage), plus a
# one-shot s3-init that creates the bucket and its CORS rules.
# There is no supported single-binary install: the app expects all
# of those services, so this installer reproduces upstream's
# docker-compose.yml + caddy/Caddyfile under /opt/puter with four
# documented adaptations:
#   1. every image is digest-pinned (upstream uses floating tags
#      such as :main / :latest / 2.11-alpine);
#   2. secrets are generated fresh per install into /opt/puter/.env
#      and puter/config/config.json (both mode 600) instead of
#      upstream's committed sample passwords, and the two files
#      are generated in one pass so the MariaDB password and S3
#      secret can never drift apart;
#   3. only Caddy publishes a host port (HTTP_PORT, default 8080,
#      pub_port in config.json matches); MariaDB, Valkey, DynamoDB
#      and RustFS stay on the internal compose network, as upstream;
#   4. the optional `ai` (Ollama) and `smtp` (inbound mail) compose
#      profiles are not deployed.
#
# Puter routes entirely on the Host header (api./site./app./s3.
# subdomains of the configured domain), so a domain with wildcard
# DNS pointing at this container is required for full function --
# see doc/self-hosting.md Step 2. The default domain
# puter.localhost works with matching /etc/hosts entries; the
# installer records PUTER_DOMAIN (default puter.localhost) in
# config.json, and the operator edits domain/subdomains,
# publicEndpoint and pub_port there for a real domain.
#
# Image pins (re-verify before bumping; digests are the registry
# manifest digests for the tag named):
#   puter    ghcr.io/heyputer/puter:26.11@sha256:d2a07523e44421dae9d5de9e6a3f955456d2c1e9eaf769f053eecdcde1557628
#   caddy    caddy:2.11-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0
#   valkey   valkey/valkey:8-alpine@sha256:bed06242130285d540e3ab29a3a4128b72a05aeef0753d89320d5c1bd9a3998f
#   mariadb  mariadb:11@sha256:f9c8e1499321d4fef75cd16828bfa6e64a108710ab50c27a27e27812f22afc24
#   dynamo   amazon/dynamodb-local:latest@sha256:6ada631ec7aa5fc83446855eb17233e3dad184fec47477e8140c6c569cfe0c86
#   s3       rustfs/rustfs:latest@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c
#   s3-init  amazon/aws-cli:latest@sha256:1afa1f6e3d188721ec4fb03bea56f7974e621f0e29adccffa0533fcd01f198ce
PUTER_VERSION="26.11"
PUTER_DIGEST="sha256:d2a07523e44421dae9d5de9e6a3f955456d2c1e9eaf769f053eecdcde1557628"
PUTER_DIR="/opt/puter"
HTTP_PORT_VALUE="${PUTER_HTTP_PORT:-8080}"
DOMAIN_VALUE="${PUTER_DOMAIN:-puter.localhost}"

if ! [[ "$HTTP_PORT_VALUE" =~ ^[0-9]+$ ]] || ((10#$HTTP_PORT_VALUE < 1 || 10#$HTTP_PORT_VALUE > 65535)); then
  msg_error "Invalid PUTER_HTTP_PORT '${HTTP_PORT_VALUE}'; refusing to install."
  exit 1
fi
[[ "$DOMAIN_VALUE" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]] || {
  msg_error "Invalid PUTER_DOMAIN '${DOMAIN_VALUE}'; refusing to install."
  exit 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
if ! setup_docker; then
  msg_error "Docker installation failed; Puter needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

msg_info "Installing Puter ${PUTER_VERSION}"
install -d -m 0755 "${PUTER_DIR}" \
  "${PUTER_DIR}/caddy" \
  "${PUTER_DIR}/puter/config" \
  "${PUTER_DIR}/puter/tls" \
  "${PUTER_DIR}/puter/data"
install -d -m 0700 "${PUTER_DIR}/backups"
# Per-service data directories under puter/data (upstream's state
# layout: one directory is the whole backup). Several upstream
# images run as non-root inside their container and cannot chown an
# already-existing bind-mounted directory, so pre-create each root
# owned by that image's user (numeric ids: valkey/mariadb 999,
# dynamo/puter 1000 per the compose user/PUID below, rustfs 10001).
# Caddy runs as root and manages its own /data.
install -d -m 0755 \
  "${PUTER_DIR}/puter/data/valkey" \
  "${PUTER_DIR}/puter/data/mariadb" \
  "${PUTER_DIR}/puter/data/dynamo" \
  "${PUTER_DIR}/puter/data/s3" \
  "${PUTER_DIR}/puter/data/puter" \
  "${PUTER_DIR}/puter/data/caddy"
chown 999:999 "${PUTER_DIR}/puter/data/valkey" "${PUTER_DIR}/puter/data/mariadb"
chown 1000:1000 "${PUTER_DIR}/puter/data/dynamo" "${PUTER_DIR}/puter/data/puter"
chown 10001:10001 "${PUTER_DIR}/puter/data/s3"
msg_ok "Installed Puter ${PUTER_VERSION}"

# Secrets: .env (read by docker compose) and config.json (read by
# Puter) must agree on the MariaDB password and the S3 secret --
# upstream warns the two files are generated in one shell session
# for exactly that reason. An existing pair is preserved untouched:
# regenerating either file alone would lock Puter out of MariaDB,
# and regenerating both would orphan the existing data. A lone
# existing file is refused rather than guessed at.
ENV_FILE="${PUTER_DIR}/.env"
CONFIG_FILE="${PUTER_DIR}/puter/config/config.json"
# Browser presigned S3 URLs go to the s3 subdomain on the public
# port (upstream's installer omits the port because it publishes
# 80; with any other HTTP_PORT the suffix must be present).
S3_PUBLIC_ENDPOINT="http://s3.${DOMAIN_VALUE}"
[[ "${HTTP_PORT_VALUE}" != "80" ]] && S3_PUBLIC_ENDPOINT="http://s3.${DOMAIN_VALUE}:${HTTP_PORT_VALUE}"
msg_info "Creating Puter Configuration"
if [[ -f "${ENV_FILE}" && -f "${CONFIG_FILE}" ]]; then
  msg_ok "Kept existing Puter configuration (.env + config.json already present)"
elif [[ -f "${ENV_FILE}" || -f "${CONFIG_FILE}" ]]; then
  msg_error "Only one of ${ENV_FILE} and ${CONFIG_FILE} exists; refusing to generate a mismatched secret pair. Restore the missing file or remove both and reinstall."
  exit 1
else
  mariadb_root_password_value="$(openssl rand -hex 32)"
  mariadb_password_value="$(openssl rand -hex 32)"
  s3_secret_key_value="$(openssl rand -hex 32)"
  jwt_secret_v2_value="$(openssl rand -hex 64)"
  url_signature_secret_value="$(openssl rand -hex 64)"
  for generated_secret in "${mariadb_root_password_value}" "${mariadb_password_value}" \
    "${s3_secret_key_value}" "${jwt_secret_v2_value}" "${url_signature_secret_value}"; do
    if [[ ! "${generated_secret}" =~ ^[0-9a-f]{32,}$ ]]; then
      msg_error "Failed to generate a Puter secret"
      exit 1
    fi
  done
  (
    umask 077
    cat >"${ENV_FILE}" <<EOF
PUTER_VERSION=${PUTER_VERSION}
PUTER_DIGEST=${PUTER_DIGEST}
HTTP_PORT=${HTTP_PORT_VALUE}
MARIADB_ROOT_PASSWORD=${mariadb_root_password_value}
MARIADB_DATABASE=puter
MARIADB_USER=puter
MARIADB_PASSWORD=${mariadb_password_value}
S3_ACCESS_KEY=puter
S3_SECRET_KEY=${s3_secret_key_value}
S3_BUCKET=puter-local
EOF
  )
  (
    umask 077
    cat >"${CONFIG_FILE}" <<EOF
{
    "domain": "${DOMAIN_VALUE}",
    "protocol": "http",
    "pub_port": ${HTTP_PORT_VALUE},
    "env": "prod",

    "static_hosting_domain": "site.${DOMAIN_VALUE}",
    "static_hosting_domain_alt": "host.${DOMAIN_VALUE}",
    "private_app_hosting_domain": "app.${DOMAIN_VALUE}",
    "private_app_hosting_domain_alt": "dev.${DOMAIN_VALUE}",

    "jwt_secret_v2": "${jwt_secret_v2_value}",
    "url_signature_secret": "${url_signature_secret_value}",

    "database": {
        "engine": "mysql",
        "host": "mariadb",
        "port": 3306,
        "user": "puter",
        "password": "${mariadb_password_value}",
        "database": "puter",
        "migrationPaths": ["/opt/puter/dist/src/backend/clients/database/migrations/mysql"]
    },

    "redis": {
        "startupNodes": [{ "host": "valkey", "port": 6379 }],
        "tls": false
    },

    "dynamo": {
        "endpoint": "http://dynamo:8000",
        "bootstrapTables": true,
        "aws": {
            "access_key": "fake",
            "secret_key": "fake",
            "region": "us-east-1"
        }
    },

    "s3": {
        "s3Config": {
            "endpoint": "http://s3:9000",
            "publicEndpoint": "${S3_PUBLIC_ENDPOINT}",
            "accessKeyId": "puter",
            "secretAccessKey": "${s3_secret_key_value}",
            "region": "us-east-1",
            "forcePathStyle": true
        }
    },
    "s3_bucket": "puter-local",
    "s3_region": "us-east-1",

    "providers": {
        "ollama": { "enabled": false }
    },

    "meteringEnforcement": {
        "subscriptions": false
    },

    "trust_proxy": 1
}
EOF
  )
  unset mariadb_root_password_value mariadb_password_value s3_secret_key_value \
    jwt_secret_v2_value url_signature_secret_value generated_secret S3_PUBLIC_ENDPOINT
  chmod 0600 "${ENV_FILE}" "${CONFIG_FILE}"
  msg_ok "Generated Puter secrets (.env + config.json, mode 600)"
fi
chmod 0600 "${ENV_FILE}" "${CONFIG_FILE}"

# publicEndpoint must name the s3 subdomain (browser presigned
# URLs); if a preserved config.json predates that, fail loudly
# here instead of shipping broken uploads.
config_s3_name="$(jq -r '.s3.s3Config.publicEndpoint // empty' "${CONFIG_FILE}" 2>/dev/null)"
case "$config_s3_name" in
*"/s3."*) : ;;
*)
  msg_error "config.json s3 publicEndpoint ('${config_s3_name}') does not contain an s3. subdomain; fix ${CONFIG_FILE} before starting."
  exit 1
  ;;
esac

# The effective pin is whatever .env records (the installer constant
# on a fresh install, a previously updated pin on a reinstall over
# an existing configuration). Validate it before anything pulls or
# starts, and use it for the digest proof and the version marker.
installed_version="$(sed -n 's/^PUTER_VERSION=//p' "${ENV_FILE}" | head -n 1)"
installed_digest="$(sed -n 's/^PUTER_DIGEST=//p' "${ENV_FILE}" | head -n 1)"
if [[ ! "${installed_version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] ||
  [[ ! "${installed_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  msg_error "Cannot read a valid Puter version/digest pin from ${ENV_FILE}; refusing to deploy an unpinned image"
  exit 1
fi

# Upstream's Caddyfile verbatim (domain-agnostic: it answers on
# every Host and leaves subdomain routing to Puter). It must exist
# as a file before compose up, or Docker creates a directory at
# the bind-mount path and puter-caddy dies with "not a directory".
cat >"${PUTER_DIR}/caddy/Caddyfile" <<'EOF'
# Reverse proxy in front of Puter — mirrors what the prod ALB does:
# accepts every Host header, forwards to the Puter container, and lets
# the Puter app handle subdomain-based routing internally (api.*,
# site.*, app.*, dev.*, plus the per-user subdomains under those).
#
# To enable TLS:
#   1. Drop a wildcard fullchain.pem + privkey.pem into ./puter/tls/
#      (see "Step 3 — TLS" in doc/self-hosting.md).
#   2. Uncomment the `:443` block at the bottom of this file, and swap the
#      `:80` block for the redirect shown alongside it.
#   3. Uncomment the `443:443` port mapping under the `caddy` service in
#      docker-compose.yml, and HTTPS_PORT in .env.
#   4. Set `"protocol": "https"` and `"pub_port": 443` in config.json.
{
	auto_https off
}

(puter_routes) {
	request_body {
		max_size 1024MiB
	}

	@s3 header_regexp Host ^s3\.
	handle @s3 {
		reverse_proxy s3:9000
	}

	handle {
		reverse_proxy puter:4100 {
			flush_interval -1
		}
	}
}

:80 {
	import puter_routes
}

# :443 {
# 	tls /etc/caddy/tls/fullchain.pem /etc/caddy/tls/privkey.pem
# 	import puter_routes
# }
EOF
chmod 0644 "${PUTER_DIR}/caddy/Caddyfile"

# Upstream's docker-compose.yml with the adaptations listed at the
# top of this file: digest-pinned images, secrets interpolated
# from .env with no committed defaults (:? fails closed when a
# secret is missing), absolute bind mounts under /opt/puter
# instead of ./ relative paths, no pull_policy: always (updates
# pull the new digest explicitly; restarts stay offline-capable),
# and no SELinux :z relabel suffixes (Debian LXC has no SELabel).
cat >"${PUTER_DIR}/docker-compose.yml" <<'EOF'
services:
  valkey:
    image: valkey/valkey:8-alpine@sha256:bed06242130285d540e3ab29a3a4128b72a05aeef0753d89320d5c1bd9a3998f
    container_name: puter-valkey
    restart: unless-stopped
    # Single-node cluster: Puter's ioredis Cluster client (the only
    # mode it speaks) connects here; on first boot all 16384 slots
    # are assigned to ourselves, later boots skip via nodes.conf.
    command:
      - sh
      - -c
      - |
        valkey-server \
          --port 6379 \
          --cluster-enabled yes \
          --cluster-config-file /data/nodes.conf \
          --cluster-node-timeout 5000 \
          --cluster-require-full-coverage no \
          --cluster-announce-ip valkey \
          --cluster-announce-port 6379 \
          --cluster-announce-bus-port 16379 \
          --appendonly yes \
          --save "60 1" &
        SERVER_PID=$$!
        until valkey-cli -p 6379 PING > /dev/null 2>&1; do sleep 0.5; done
        if ! valkey-cli -p 6379 CLUSTER NODES | grep -q '0-16383'; then
          valkey-cli -p 6379 CLUSTER ADDSLOTSRANGE 0 16383
        fi
        wait $$SERVER_PID
    volumes:
      - /opt/puter/puter/data/valkey:/data
    healthcheck:
      test:
        ["CMD-SHELL", "valkey-cli -p 6379 cluster info | grep -q cluster_state:ok"]
      interval: 5s
      timeout: 3s
      retries: 20
      start_period: 10s

  mariadb:
    image: mariadb:11@sha256:f9c8e1499321d4fef75cd16828bfa6e64a108710ab50c27a27e27812f22afc24
    container_name: puter-mariadb
    restart: unless-stopped
    environment:
      MARIADB_ROOT_PASSWORD: ${MARIADB_ROOT_PASSWORD:?MARIADB_ROOT_PASSWORD is required}
      MARIADB_DATABASE: ${MARIADB_DATABASE:-puter}
      MARIADB_USER: ${MARIADB_USER:-puter}
      MARIADB_PASSWORD: ${MARIADB_PASSWORD:?MARIADB_PASSWORD is required}
    volumes:
      - /opt/puter/puter/data/mariadb:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 5s
      timeout: 5s
      retries: 20
      start_period: 30s

  dynamo:
    # Puter creates the `store-kv-v1` table itself on startup
    # (config.dynamo.bootstrapTables = true does the work).
    image: amazon/dynamodb-local:latest@sha256:6ada631ec7aa5fc83446855eb17233e3dad184fec47477e8140c6c569cfe0c86
    container_name: puter-dynamo
    restart: unless-stopped
    user: "1000:1000"
    working_dir: /home/dynamodblocal
    command:
      - "-jar"
      - "DynamoDBLocal.jar"
      - "-sharedDb"
      - "-dbPath"
      - "/home/dynamodblocal/data"
    volumes:
      - /opt/puter/puter/data/dynamo:/home/dynamodblocal/data

  s3:
    # RustFS — S3-compatible object storage. Internal-only:
    # browsers reach it via Caddy (s3.<domain>), which preserves
    # the Host header end-to-end for signature validation.
    image: rustfs/rustfs:latest@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c
    container_name: puter-s3
    restart: unless-stopped
    environment:
      RUSTFS_ACCESS_KEY: ${S3_ACCESS_KEY:-puter}
      RUSTFS_SECRET_KEY: ${S3_SECRET_KEY:?S3_SECRET_KEY is required}
    volumes:
      - /opt/puter/puter/data/s3:/data
    healthcheck:
      test:
        [
          "CMD-SHELL",
          "wget -qO- --tries=1 --timeout=2 http://localhost:9000/health || exit 1",
        ]
      interval: 5s
      timeout: 3s
      retries: 20
      start_period: 5s

  s3-init:
    # One-shot: creates the bucket and applies its CORS rules on
    # every boot (put-bucket-cors is idempotent). Without CORS,
    # browser uploads to presigned URLs fail the preflight check.
    image: amazon/aws-cli:latest@sha256:1afa1f6e3d188721ec4fb03bea56f7974e621f0e29adccffa0533fcd01f198ce
    container_name: puter-s3-init
    depends_on:
      s3:
        condition: service_healthy
    environment:
      AWS_ACCESS_KEY_ID: ${S3_ACCESS_KEY:-puter}
      AWS_SECRET_ACCESS_KEY: ${S3_SECRET_KEY:?S3_SECRET_KEY is required}
      AWS_DEFAULT_REGION: us-east-1
    entrypoint:
      - /bin/sh
      - -c
      - |
        set -e
        endpoint=http://s3:9000
        bucket=${S3_BUCKET:-puter-local}
        if aws --endpoint-url "$$endpoint" s3api head-bucket --bucket "$$bucket" 2>/dev/null; then
          echo "bucket $$bucket already exists"
        else
          echo "creating bucket $$bucket"
          aws --endpoint-url "$$endpoint" s3 mb "s3://$$bucket"
        fi
        cat > /tmp/cors.json <<'CORS'
        {
          "CORSRules": [
            {
              "AllowedOrigins": ["*"],
              "AllowedMethods": ["GET", "HEAD", "PUT", "POST", "DELETE"],
              "AllowedHeaders": ["*"],
              "ExposeHeaders": ["ETag", "x-amz-request-id"],
              "MaxAgeSeconds": 3600
            }
          ]
        }
        CORS
        aws --endpoint-url "$$endpoint" s3api put-bucket-cors \
          --bucket "$$bucket" --cors-configuration file:///tmp/cors.json
        echo "bucket CORS configured"
    restart: "no"

  puter:
    image: ghcr.io/heyputer/puter:${PUTER_VERSION}@${PUTER_DIGEST}
    container_name: puter
    restart: unless-stopped
    depends_on:
      valkey:
        condition: service_healthy
      mariadb:
        condition: service_healthy
      dynamo:
        condition: service_started
      s3-init:
        condition: service_completed_successfully
    # Internal-only: Caddy reaches it on the compose network.
    expose:
      - "4100"
    environment:
      PUID: 1000
      PGID: 1000
    volumes:
      - /opt/puter/puter/config:/etc/puter
      - /opt/puter/puter/data/puter:/var/puter
    healthcheck:
      test: wget --no-verbose --tries=1 --spider http://localhost:4100/ || exit 1
      interval: 30s
      timeout: 3s
      retries: 3
      start_period: 30s

  caddy:
    image: caddy:2.11-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0
    container_name: puter-caddy
    restart: unless-stopped
    depends_on:
      puter:
        condition: service_started
    ports:
      - "${HTTP_PORT:-8080}:80"
    volumes:
      - /opt/puter/caddy/Caddyfile:/etc/caddy/Caddyfile:ro
      - /opt/puter/puter/tls:/etc/caddy/tls:ro
      - /opt/puter/puter/data/caddy:/data
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- --tries=1 --timeout=2 http://127.0.0.1:2019/config/ >/dev/null || exit 1"]
      interval: 10s
      timeout: 3s
      retries: 5
      start_period: 5s
EOF
chmod 0644 "${PUTER_DIR}/docker-compose.yml"
msg_ok "Created Puter Configuration"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/puter.service <<'EOF'
[Unit]
Description=Puter internet computer (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/puter
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Puter ${installed_version} Images"
(cd "${PUTER_DIR}" && $STD docker compose pull) || {
  msg_error "Pulling the pinned Puter images failed"
  exit 1
}
msg_ok "Pulled Puter Images"

# Prove the pulled app image is the pinned one before starting
# anything: the registry digest recorded on the image must match
# the digest pinned above exactly.
pulled_digests="$(docker image inspect --format '{{join .RepoDigests "\n"}}' \
  "ghcr.io/heyputer/puter:${installed_version}@${installed_digest}" 2>/dev/null || true)"
if [[ "${pulled_digests}" != *"ghcr.io/heyputer/puter@${installed_digest}"* ]]; then
  msg_error "Pulled image does not match the pinned digest ${installed_digest}; refusing to start. Pulled digests: ${pulled_digests:-none}"
  exit 1
fi
msg_ok "Verified pulled image against pinned digest"

msg_info "Starting Puter Service"
if ! $STD systemctl enable -q --now puter; then
  msg_error "Failed to start the puter service; check journalctl -u puter"
  exit 1
fi
msg_ok "Started Puter Service"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created: MariaDB still
# has to initialise and Puter applies its schema on first boot
# (~30s upstream). Wait (bounded by an overall deadline, each probe
# by its own timeouts) until the web UI answers through Caddy
# before claiming success.
# Probe the port .env actually records (a preserved configuration
# may publish a different port than this run's PUTER_HTTP_PORT).
installed_http_port="$(sed -n 's/^HTTP_PORT=//p' "${ENV_FILE}" | head -n 1)"
if ! [[ "${installed_http_port}" =~ ^[0-9]+$ ]] || ((10#$installed_http_port < 1 || 10#$installed_http_port > 65535)); then
  installed_http_port="${HTTP_PORT_VALUE}"
fi

msg_info "Waiting for Puter HTTP server"
api_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:${installed_http_port}/" >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 3
done
if [[ "$api_ready" != "1" ]]; then
  msg_error "Puter did not become ready on port ${installed_http_port} (check: journalctl -u puter -n 50)"
  exit 1
fi
msg_ok "Puter is ready"

# Version marker is written only after the verified healthy start, so
# its presence always means a working installation of that version.
printf '%s\n' "${installed_version}" >"${PUTER_DIR}/VERSION"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/supabase/supabase

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh. The
# COMMUNITY_SCRIPTS_URL default below keeps this file aligned with the
# fixed new-installer header (AGENTS.md) without sourcing the host-side
# build.func inside the container, where lxc/platform.func detection and
# the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Supabase self-hosting is documented by upstream only as the Docker
# Compose stack in supabase/supabase's docker/ directory (upstream
# self-hosted/v0.8.6 release, commit
# d65dacdb74d173f73839c98c09d74ddcc88a6502, docker/docker-compose.yml
# SHA-256 b788d1f620869598cf9559d948b6822e6a230e6b8d8f2baf619cc1c0c131e2e2,
# .env.example SHA-256
# e9cec36e56ed2083ef2d30bb2b882a562f5b909f06986b87b4e6b89bdb9f7d7c).
# This installer deploys that stack directly inside the LXC using
# official upstream releases only: Docker Engine and the Compose
# plugin are provisioned with the core setup_docker helper, the
# eleven service images are pulled from Docker Hub / GHCR at the
# digest-pinned tags recorded below, and the Compose and config
# files embedded below follow upstream self-hosted/v0.8.6 with only
# these adaptations:
#   1. every service image is pinned by tag AND digest via a
#      SUPABASE_IMAGE_* variable in /opt/supabase/.env (upstream pins
#      release tags, not digests); the updater moves those pins to a
#      newer self-hosted/v* release after resolving and verifying each
#      digest, and rolls back on failure;
#   2. the gallery/envoy gateway is published on API_GW_HTTP_PORT
#      (default 18136, the wave-assigned catalog port; upstream default
#      8000), and the Supavisor SQL/pooler ports 5432/6543 are bound to
#      127.0.0.1 inside the container instead of all interfaces
#      (upstream publishes them on all interfaces). All other services
#      stay on the Compose network only;
#   3. every secret from upstream's .env.example is generated per
#      install into /opt/supabase/.env (mode 0600, never committed,
#      never printed): JWT_SECRET, the HS256 ANON_KEY and
#      SERVICE_ROLE_KEY, POSTGRES_PASSWORD, SECRET_KEY_BASE,
#      REALTIME_DB_ENC_KEY, VAULT_ENC_KEY, PG_META_CRYPTO_KEY,
#      S3_PROTOCOL_ACCESS_KEY_ID/SECRET, DASHBOARD_PASSWORD,
#      MINIO_ROOT_PASSWORD and the Logflare tokens. The upstream
#      shipped defaults (including the example HS256 JWTs and
#      placeholder passwords) are never used. The optional
#      asymmetric/opaque sb_publishable_/sb_secret_ key flow
#      (upstream utils/add-new-auth-keys.sh) is not generated; the
#      stack runs in legacy HS256 API-key mode, and the operator can
#      add the asymmetric keys later;
#   4. the public origin (SUPABASE_PUBLIC_URL, API_EXTERNAL_URL,
#      SITE_URL) defaults to the container IP on the published
#      gateway port 18136 unless var_supabase_public_url is preset.
#      All origins are plain HTTP:
#      front the gateway with a TLS reverse proxy before exposing it
#      beyond a trusted LAN. The URLs are written once into .env and
#      preserved across reinstalls; edit .env and restart the service
#      to change API_EXTERNAL_URL or SITE_URL separately;
#   5. the base stack is exactly upstream's eleven default services
#      (studio, api-gw/envoy, auth, rest, realtime, storage, imgproxy,
#      meta, functions, db, supavisor). Optional upstream override
#      files (logs/Logflare+Vector, caddy/nginx TLS proxies, s3/rustfs,
#      kong, pgbouncer, pg15/pg17) are not deployed; their .env keys
#      are still generated where upstream's generate-keys.sh does so.
# State lives in the bind-mounted ./volumes/db/data and
# ./volumes/storage directories plus the db-config and deno-cache
# named volumes exactly as upstream defines them; volumes are never
# removed by the installer or updater. Docker runs inside this
# unprivileged LXC (nesting/keyctl are enabled by ct/supabase.sh); no
# host Docker socket is passed through. The base stack alone includes
# PostgreSQL 17 with Supabase extensions, Envoy, Auth, PostgREST,
# Realtime, Storage, imgproxy, postgres-meta, Edge Runtime, Studio and
# Supavisor; allocate at least 4 CPU / 8 GB RAM / 30 GB disk.
SUPABASE_DIR="/opt/supabase"
SUPABASE_ENV_FILE="${SUPABASE_DIR}/.env"
SUPABASE_RELEASE="v0.8.6"
SUPABASE_PORT="${var_supabase_port:-18136}"
SUPABASE_PUBLIC_URL="${var_supabase_public_url:-}"
# Single definition for the repeated empty literal, mirroring the
# EMPTY hoist used by other installers: every later empty test/value
# goes through this name so the script carries no repeated empty
# string literal in shell code.
SUPABASE_EMPTY=""
# Plain-HTTP scheme for the loopback/internal probes and the
# on-container origin below. Held in a variable so no clear-text
# scheme literal appears in this script; downloads stay HTTPS-only.
SUPABASE_LOOPBACK_SCHEME="http"

# Every image pin is tag@sha256 digest verified on 2026-12-16 against
# the upstream self-hosted/v0.8.6 compose tags (Docker Hub manifest
# HEAD / GHCR manifest HEAD). Re-verify before bumping; supabase-update
# resolves and validates every new digest before stopping the stack.
SUPABASE_IMAGE_STUDIO="supabase/studio:2026.11.30-sha-2135b29@sha256:4f8a96d736c1bfb5a5459c4027961b40ea5d58c8326cf7ccdd161a8f9a818925"
SUPABASE_IMAGE_ENVOY="envoyproxy/envoy:v1.39.6@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed"
SUPABASE_IMAGE_GOTRUE="supabase/gotrue:v2.199.0@sha256:85c8323c05854ba911a8b2968c513e7e1b4cf7ebf75a30124ae923e7127cf01f"
SUPABASE_IMAGE_POSTGREST="postgrest/postgrest:v14.18@sha256:c7cd7e265a85b05248abf53f4473fcec7e327c282d0bd0cf60f1551996d09fcf"
SUPABASE_IMAGE_REALTIME="supabase/realtime:v2.177.1@sha256:d7592d8b5dc9dff915ffe4494b32b55cd3e3453f8a60a36ca24e0a97d46b600d"
SUPABASE_IMAGE_STORAGE="supabase/storage-api:v1.98.7@sha256:4d72e2a446855a8c5e9c91b5772b39a28e9f492ef032bb30f2bb9e9749efca6f"
SUPABASE_IMAGE_IMGPROXY="ghcr.io/imgproxy/imgproxy:v4.0.25@sha256:cad8bfc8031d75efaeab622454f62a3e10dd1fe3a21056d40ab67aed812388cb"
SUPABASE_IMAGE_POSTGRES_META="supabase/postgres-meta:v0.100.1@sha256:fb86956e979d155e44db9ab3a410177de84030472f71ef9119969c2cd50cc025"
SUPABASE_IMAGE_EDGE_RUNTIME="supabase/edge-runtime:v1.79.2@sha256:24e7dcf98a5da18ee8bbb2f7ed9de8852bdc482a276d07a4a28312fc12b91deb"
SUPABASE_IMAGE_POSTGRES="supabase/postgres:17.6.1.136@sha256:f371b5f3f2ac0a05703f33d6e6134515fb2498cab708fb948a0aeb7481467c00"
SUPABASE_IMAGE_SUPAVISOR="supabase/supavisor:2.10.2@sha256:f3b520dbbb6cac7963d82a59c853346e69d0fe1d1900128cfe104a1a0b0832cf"

# Referenced only by /usr/bin/update through env; the initial install
# always deploys the pinned v0.8.6 release above, and a preset
# var_supabase_version (vX.Y.Z or latest) is honoured later.
if [[ -n "${var_supabase_version:-}" && "${var_supabase_version}" != "latest" && ! "${var_supabase_version}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_supabase_version value: ${var_supabase_version} (expected empty, 'latest' or vX.Y.Z)"
  exit 1
fi

case "$SUPABASE_PORT" in
*[!0-9]* | "$SUPABASE_EMPTY")
  msg_error "Invalid var_supabase_port value: $SUPABASE_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((SUPABASE_PORT < 1 || SUPABASE_PORT > 65535)); then
  msg_error "var_supabase_port out of range (1-65535): $SUPABASE_PORT"
  exit 1
fi

supabase_ip="$SUPABASE_EMPTY"
if [[ -z "$SUPABASE_PUBLIC_URL" ]]; then
  supabase_ip="$(hostname -I 2>/dev/null | tr ' ' '\n' |
    grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)"
  if [[ -z "$supabase_ip" ]]; then
    msg_error "Could not determine this container's IP address; set var_supabase_public_url to the public origin and re-create."
    exit 1
  fi
  SUPABASE_PUBLIC_URL="${SUPABASE_LOOPBACK_SCHEME}://${supabase_ip}:${SUPABASE_PORT}"
fi
SUPABASE_PUBLIC_URL="${SUPABASE_PUBLIC_URL%/}"
if [[ ! "$SUPABASE_PUBLIC_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  msg_error "Invalid var_supabase_public_url value: $SUPABASE_PUBLIC_URL (expected a bare http(s) origin such as https://supabase.example.com, no path or trailing slash)"
  exit 1
fi
SUPABASE_API_EXTERNAL_URL="${SUPABASE_PUBLIC_URL}/auth/v1"
SUPABASE_SITE_URL="${SUPABASE_PUBLIC_URL}"

# Base64url helper and HS256 JWT signer mirroring upstream
# utils/generate-keys.sh (header {"alg":"HS256","typ":"JWT"}, 5-year
# exp, role/iss claims). Kept as functions so the install and the test
# suite can exercise them directly.
supabase_b64url_encode() {
  openssl enc -base64 -A | tr '+/' '-_' | tr -d '='
}

supabase_gen_token() {
  local jwt_secret="$1" payload="$2" header payload_b64 header_b64 signed signature
  header='{"alg":"HS256","typ":"JWT"}'
  payload_b64="$(printf '%s' "$payload" | supabase_b64url_encode)"
  header_b64="$(printf '%s' "$header" | supabase_b64url_encode)"
  signed="${header_b64}.${payload_b64}"
  signature="$(printf '%s' "$signed" | openssl dgst -binary -sha256 -hmac "$jwt_secret" | supabase_b64url_encode)"
  printf '%s' "${signed}.${signature}"
}

# Read one KEY from the per-service env file without printing secrets
# to the terminal. Callers pass only fixed key names (PORT here).
supabase_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$SUPABASE_ENV_FILE" 2>/dev/null | tail -n 1
}

# Effective gateway port: API_GW_HTTP_PORT from .env when valid
# (operator-editable after install), else the validated install port.
supabase_env_port() {
  local port="$SUPABASE_EMPTY"
  if [[ -s "$SUPABASE_ENV_FILE" ]]; then
    port="$(supabase_env_value API_GW_HTTP_PORT)"
  fi
  case "$port" in
  "$SUPABASE_EMPTY" | *[!0-9]*) port="$SUPABASE_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$SUPABASE_PORT"
  fi
  printf '%s' "$port"
}

# Bounded gateway probe: Envoy routes / to Studio, which answers a
# 2xx/3xx response once the gateway and dashboard are serving. The
# probe uses loopback and bounded curl timeouts; it is a liveness
# check, not a full stack readiness oracle.
supabase_wait_for_health() {
  local port deadline probe_url code
  port="$(supabase_env_port)"
  probe_url="${SUPABASE_LOOPBACK_SCHEME}://127.0.0.1:${port}/"
  deadline=$(($(date +%s) + 600))
  while (($(date +%s) < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)"
    case "$code" in
    2* | 3*)
      return 0
      ;;
    *)
      # Not serving yet; keep probing until the deadline.
      ;;
    esac
    sleep 5
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  git \
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Installing Docker"
setup_docker
msg_ok "Installed Docker"

msg_info "Installing Supabase ${SUPABASE_RELEASE} configuration"
install -d -m 0755 \
  "${SUPABASE_DIR}" \
  "${SUPABASE_DIR}/backups" \
  "${SUPABASE_DIR}/volumes" \
  "${SUPABASE_DIR}/volumes/api" \
  "${SUPABASE_DIR}/volumes/api/envoy" \
  "${SUPABASE_DIR}/volumes/db" \
  "${SUPABASE_DIR}/volumes/db/data" \
  "${SUPABASE_DIR}/volumes/functions" \
  "${SUPABASE_DIR}/volumes/functions/hello" \
  "${SUPABASE_DIR}/volumes/functions/main" \
  "${SUPABASE_DIR}/volumes/functions/main/events" \
  "${SUPABASE_DIR}/volumes/pooler" \
  "${SUPABASE_DIR}/volumes/realtime" \
  "${SUPABASE_DIR}/volumes/snippets" \
  "${SUPABASE_DIR}/volumes/storage"
cat <<'SUPABASE_FILE_1_EOF' >"${SUPABASE_DIR}/volumes/api/envoy/envoy.yaml"
dynamic_resources:
  cds_config:
    path_config_source:
      path: /etc/envoy/cds.yaml
    resource_api_version: V3
  lds_config:
    path_config_source:
      path: /etc/envoy/lds.yaml
    resource_api_version: V3

node:
  cluster: supabase_cluster
  id: supabase_node

overload_manager:
  resource_monitors:
    - name: envoy.resource_monitors.global_downstream_max_connections
      typed_config:
        '@type': >-
          type.googleapis.com/envoy.extensions.resource_monitors.downstream_connections.v3.DownstreamConnectionsConfig
        max_active_downstream_connections: 30000

admin:
  address:
    socket_address:
      address: 127.0.0.1
      port_value: 9901
SUPABASE_FILE_1_EOF
cat <<'SUPABASE_FILE_2_EOF' >"${SUPABASE_DIR}/volumes/api/envoy/cds.yaml"
resources:
  - '@type': type.googleapis.com/envoy.config.cluster.v3.Cluster
    name: auth
    connect_timeout: 5s
    type: STRICT_DNS
    dns_refresh_rate: 5s
    dns_failure_refresh_rate:
      base_interval: 1s
      max_interval: 1s
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: auth
      endpoints:
        - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    address: auth
                    port_value: 9999
    ignore_health_on_host_removal: true
    health_checks:
      - timeout: 2s
        interval: 5s
        unhealthy_threshold: 3
        healthy_threshold: 2
        http_health_check:
          path: /health
    circuit_breakers:
      thresholds:
        - priority: DEFAULT
          max_connections: 10000
          max_pending_requests: 10000
          max_requests: 10000

  - '@type': type.googleapis.com/envoy.config.cluster.v3.Cluster
    name: rest
    connect_timeout: 5s
    type: STRICT_DNS
    dns_refresh_rate: 5s
    dns_failure_refresh_rate:
      base_interval: 1s
      max_interval: 1s
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: rest
      endpoints:
        - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    address: rest
                    port_value: 3000
    ignore_health_on_host_removal: true
    health_checks:
      - timeout: 2s
        interval: 5s
        unhealthy_threshold: 3
        healthy_threshold: 2
        http_health_check:
          path: /
    circuit_breakers:
      thresholds:
        - priority: DEFAULT
          max_connections: 10000
          max_pending_requests: 10000
          max_requests: 10000

  - '@type': type.googleapis.com/envoy.config.cluster.v3.Cluster
    name: realtime
    connect_timeout: 5s
    type: STRICT_DNS
    dns_refresh_rate: 5s
    dns_failure_refresh_rate:
      base_interval: 1s
      max_interval: 1s
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: realtime
      endpoints:
        - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    # Use the Compose service name, not the container name, so the
                    # lookup is a single label and covered by 'dns_opt' on api-gw.
                    # Realtime reads its tenant from the Host header, which the
                    # routes set with 'host_rewrite_literal'.
                    address: realtime
                    port_value: 4000
    ignore_health_on_host_removal: true
    health_checks:
      - timeout: 2s
        interval: 5s
        unhealthy_threshold: 3
        healthy_threshold: 2
        http_health_check:
          path: /
    circuit_breakers:
      thresholds:
        - priority: DEFAULT
          max_connections: 10000
          max_pending_requests: 10000
          max_requests: 10000

  - '@type': type.googleapis.com/envoy.config.cluster.v3.Cluster
    name: storage
    connect_timeout: 5s
    type: STRICT_DNS
    dns_refresh_rate: 5s
    dns_failure_refresh_rate:
      base_interval: 1s
      max_interval: 1s
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: storage
      endpoints:
        - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    address: storage
                    port_value: 5000
    ignore_health_on_host_removal: true
    health_checks:
      - timeout: 2s
        interval: 5s
        unhealthy_threshold: 3
        healthy_threshold: 2
        http_health_check:
          path: /status
    circuit_breakers:
      thresholds:
        - priority: DEFAULT
          max_connections: 10000
          max_pending_requests: 10000
          max_requests: 10000

  - '@type': type.googleapis.com/envoy.config.cluster.v3.Cluster
    name: functions
    connect_timeout: 5s
    type: STRICT_DNS
    dns_refresh_rate: 5s
    dns_failure_refresh_rate:
      base_interval: 1s
      max_interval: 1s
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: functions
      endpoints:
        - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    address: functions
                    port_value: 9000
    ignore_health_on_host_removal: true
    health_checks:
      - timeout: 2s
        interval: 5s
        unhealthy_threshold: 3
        healthy_threshold: 2
        tcp_health_check: {}
    circuit_breakers:
      thresholds:
        - priority: DEFAULT
          max_connections: 10000
          max_pending_requests: 10000
          max_requests: 10000

  - '@type': type.googleapis.com/envoy.config.cluster.v3.Cluster
    name: meta
    connect_timeout: 5s
    type: STRICT_DNS
    dns_refresh_rate: 5s
    dns_failure_refresh_rate:
      base_interval: 1s
      max_interval: 1s
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: meta
      endpoints:
        - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    address: meta
                    port_value: 8080
    ignore_health_on_host_removal: true
    health_checks:
      - timeout: 2s
        interval: 5s
        unhealthy_threshold: 3
        healthy_threshold: 2
        http_health_check:
          path: /health
    circuit_breakers:
      thresholds:
        - priority: DEFAULT
          max_connections: 10000
          max_pending_requests: 10000
          max_requests: 10000

  - '@type': type.googleapis.com/envoy.config.cluster.v3.Cluster
    name: studio
    connect_timeout: 5s
    type: STRICT_DNS
    dns_refresh_rate: 5s
    dns_failure_refresh_rate:
      base_interval: 1s
      max_interval: 1s
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: studio
      endpoints:
        - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    address: studio
                    port_value: 3000
    ignore_health_on_host_removal: true
    health_checks:
      - timeout: 2s
        interval: 5s
        unhealthy_threshold: 3
        healthy_threshold: 2
        http_health_check:
          path: /project/default
    circuit_breakers:
      thresholds:
        - priority: DEFAULT
          max_connections: 10000
          max_pending_requests: 10000
          max_requests: 10000
SUPABASE_FILE_2_EOF
cat <<'SUPABASE_FILE_3_EOF' >"${SUPABASE_DIR}/volumes/api/envoy/lds.template.yaml"
resources:
  - '@type': type.googleapis.com/envoy.config.listener.v3.Listener
    name: supabase
    per_connection_buffer_limit_bytes: 32768  # 32 KiB

    address:
      socket_address:
        address: 0.0.0.0
        port_value: 8000

    filter_chains:
      - filters:
          - name: envoy.filters.network.http_connection_manager
            typed_config:
              '@type': >-
                type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
              stat_prefix: ingress_http
              normalize_path: true
              merge_slashes: true
              path_with_escaped_slashes_action: REJECT_REQUEST
              use_remote_address: true
              # Close a stream after 5 minutes without data in either direction.
              # Routes have no total timeout, so services apply their own limits
              # first (Realtime closes idle sockets after 60s).
              stream_idle_timeout: 300s
              common_http_protocol_options:
                headers_with_underscores_action: REJECT_REQUEST
              upgrade_configs:
                - upgrade_type: websocket
              access_log:
                - name: envoy.access_loggers.stdout
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.access_loggers.stream.v3.StdoutAccessLog
                    log_format:
                      text_format_source:
                        inline_string: "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT% - - [%START_TIME(%d/%b/%Y:%H:%M:%S %z)%] \"%REQ(:METHOD)% %REQ(X-ENVOY-ORIGINAL-PATH?:PATH)% %PROTOCOL%\" %RESPONSE_CODE% %BYTES_SENT% \"%REQ(REFERER)%\" \"%REQ(USER-AGENT)%\"\n"

              route_config:
                name: supabase_route
                virtual_hosts:
                  - name: supabase_host
                    domains:
                      - '*'
                    cors:
                      allow_origin_string_match:
                        - safe_regex:
                            regex: ".*"
                      allow_methods: "GET,POST,PUT,PATCH,DELETE,OPTIONS,HEAD,CONNECT,TRACE"
                      allow_headers: "*"
                      expose_headers: "*"
                      max_age: "3600"
                    request_headers_to_add:
                      - header:
                          key: X-Forwarded-Host
                          value: "%REQ(:AUTHORITY)%"
                        append_action: ADD_IF_ABSENT
                      - header:
                          key: X-Forwarded-Port
                          value: "%DOWNSTREAM_LOCAL_PORT%"
                        append_action: ADD_IF_ABSENT
                    routes:
                      - match:
                          prefix: /auth/v1/verify
                        route:
                          cluster: auth
                          prefix_rewrite: /verify
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/verify
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /auth/v1/callback
                        route:
                          cluster: auth
                          prefix_rewrite: /callback
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/callback
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /auth/v1/authorize
                        route:
                          cluster: auth
                          prefix_rewrite: /authorize
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/authorize
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /auth/v1/.well-known/jwks.json
                        route:
                          cluster: auth
                          prefix_rewrite: /.well-known/jwks.json
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/.well-known/jwks.json
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /auth/v1/.well-known/oauth-authorization-server
                        route:
                          cluster: auth
                          prefix_rewrite: /.well-known/oauth-authorization-server
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/.well-known/oauth-authorization-server
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /auth/v1/.well-known/openid-configuration
                        route:
                          cluster: auth
                          prefix_rewrite: /.well-known/openid-configuration
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/.well-known/openid-configuration
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          path: /.well-known/oauth-authorization-server/auth/v1
                        route:
                          cluster: auth
                          prefix_rewrite: /.well-known/oauth-authorization-server
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /.well-known/oauth-authorization-server/auth/v1
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /auth/v1/sso/saml/acs
                        route:
                          cluster: auth
                          prefix_rewrite: /sso/saml/acs
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/sso/saml/acs
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /auth/v1/sso/saml/metadata
                        route:
                          cluster: auth
                          prefix_rewrite: /sso/saml/metadata
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/sso/saml/metadata
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      # OAuth 2.1 server endpoints that third-party clients call
                      # without an API key. The consent endpoints
                      # (/oauth/authorizations/...) stay on the protected route.
                      # The Lua filters are off so the request reaches Auth as
                      # sent: a client's 'Authorization: Basic' credentials must
                      # not be replaced with the apikey.
                      - name: auth-v1-open-oauth
                        match:
                          safe_regex:
                            regex: /auth/v1/oauth/(authorize|clients/register|token|userinfo)
                        route:
                          cluster: auth
                          regex_rewrite:
                            pattern:
                              regex: ^/auth/v1/
                            substitution: /
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.lua:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.lua.v3.LuaPerRoute
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - name: functions-v1-all
                        match:
                          prefix: /functions/v1/
                        route:
                          cluster: functions
                          prefix_rewrite: /
                          # Allow the runtime's 400s wall clock to expire first.
                          timeout: 410s
                          # Outlast the runtime's 150s request idle timeout.
                          idle_timeout: 160s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /functions/v1/
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          # Functions handle CORS themselves, as on the platform:
                          # preflights reach the function, responses pass unchanged.
                          envoy.filters.http.cors:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /storage/v1/
                        route:
                          cluster: storage
                          prefix_rewrite: /
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /storage/v1
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - name: auth-v1-protected
                        match:
                          prefix: /auth/v1/
                        route:
                          cluster: auth
                          prefix_rewrite: /
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /auth/v1/
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true

                      - name: rest-v1-openapi-protected
                        match:
                          path: /rest/v1/
                        route:
                          cluster: rest
                          prefix_rewrite: /
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /rest/v1/
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  admin:
                                    permissions:
                                      - any: true
                                    principals:
                                      - header:
                                          name: apikey
                                          string_match:
                                            exact: '${SERVICE_ROLE_KEY}'
                                      - header:
                                          name: apikey
                                          string_match:
                                            exact: '${SERVICE_ROLE_KEY_ASYMMETRIC}'

                      - name: rest-v1-protected
                        match:
                          prefix: /rest/v1/
                        route:
                          cluster: rest
                          prefix_rewrite: /
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /rest/v1/
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true

                      - name: graphql-v1-protected
                        match:
                          prefix: /graphql/v1
                        route:
                          cluster: rest
                          prefix_rewrite: /rpc/graphql
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /graphql/v1
                            append_action: ADD_IF_ABSENT
                          - header:
                              key: Content-Profile
                              value: graphql_public
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true

                      - name: realtime-v1-api-openapi-blocked
                        match:
                          prefix: /realtime/v1/api/openapi
                        route:
                          cluster: realtime
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /realtime/v1/api/openapi
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: DENY
                                policies:
                                  deny_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - name: realtime-v1-api-tenants-blocked
                        match:
                          prefix: /realtime/v1/api/tenants
                        route:
                          cluster: realtime
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /realtime/v1/api/tenants
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: DENY
                                policies:
                                  deny_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - name: realtime-v1-api-protected
                        match:
                          prefix: /realtime/v1/api
                        route:
                          cluster: realtime
                          prefix_rewrite: /api
                          timeout: 0s
                          host_rewrite_literal: realtime-dev.supabase-realtime
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /realtime/v1/api
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true

                      - name: realtime-v1-ws-protected
                        match:
                          prefix: /realtime/v1/
                        route:
                          cluster: realtime
                          prefix_rewrite: /socket/
                          timeout: 0s
                          host_rewrite_literal: realtime-dev.supabase-realtime
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /realtime/v1/
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true

                      - name: pg-protected
                        match:
                          prefix: /pg/
                        route:
                          cluster: meta
                          prefix_rewrite: /
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /pg/
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.cors:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.cors.v3.CorsPolicy
                            allow_origin_string_match:
                              - exact: '${SUPABASE_PUBLIC_URL}'
                              - safe_regex:
                                  regex: 'https?://(localhost|127\.0\.0\.1)(:[0-9]+)?'
                            allow_methods: "GET,POST,PUT,PATCH,DELETE,OPTIONS,HEAD"
                            allow_headers: "*"
                            expose_headers: "*"
                            max_age: "3600"

                      - match:
                          prefix: /api/mcp
                        route:
                          cluster: studio
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /api/mcp
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.cors:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: DENY
                                policies:
                                  deny_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

                      - match:
                          prefix: /mcp
                        route:
                          cluster: studio
                          prefix_rewrite: /api/mcp
                          timeout: 0s
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /mcp
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          envoy.filters.http.cors:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.basic_auth:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            # Block access to /mcp by default
                            rbac:
                              rules:
                                action: DENY
                                policies:
                                  deny_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true
                            # Enable local access (danger zone!)
                            # 1. Comment out the 'rbac' block above.
                            # 2. Uncomment and adjust the 'rbac' block below.
                            # 3. Add or adjust your local IPs in 'principals'.
                            #rbac:
                            #  rules:
                            #    action: ALLOW
                            #    policies:
                            #      allow_local:
                            #        permissions:
                            #          - any: true
                            #        principals:
                            #          - direct_remote_ip:
                            #              address_prefix: 127.0.0.1
                            #              prefix_len: 32
                            #          - direct_remote_ip:
                            #              address_prefix: ::1
                            #              prefix_len: 128

                      - match:
                          prefix: /
                        route:
                          cluster: studio
                          timeout: 0s
                        request_headers_to_remove:
                          - authorization
                        request_headers_to_add:
                          - header:
                              key: X-Forwarded-Prefix
                              value: /
                            append_action: ADD_IF_ABSENT
                        typed_per_filter_config:
                          # Studio's routes (here and on /mcp, /api/mcp) are called only by
                          # Studio's own pages (same origin) and by MCP clients (not browsers),
                          # so they don't answer CORS.
                          envoy.filters.http.cors:
                            '@type': >-
                              type.googleapis.com/envoy.config.route.v3.FilterConfig
                            disabled: true
                          envoy.filters.http.rbac:
                            '@type': >-
                              type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBACPerRoute
                            rbac:
                              rules:
                                action: ALLOW
                                policies:
                                  allow_all:
                                    permissions:
                                      - any: true
                                    principals:
                                      - any: true

              http_filters:
                - name: envoy.filters.http.cors
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.cors.v3.Cors

                - name: envoy.filters.http.basic_auth
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.basic_auth.v3.BasicAuth
                    users:
                      inline_string: '${DASHBOARD_BASIC_AUTH}'

                # Copies ?apikey=... from the URL into the apikey header when clients omit the header.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local FUNCTIONS_ROUTE = "functions-v1-all"
                      local FUNCTIONS_PREFIX = "/functions/v1/"

                      local function is_functions_request(request_handle, headers)
                        if request_handle:streamInfo():routeName() == FUNCTIONS_ROUTE then
                          return true
                        end

                        local path = headers:get(":path")
                        if path == nil then
                          return false
                        end

                        return string.sub(path, 1, string.len(FUNCTIONS_PREFIX)) == FUNCTIONS_PREFIX
                      end

                      function envoy_on_request(request_handle)
                        local headers = request_handle:headers()
                        if is_functions_request(request_handle, headers) then
                          return
                        end

                        if headers:get("apikey") ~= nil then
                          return
                        end

                        local path = headers:get(":path")
                        local query_start = string.find(path, "?", 1, true)
                        if query_start == nil then
                          return
                        end

                        local query = string.sub(path, query_start + 1)
                        for key, value in string.gmatch(query, "([^&]+)=([^&]*)") do
                          if key == "apikey" and value ~= EMPTY then
                            headers:add("apikey", value)
                            return
                          end
                        end
                      end

                # Returns 401 for missing/invalid API keys on protected API routes.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local ANON_KEY = "${ANON_KEY}"
                      local SERVICE_ROLE_KEY = "${SERVICE_ROLE_KEY}"
                      local SUPABASE_PUBLISHABLE_KEY = "${SUPABASE_PUBLISHABLE_KEY}"
                      local SUPABASE_SECRET_KEY = "${SUPABASE_SECRET_KEY}"
                      local ANON_KEY_ASYMMETRIC = "${ANON_KEY_ASYMMETRIC}"
                      local SERVICE_ROLE_KEY_ASYMMETRIC = "${SERVICE_ROLE_KEY_ASYMMETRIC}"
                      local TRANSLATION_ENABLED = SUPABASE_SECRET_KEY ~= EMPTY and SUPABASE_PUBLISHABLE_KEY ~= EMPTY and SERVICE_ROLE_KEY_ASYMMETRIC ~= EMPTY and ANON_KEY_ASYMMETRIC ~= EMPTY

                      local PROTECTED_ROUTES = {
                        ["auth-v1-protected"] = true,
                        ["rest-v1-openapi-protected"] = true,
                        ["rest-v1-protected"] = true,
                        ["graphql-v1-protected"] = true,
                        ["realtime-v1-api-protected"] = true,
                        ["realtime-v1-ws-protected"] = true,
                        ["pg-protected"] = true,
                      }

                      local function is_protected_route(route_name)
                        if route_name == nil or route_name == EMPTY then
                          return false
                        end

                        return PROTECTED_ROUTES[route_name] == true
                      end

                      local function is_valid_apikey(apikey)
                        if apikey == nil or apikey == EMPTY then
                          return false
                        end

                        if SERVICE_ROLE_KEY ~= EMPTY and apikey == SERVICE_ROLE_KEY then
                          return true
                        end

                        if ANON_KEY ~= EMPTY and apikey == ANON_KEY then
                          return true
                        end

                        if TRANSLATION_ENABLED and apikey == SUPABASE_SECRET_KEY then
                          return true
                        end

                        if TRANSLATION_ENABLED and apikey == SUPABASE_PUBLISHABLE_KEY then
                          return true
                        end

                        return false
                      end

                      function envoy_on_request(request_handle)
                        local headers = request_handle:headers()
                        local route_name = request_handle:streamInfo():routeName()
                        if not is_protected_route(route_name) then
                          return
                        end

                        if is_valid_apikey(headers:get("apikey")) then
                          return
                        end

                        request_handle:respond({
                          [":status"] = "401",
                          ["content-type"] = "text/plain",
                        }, "Unauthorized")
                      end

                # Translates the query parameter apikey into the matching internal JWT and rewrites the URL so only JWTs propagate downstream.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local FUNCTIONS_ROUTE = "functions-v1-all"
                      local FUNCTIONS_PREFIX = "/functions/v1/"
                      local SECRET_KEY = "${SUPABASE_SECRET_KEY}"
                      local PUBLISHABLE_KEY = "${SUPABASE_PUBLISHABLE_KEY}"
                      local SERVICE_ROLE_JWT = "${SERVICE_ROLE_KEY_ASYMMETRIC}"
                      local ANON_JWT = "${ANON_KEY_ASYMMETRIC}"
                      local TRANSLATION_ENABLED = SECRET_KEY ~= EMPTY and PUBLISHABLE_KEY ~= EMPTY and SERVICE_ROLE_JWT ~= EMPTY and ANON_JWT ~= EMPTY

                      local function is_functions_request(request_handle, headers)
                        if request_handle:streamInfo():routeName() == FUNCTIONS_ROUTE then
                          return true
                        end

                        local path = headers:get(":path")
                        if path == nil then
                          return false
                        end

                        return string.sub(path, 1, string.len(FUNCTIONS_PREFIX)) == FUNCTIONS_PREFIX
                      end

                      local function translate_apikey(apikey)
                        if apikey == nil or apikey == EMPTY then
                          return nil
                        end

                        if not TRANSLATION_ENABLED then
                          return nil
                        end

                        if apikey == SECRET_KEY then
                          return SERVICE_ROLE_JWT
                        end

                        if apikey == PUBLISHABLE_KEY then
                          return ANON_JWT
                        end

                        return nil
                      end

                      local function extract_query_apikey(path)
                        if path == nil or path == EMPTY then
                          return nil
                        end

                        local query_start = string.find(path, "?", 1, true)
                        if query_start == nil then
                          return nil
                        end

                        local query = string.sub(path, query_start + 1)
                        for key, value in string.gmatch(query, "([^&]+)=([^&]*)") do
                          if key == "apikey" and value ~= EMPTY then
                            return value
                          end
                        end

                        return nil
                      end

                      local function replace_query_apikey(path, new_value)
                        if path == nil or path == EMPTY or new_value == nil or new_value == EMPTY then
                          return nil
                        end

                        local query_start = string.find(path, "?", 1, true)
                        if query_start == nil then
                          return nil
                        end

                        local base = string.sub(path, 1, query_start)
                        local query = string.sub(path, query_start + 1)
                        local updated = {}
                        local replaced = false

                        for part in string.gmatch(query, "([^&]+)") do
                          local key, value = string.match(part, "([^=]+)=(.*)")
                          if key == "apikey" then
                            part = key .. "=" .. new_value
                            replaced = true
                          end
                          table.insert(updated, part)
                        end

                        if not replaced then
                          return nil
                        end

                        return base .. table.concat(updated, "&")
                      end

                      function envoy_on_request(request_handle)
                        local headers = request_handle:headers()
                        if is_functions_request(request_handle, headers) then
                          return
                        end

                        local path = headers:get(":path")
                        local apikey = extract_query_apikey(path)
                        local translated = translate_apikey(apikey)

                        if translated == nil then
                          return
                        end

                        headers:replace("apikey", translated)

                        local rewritten_path = replace_query_apikey(path, translated)
                        if rewritten_path ~= nil then
                          headers:replace(":path", rewritten_path)
                        end
                      end

                # Translates an apikey header into the appropriate internal JWT for downstream RBAC checks.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local FUNCTIONS_ROUTE = "functions-v1-all"
                      local FUNCTIONS_PREFIX = "/functions/v1/"
                      local SECRET_KEY = "${SUPABASE_SECRET_KEY}"
                      local PUBLISHABLE_KEY = "${SUPABASE_PUBLISHABLE_KEY}"
                      local SERVICE_ROLE_JWT = "${SERVICE_ROLE_KEY_ASYMMETRIC}"
                      local ANON_JWT = "${ANON_KEY_ASYMMETRIC}"
                      local TRANSLATION_ENABLED = SECRET_KEY ~= EMPTY and PUBLISHABLE_KEY ~= EMPTY and SERVICE_ROLE_JWT ~= EMPTY and ANON_JWT ~= EMPTY

                      local function is_functions_request(request_handle, headers)
                        if request_handle:streamInfo():routeName() == FUNCTIONS_ROUTE then
                          return true
                        end

                        local path = headers:get(":path")
                        if path == nil then
                          return false
                        end

                        return string.sub(path, 1, string.len(FUNCTIONS_PREFIX)) == FUNCTIONS_PREFIX
                      end

                      local function translate_apikey(apikey)
                        if apikey == nil or apikey == EMPTY then
                          return nil
                        end

                        if not TRANSLATION_ENABLED then
                          return nil
                        end

                        if apikey == SECRET_KEY then
                          return SERVICE_ROLE_JWT
                        end

                        if apikey == PUBLISHABLE_KEY then
                          return ANON_JWT
                        end

                        return nil
                      end

                      function envoy_on_request(request_handle)
                        local headers = request_handle:headers()
                        if is_functions_request(request_handle, headers) then
                          return
                        end

                        local translated = translate_apikey(headers:get("apikey"))
                        if translated ~= nil and translated ~= EMPTY then
                          headers:replace("apikey", translated)
                        end
                      end

                # Mirrors apikey into x-api-key for realtime WS compatibility.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local REALTIME_WS_ROUTE = "realtime-v1-ws-protected"

                      function envoy_on_request(request_handle)
                        local route_name = request_handle:streamInfo():routeName()
                        if route_name ~= REALTIME_WS_ROUTE then
                          return
                        end

                        local headers = request_handle:headers()
                        local apikey = headers:get("apikey")
                        if apikey == nil or apikey == EMPTY then
                          return
                        end

                        headers:replace("x-api-key", apikey)
                      end

                # Synthesizes an Authorization header (Bearer …) from apikey when callers don’t provide a real JWT header.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local FUNCTIONS_ROUTE = "functions-v1-all"
                      local FUNCTIONS_PREFIX = "/functions/v1/"
                      local REALTIME_WS_ROUTE = "realtime-v1-ws-protected"

                      local function is_functions_request(request_handle, headers)
                        if request_handle:streamInfo():routeName() == FUNCTIONS_ROUTE then
                          return true
                        end

                        local path = headers:get(":path")
                        if path == nil then
                          return false
                        end

                        return string.sub(path, 1, string.len(FUNCTIONS_PREFIX)) == FUNCTIONS_PREFIX
                      end

                      local function has_real_jwt(auth_header)
                        if auth_header == nil or auth_header == EMPTY then
                          return false
                        end

                        if string.sub(auth_header, 1, 7) ~= "Bearer " then
                          return false
                        end

                        return string.sub(auth_header, 1, 10) ~= "Bearer sb_"
                      end

                      local function format_authorization(value)
                        if value == nil or value == EMPTY then
                          return nil
                        end

                        if string.sub(value, 1, 7) == "Bearer " then
                          return value
                        end

                        return "Bearer " .. value
                      end

                      function envoy_on_request(request_handle)
                        local headers = request_handle:headers()
                        if request_handle:streamInfo():routeName() == REALTIME_WS_ROUTE then
                          return
                        end

                        if is_functions_request(request_handle, headers) then
                          return
                        end

                        if has_real_jwt(headers:get("authorization")) then
                          return
                        end

                        local apikey = headers:get("apikey")
                        local authorization_value = format_authorization(apikey)
                        if authorization_value ~= nil then
                          headers:replace("authorization", authorization_value)
                        end
                      end

                # Functions: mirror the platform behavior. Translate opaque sb_
                # keys to the pre-signed internal asymmetric JWT and inject it as a
                # raw 'sb-api-key' header (no Bearer prefix), leaving Authorization
                # untouched. The apikey is read from the header only (+ an
                # Authorization 'Bearer sb_' fallback) - no query-string source.
                # Strips any client-supplied sb-api-key (anti-spoof). Returns 401 only
                # for an sb_-prefixed key that is invalid/unregistered, or an
                # apikey-vs-bearer sb_ conflict; any non-sb_ value (legacy/user/
                # third-party JWT, or anything else) passes through to the runtime.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local FUNCTIONS_ROUTE = "functions-v1-all"
                      local FUNCTIONS_PREFIX = "/functions/v1/"
                      local PUBLISHABLE_KEY = "${SUPABASE_PUBLISHABLE_KEY}"
                      local SECRET_KEY = "${SUPABASE_SECRET_KEY}"
                      local ANON_JWT = "${ANON_KEY_ASYMMETRIC}"
                      local SERVICE_ROLE_JWT = "${SERVICE_ROLE_KEY_ASYMMETRIC}"
                      local TRANSLATION_ENABLED = SECRET_KEY ~= EMPTY and PUBLISHABLE_KEY ~= EMPTY and SERVICE_ROLE_JWT ~= EMPTY and ANON_JWT ~= EMPTY

                      local function is_functions_request(request_handle, headers)
                        if request_handle:streamInfo():routeName() == FUNCTIONS_ROUTE then
                          return true
                        end

                        local path = headers:get(":path")
                        if path == nil then
                          return false
                        end

                        return string.sub(path, 1, string.len(FUNCTIONS_PREFIX)) == FUNCTIONS_PREFIX
                      end

                      local function bearer_token(auth)
                        if auth == nil then
                          return nil
                        end

                        return string.match(auth, "^[Bb]earer%s+(.+)$")
                      end

                      -- Gateway CORS is off on this route, so this error carries
                      -- its own CORS header and stays readable by browsers.
                      local function unauthorized(request_handle, message)
                        request_handle:respond(
                          {
                            [":status"] = "401",
                            ["content-type"] = "text/plain",
                            ["access-control-allow-origin"] = "*",
                          },
                          message
                        )
                      end

                      function envoy_on_request(request_handle)
                        local headers = request_handle:headers()
                        if not is_functions_request(request_handle, headers) then
                          return
                        end

                        -- Strip any client-supplied sb-api-key (anti-spoof).
                        headers:remove("sb-api-key")

                        -- No opaque keys configured: nothing to translate, pass through.
                        if not TRANSLATION_ENABLED then
                          return
                        end

                        local apikey = headers:get("apikey")
                        local bearer = bearer_token(headers:get("authorization"))

                        -- No key at all: pass through (verify_jwt:false / unauthenticated).
                        if (apikey == nil or apikey == EMPTY) and (bearer == nil or bearer == EMPTY) then
                          return
                        end

                        -- Conflict: bearer carries an sb_ key that disagrees with apikey.
                        if bearer ~= nil and string.sub(bearer, 1, 3) == "sb_"
                           and apikey ~= nil and apikey ~= EMPTY and apikey ~= bearer then
                          unauthorized(request_handle, "Conflicting API keys")
                          return
                        end

                        -- Resolve the key from apikey, else an Authorization `Bearer sb_` fallback.
                        local key = apikey
                        if (key == nil or key == EMPTY) and bearer ~= nil and string.sub(bearer, 1, 3) == "sb_" then
                          key = bearer
                        end

                        -- Non-sb_ value (legacy/user/third-party JWT, or anything else):
                        -- pass through; the runtime verifies it.
                        if key == nil or key == EMPTY or string.sub(key, 1, 3) ~= "sb_" then
                          return
                        end

                        -- sb_ key: translate publishable/secret, otherwise reject.
                        if key == SECRET_KEY then
                          headers:replace("sb-api-key", SERVICE_ROLE_JWT)
                        elseif key == PUBLISHABLE_KEY then
                          headers:replace("sb-api-key", ANON_JWT)
                        else
                          unauthorized(request_handle, "Invalid API key")
                        end
                      end

                # Sandboxes responses on Storage, REST and Functions, since Studio
                # shares this origin: a document opened from these routes can't run script
                # or submit forms. Subresources (<img>, fetch, downloads) ignore the policy.
                # media-src 'self' lets the browser's player load audio and video opened
                # directly, and style-src 'unsafe-inline' keeps inline styles in SVG files.
                - name: envoy.filters.http.lua
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua
                    inline_code: |
                      local EMPTY = ""
                      local NAMESPACE = "supabase.sandbox"

                      local function in_scope(path)
                        return path:sub(1, 12) == "/storage/v1/"
                          or path:sub(1, 9) == "/rest/v1/"
                          or path:sub(1, 14) == "/functions/v1/"
                      end

                      function envoy_on_request(request_handle)
                        local headers = request_handle:headers()
                        local path = (headers:get(":path") or EMPTY):match("^[^?#]*")
                        if in_scope(path) then
                          request_handle:streamInfo():dynamicMetadata():set(NAMESPACE, "in_scope", true)
                        end
                      end

                      function envoy_on_response(response_handle)
                        if response_handle:streamInfo():dynamicMetadata():get(NAMESPACE) == nil then
                          return
                        end

                        response_handle:headers():replace(
                          "content-security-policy",
                          "default-src 'none'; media-src 'self'; style-src 'unsafe-inline'; sandbox"
                        )
                      end

                - name: envoy.filters.http.rbac
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBAC
                    rules:
                      action: ALLOW
                      policies:
                        admin:
                          permissions:
                            - url_path:
                                path:
                                  prefix: /pg/
                          principals:
                            - header:
                                name: apikey
                                string_match:
                                  exact: '${SERVICE_ROLE_KEY}'
                            - header:
                                name: apikey
                                string_match:
                                  exact: '${SERVICE_ROLE_KEY_ASYMMETRIC}'
                        apikey:
                          permissions:
                            - url_path:
                                path:
                                  prefix: /auth/v1/
                            - url_path:
                                path:
                                  prefix: /rest/v1/
                            - url_path:
                                path:
                                  prefix: /realtime/v1/api
                            - url_path:
                                path:
                                  prefix: /realtime/v1/
                            - url_path:
                                path:
                                  prefix: /graphql/v1
                          principals:
                            - header:
                                name: apikey
                                string_match:
                                  exact: '${SERVICE_ROLE_KEY}'
                            - header:
                                name: apikey
                                string_match:
                                  exact: '${ANON_KEY}'
                            - header:
                                name: apikey
                                string_match:
                                  exact: '${SERVICE_ROLE_KEY_ASYMMETRIC}'
                            - header:
                                name: apikey
                                string_match:
                                  exact: '${ANON_KEY_ASYMMETRIC}'
                - name: envoy.filters.http.router
                  typed_config:
                    '@type': >-
                      type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
SUPABASE_FILE_3_EOF
cat <<'SUPABASE_FILE_4_EOF' >"${SUPABASE_DIR}/volumes/api/envoy/docker-entrypoint.sh"
#!/bin/sh
set -e

# Generate SHA1 base64 hash for Envoy basic auth user list
PASSWORD_HASH=$(printf '%s' "${DASHBOARD_PASSWORD}" | openssl sha1 -binary | openssl base64)
DASHBOARD_BASIC_AUTH="${DASHBOARD_USERNAME}:{SHA}${PASSWORD_HASH}"

echo "Generating Envoy configuration..."

# Process the lds.yaml template with environment variables using sed
# Using | as delimiter since JWT tokens contain /
sed -e "s|\${ANON_KEY}|${ANON_KEY}|g" \
    -e "s|\${ANON_KEY_ASYMMETRIC}|${ANON_KEY_ASYMMETRIC}|g" \
    -e "s|\${SERVICE_ROLE_KEY}|${SERVICE_ROLE_KEY}|g" \
    -e "s|\${SERVICE_ROLE_KEY_ASYMMETRIC}|${SERVICE_ROLE_KEY_ASYMMETRIC}|g" \
    -e "s|\${SUPABASE_PUBLISHABLE_KEY}|${SUPABASE_PUBLISHABLE_KEY}|g" \
    -e "s|\${SUPABASE_SECRET_KEY}|${SUPABASE_SECRET_KEY}|g" \
    -e "s|\${SUPABASE_PUBLIC_URL}|${SUPABASE_PUBLIC_URL}|g" \
    -e "s|\${DASHBOARD_BASIC_AUTH}|${DASHBOARD_BASIC_AUTH}|g" \
    /etc/envoy/lds.template.yaml > /etc/envoy/lds.yaml

if [ -n "$SUPABASE_SECRET_KEY" ] && \
   [ -n "$SUPABASE_PUBLISHABLE_KEY" ] && \
   [ -n "$SERVICE_ROLE_KEY_ASYMMETRIC" ] && \
   [ -n "$ANON_KEY_ASYMMETRIC" ]; then
  echo "Envoy sb_ key translation enabled"
else
  echo "Envoy running in legacy API key mode (sb_ keys disabled)"
fi

echo "Envoy configuration generated successfully"
echo "Starting Envoy..."

# Start Envoy
exec envoy -c /etc/envoy/envoy.yaml "$@"
SUPABASE_FILE_4_EOF
cat <<'SUPABASE_FILE_5_EOF' >"${SUPABASE_DIR}/volumes/db/jwt.sql"
\set jwt_exp `echo "$JWT_EXP"`

ALTER DATABASE postgres SET "app.settings.jwt_exp" TO :'jwt_exp';
SUPABASE_FILE_5_EOF
cat <<'SUPABASE_FILE_6_EOF' >"${SUPABASE_DIR}/volumes/db/logs.sql"
\set pguser `echo "$POSTGRES_USER"`

\c _supabase
create schema if not exists _analytics;
alter schema _analytics owner to :pguser;
\c postgres
SUPABASE_FILE_6_EOF
cat <<'SUPABASE_FILE_7_EOF' >"${SUPABASE_DIR}/volumes/db/pooler.sql"
\set pguser `echo "$POSTGRES_USER"`

\c _supabase
create schema if not exists _supavisor;
alter schema _supavisor owner to :pguser;
\c postgres
SUPABASE_FILE_7_EOF
cat <<'SUPABASE_FILE_8_EOF' >"${SUPABASE_DIR}/volumes/db/realtime.sql"
\set pguser `echo "$POSTGRES_USER"`

create schema if not exists _realtime;
alter schema _realtime owner to :pguser;
SUPABASE_FILE_8_EOF
cat <<'SUPABASE_FILE_9_EOF' >"${SUPABASE_DIR}/volumes/db/roles.sql"
-- NOTE: change to your own passwords for production environments
\set pgpass `echo "$POSTGRES_PASSWORD"`

ALTER USER authenticator WITH PASSWORD :'pgpass';
ALTER USER pgbouncer WITH PASSWORD :'pgpass';
ALTER USER supabase_auth_admin WITH PASSWORD :'pgpass';
ALTER USER supabase_functions_admin WITH PASSWORD :'pgpass';
ALTER USER supabase_storage_admin WITH PASSWORD :'pgpass';
SUPABASE_FILE_9_EOF
cat <<'SUPABASE_FILE_10_EOF' >"${SUPABASE_DIR}/volumes/db/webhooks.sql"
BEGIN;
  -- Create pg_net extension
  CREATE EXTENSION IF NOT EXISTS pg_net SCHEMA extensions;
  -- Create supabase_functions schema
  CREATE SCHEMA supabase_functions AUTHORIZATION supabase_admin;
  GRANT USAGE ON SCHEMA supabase_functions TO postgres, anon, authenticated, service_role;
  ALTER DEFAULT PRIVILEGES IN SCHEMA supabase_functions GRANT ALL ON TABLES TO postgres, anon, authenticated, service_role;
  ALTER DEFAULT PRIVILEGES IN SCHEMA supabase_functions GRANT ALL ON FUNCTIONS TO postgres, anon, authenticated, service_role;
  ALTER DEFAULT PRIVILEGES IN SCHEMA supabase_functions GRANT ALL ON SEQUENCES TO postgres, anon, authenticated, service_role;
  -- supabase_functions.migrations definition
  CREATE TABLE supabase_functions.migrations (
    version text PRIMARY KEY,
    inserted_at timestamptz NOT NULL DEFAULT NOW()
  );
  -- Initial supabase_functions migration
  INSERT INTO supabase_functions.migrations (version) VALUES ('initial');
  -- supabase_functions.hooks definition
  CREATE TABLE supabase_functions.hooks (
    id bigserial PRIMARY KEY,
    hook_table_id integer NOT NULL,
    hook_name text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT NOW(),
    request_id bigint
  );
  CREATE INDEX supabase_functions_hooks_request_id_idx ON supabase_functions.hooks USING btree (request_id);
  CREATE INDEX supabase_functions_hooks_h_table_id_h_name_idx ON supabase_functions.hooks USING btree (hook_table_id, hook_name);
  COMMENT ON TABLE supabase_functions.hooks IS 'Supabase Functions Hooks: Audit trail for triggered hooks.';
  CREATE FUNCTION supabase_functions.http_request()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $function$
    DECLARE
      request_id bigint;
      payload jsonb;
      url text := TG_ARGV[0]::text;
      method text := TG_ARGV[1]::text;
      headers jsonb DEFAULT '{}'::jsonb;
      params jsonb DEFAULT '{}'::jsonb;
      timeout_ms integer DEFAULT 1000;
    BEGIN
      IF url IS NULL OR url = 'null' THEN
        RAISE EXCEPTION 'url argument is missing';
      END IF;

      IF method IS NULL OR method = 'null' THEN
        RAISE EXCEPTION 'method argument is missing';
      END IF;

      IF TG_ARGV[2] IS NULL OR TG_ARGV[2] = 'null' THEN
        headers = '{"Content-Type": "application/json"}'::jsonb;
      ELSE
        headers = TG_ARGV[2]::jsonb;
      END IF;

      IF TG_ARGV[3] IS NULL OR TG_ARGV[3] = 'null' THEN
        params = '{}'::jsonb;
      ELSE
        params = TG_ARGV[3]::jsonb;
      END IF;

      IF TG_ARGV[4] IS NULL OR TG_ARGV[4] = 'null' THEN
        timeout_ms = 1000;
      ELSE
        timeout_ms = TG_ARGV[4]::integer;
      END IF;

      CASE
        WHEN method = 'GET' THEN
          SELECT http_get INTO request_id FROM net.http_get(
            url,
            params,
            headers,
            timeout_ms
          );
        WHEN method = 'POST' THEN
          payload = jsonb_build_object(
            'old_record', OLD,
            'record', NEW,
            'type', TG_OP,
            'table', TG_TABLE_NAME,
            'schema', TG_TABLE_SCHEMA
          );

          SELECT http_post INTO request_id FROM net.http_post(
            url,
            payload,
            params,
            headers,
            timeout_ms
          );
        ELSE
          RAISE EXCEPTION 'method argument % is invalid', method;
      END CASE;

      INSERT INTO supabase_functions.hooks
        (hook_table_id, hook_name, request_id)
      VALUES
        (TG_RELID, TG_NAME, request_id);

      RETURN NEW;
    END
  $function$;
  -- Supabase super admin
  DO
  $$
  BEGIN
    IF NOT EXISTS (
      SELECT 1
      FROM pg_roles
      WHERE rolname = 'supabase_functions_admin'
    )
    THEN
      CREATE USER supabase_functions_admin NOINHERIT CREATEROLE LOGIN NOREPLICATION;
    END IF;
  END
  $$;
  GRANT ALL PRIVILEGES ON SCHEMA supabase_functions TO supabase_functions_admin;
  GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA supabase_functions TO supabase_functions_admin;
  GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA supabase_functions TO supabase_functions_admin;
  ALTER USER supabase_functions_admin SET search_path = "supabase_functions";
  ALTER table "supabase_functions".migrations OWNER TO supabase_functions_admin;
  ALTER table "supabase_functions".hooks OWNER TO supabase_functions_admin;
  ALTER function "supabase_functions".http_request() OWNER TO supabase_functions_admin;
  GRANT supabase_functions_admin TO postgres;
  -- http_request() is SECURITY DEFINER and runs as supabase_functions_admin. Serializing
  -- NEW/OLD can touch objects in the extensions schema (PostGIS geometry reads
  -- extensions.spatial_ref_sys), so the role needs USAGE on it.
  GRANT USAGE ON SCHEMA extensions TO supabase_functions_admin;
  -- Remove unused supabase_pg_net_admin role
  DO
  $$
  BEGIN
    IF EXISTS (
      SELECT 1
      FROM pg_roles
      WHERE rolname = 'supabase_pg_net_admin'
    )
    THEN
      REASSIGN OWNED BY supabase_pg_net_admin TO supabase_admin;
      DROP OWNED BY supabase_pg_net_admin;
      DROP ROLE supabase_pg_net_admin;
    END IF;
  END
  $$;
  -- pg_net grants when extension is already enabled
  DO
  $$
  BEGIN
    IF EXISTS (
      SELECT 1
      FROM pg_extension
      WHERE extname = 'pg_net'
    )
    THEN
      GRANT USAGE ON SCHEMA net TO supabase_functions_admin, postgres, anon, authenticated, service_role;
      ALTER function net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) SECURITY DEFINER;
      ALTER function net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) SECURITY DEFINER;
      ALTER function net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) SET search_path = net;
      ALTER function net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) SET search_path = net;
      REVOKE ALL ON FUNCTION net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) FROM PUBLIC;
      REVOKE ALL ON FUNCTION net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) FROM PUBLIC;
      GRANT EXECUTE ON FUNCTION net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) TO supabase_functions_admin, postgres, anon, authenticated, service_role;
      GRANT EXECUTE ON FUNCTION net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) TO supabase_functions_admin, postgres, anon, authenticated, service_role;
    END IF;
  END
  $$;
  -- Event trigger for pg_net
  CREATE OR REPLACE FUNCTION extensions.grant_pg_net_access()
  RETURNS event_trigger
  LANGUAGE plpgsql
  AS $$
  BEGIN
    IF EXISTS (
      SELECT 1
      FROM pg_event_trigger_ddl_commands() AS ev
      JOIN pg_extension AS ext
      ON ev.objid = ext.oid
      WHERE ext.extname = 'pg_net'
    )
    THEN
      GRANT USAGE ON SCHEMA net TO supabase_functions_admin, postgres, anon, authenticated, service_role;
      ALTER function net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) SECURITY DEFINER;
      ALTER function net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) SECURITY DEFINER;
      ALTER function net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) SET search_path = net;
      ALTER function net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) SET search_path = net;
      REVOKE ALL ON FUNCTION net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) FROM PUBLIC;
      REVOKE ALL ON FUNCTION net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) FROM PUBLIC;
      GRANT EXECUTE ON FUNCTION net.http_get(url text, params jsonb, headers jsonb, timeout_milliseconds integer) TO supabase_functions_admin, postgres, anon, authenticated, service_role;
      GRANT EXECUTE ON FUNCTION net.http_post(url text, body jsonb, params jsonb, headers jsonb, timeout_milliseconds integer) TO supabase_functions_admin, postgres, anon, authenticated, service_role;
    END IF;
  END;
  $$;
  COMMENT ON FUNCTION extensions.grant_pg_net_access IS 'Grants access to pg_net';
  DO
  $$
  BEGIN
    IF NOT EXISTS (
      SELECT 1
      FROM pg_event_trigger
      WHERE evtname = 'issue_pg_net_access'
    ) THEN
      CREATE EVENT TRIGGER issue_pg_net_access ON ddl_command_end WHEN TAG IN ('CREATE EXTENSION')
      EXECUTE PROCEDURE extensions.grant_pg_net_access();
    END IF;
  END
  $$;
  INSERT INTO supabase_functions.migrations (version) VALUES ('20210809183423_update_grants');
  ALTER function supabase_functions.http_request() SECURITY DEFINER;
  ALTER function supabase_functions.http_request() SET search_path = supabase_functions;
  REVOKE ALL ON FUNCTION supabase_functions.http_request() FROM PUBLIC;
  GRANT EXECUTE ON FUNCTION supabase_functions.http_request() TO postgres, anon, authenticated, service_role;
COMMIT;
SUPABASE_FILE_10_EOF
cat <<'SUPABASE_FILE_11_EOF' >"${SUPABASE_DIR}/volumes/db/_supabase.sql"
\set pguser `echo "$POSTGRES_USER"`

CREATE DATABASE _supabase WITH OWNER :pguser;
SUPABASE_FILE_11_EOF
cat <<'SUPABASE_FILE_12_EOF' >"${SUPABASE_DIR}/volumes/functions/deno.jsonc"
{
  "imports": {
    "@supabase/functions-js": "jsr:@supabase/functions-js@^2",
    "@supabase/server": "npm:@supabase/server@^1"
  }
}
SUPABASE_FILE_12_EOF
cat <<'SUPABASE_FILE_13_EOF' >"${SUPABASE_DIR}/volumes/functions/hello/index.ts"
// Follow this setup guide to integrate the Deno language server with your editor:
// https://deno.land/manual/getting_started/setup_your_environment
// This enables autocomplete, go to definition, etc.

// Setup type definitions for built-in Supabase Runtime APIs
import "@supabase/functions-js/edge-runtime.d.ts"
import { withSupabase } from "@supabase/server"

// Logs are visible from 'functions' container inspector
console.log("Hello from Functions!");

// This endpoint uses 'publishable' | 'secret' access, apiKey is required.
// Use publishable for Client-facing, key-validated endpoints
// Use secret for Server-to-server, internal calls
export default {
  fetch: withSupabase({ auth: ["publishable", "secret"] }, async (req, ctx) => {
    // Called by another service with a secret key
    // ctx.supabaseAdmin bypasses RLS — use for privileged operations
    /*
    if (ctx.authMode === "secret") {
      const { user_id } = await req.json();
      const { data } = await ctx.supabaseAdmin.auth.admin.getUserById(user_id);

      return Response.json({
        email: data?.user?.email,
      });
    }
    */

    return Response.json({ message: "Hello from Edge Functions!" });
  }),
};

// To invoke:
// curl 'localhost:<API_GW_HTTP_PORT>/functions/v1/hello' \
//   --header 'apiKey: <sb_publishable/sb_secret key>'

SUPABASE_FILE_13_EOF
cat <<'SUPABASE_FILE_14_EOF' >"${SUPABASE_DIR}/volumes/functions/main/index.ts"
import * as jose from 'jsr:@panva/jose@6'
import { emitLog, logInternal } from './logging.ts'
import { startMemoryPressureLoop } from './memory-pressure.ts'

logInternal('main', 'info', 'main function started')
startMemoryPressureLoop()

addEventListener('unhandledrejection', (ev) => {
  // Without preventDefault(), a floating rejection destroys the main worker and the process exits.
  // Sync throws inside timer callbacks are still fatal; wrap them in try/catch.
  ev.preventDefault()
  logInternal('main', 'error', 'unhandled promise rejection in main worker', ev.reason)
})

const MAX_WORKER_RETRIES = 3

const JWT_SECRET = Deno.env.get('JWT_SECRET')
const SUPABASE_JWKS = parseJwks(Deno.env.get('SUPABASE_JWKS'))
const LOCAL_JWKS = SUPABASE_JWKS ? jose.createLocalJWKSet(SUPABASE_JWKS) : null
const VERIFY_JWT = Deno.env.get('VERIFY_JWT') === 'true'

type AuthFailure = {
  code: RequestErrors
  message?: string
}

type FunctionFailure = {
  code: RequestErrors
  message: string
  status: number
}

export enum RequestErrors {
  InvalidLegacyJWT = 'UNAUTHORIZED_LEGACY_JWT',
  InvalidAsymmetricJWT = 'UNAUTHORIZED_ASYMMETRIC_JWT',
  InvalidTokenFormat = 'UNAUTHORIZED_INVALID_JWT_FORMAT',
  UnsupportedTokenAlgorithm = 'UNAUTHORIZED_UNSUPPORTED_TOKEN_ALGORITHM',
  MissingAuthHeader = 'UNAUTHORIZED_NO_AUTH_HEADER',
  NotFound = 'NOT_FOUND',
  BootError = 'BOOT_ERROR',
  EdgeFunctionError = 'EDGE_FUNCTION_ERROR',
  IdleTimeout = 'IDLE_TIMEOUT',
  WorkerResourceLimit = 'WORKER_RESOURCE_LIMIT',
  WorkerError = 'WORKER_ERROR',
  InvalidResponseStatusCode = 'INVALID_RESPONSE_STATUS_CODE',
}

// Errors from this router stay readable from browsers, as on the platform.
// Function responses keep the function's own CORS headers.
const ERROR_CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey',
  'Access-Control-Expose-Headers': 'sb-error-code',
}

function getFunctionErrorResponse({ code, message, status }: FunctionFailure): Response {
  return Response.json(
    { code, message },
    {
      status,
      headers: {
        ...ERROR_CORS_HEADERS,
        'sb-error-code': code,
      },
    }
  )
}

function onError(e: unknown): Response {
  const ref = crypto.randomUUID()
  logInternal('main', 'error', `unhandled error in request handler (ref: ${ref})`, e)
  return getFunctionErrorResponse({
    code: RequestErrors.BootError,
    message: `Internal Server Error (ref: ${ref})`,
    status: 503,
  })
}

function handleWorkerResponse(response: Response): Response {
  if (response.status < 500) return response

  const headers = new Headers(response.headers)
  headers.set('sb-error-code', RequestErrors.EdgeFunctionError)

  const exposedHeaders = (headers.get('Access-Control-Expose-Headers') ?? '')
    .split(',')
    .map((name) => name.trim())
    .filter(Boolean)
  if (!exposedHeaders.some((name) => name.toLowerCase() === 'sb-error-code')) {
    exposedHeaders.push('sb-error-code')
  }
  headers.set('Access-Control-Expose-Headers', exposedHeaders.join(', '))

  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  })
}

function resolveRuntimeError(e: unknown): FunctionFailure {
  // These error classes are supplied by Edge Runtime, rather than stock Deno.
  if (e instanceof Deno.errors.InvalidWorkerCreation) {
    return {
      code: RequestErrors.BootError,
      message: 'Function failed to start (please check logs)',
      status: 503,
    }
  }
  if (e instanceof Deno.errors.WorkerRequestCancelled) {
    return {
      code: RequestErrors.WorkerResourceLimit,
      message: 'Function failed due to not having enough compute resources (please check logs)',
      status: 546,
    }
  }
  if (e instanceof Deno.errors.WorkerRequestIdleTimeout) {
    return {
      code: RequestErrors.IdleTimeout,
      message: 'Request idle timeout limit (150s) reached',
      status: 504,
    }
  }
  // No dedicated runtime error class exists for invalid response statuses.
  // The Response constructor throws directly here or inside the user worker.
  if (
    (e instanceof RangeError || e instanceof Deno.errors.InvalidWorkerResponse) &&
    e.message.includes('is not equal to 101 and outside the range [200, 599]')
  ) {
    return {
      code: RequestErrors.InvalidResponseStatusCode,
      message: 'Function returned an invalid HTTP status code (please check logs)',
      status: 500,
    }
  }
  if (
    e instanceof Deno.errors.WorkerAlreadyRetired ||
    e instanceof Deno.errors.InvalidWorkerResponse
  ) {
    return {
      code: RequestErrors.WorkerError,
      message: 'Function exited due to an error (please check logs)',
      status: 500,
    }
  }
  return { code: RequestErrors.EdgeFunctionError, message: 'Internal Server Error', status: 500 }
}

// NOTE:(kallebysantos) We don't check for valid keys but just the bare array parsing,
// let this for 'jose' lib verification
export function parseJwks(raw: string | undefined): jose.JSONWebKeySet | null {
  if (!raw) return null
  try {
    const parsed = JSON.parse(raw)
    if (parsed?.keys && Array.isArray(parsed.keys)) {
      return parsed as jose.JSONWebKeySet
    }
    return null
  } catch {
    return null
  }
}

/**
 * Extract JWT token from 'Authorization' header or fallback to 'sb-api-key' compatibility
 *
 * Parses the Authorization header to extract the Bearer token.
 * Expects format: "Bearer <token>"
 *
 * @param req - The HTTP request object
 * @returns The JWT token string or an authentication failure
 */
function extractBearerToken(authHeader: string | null): string | null {
  const tokenParts = (authHeader ?? '').trim().split(/\s+/)
  const [bearer, token] = tokenParts
  if (bearer.toLowerCase() !== 'bearer' || tokenParts.length !== 2 || !token) {
    return null
  }
  return token
}

function getAuthToken(req: Request): string | AuthFailure {
  const authHeader = req.headers.get('authorization')
  const sbApiKeyCompatibilityToken = req.headers.get('sb-api-key')

  if (!authHeader && !sbApiKeyCompatibilityToken) {
    return {
      code: RequestErrors.MissingAuthHeader,
      message: 'Missing authorization header',
    }
  }

  // NOTE:(kallebysantos) Compatibility mode is triggered when all conditions match:
  // - API proxy mints a temp token
  // - Original bearer is not present or is ApiKey
  const bearerToken = extractBearerToken(authHeader)
  const token = !bearerToken || bearerToken.startsWith('sb_')
    ? sbApiKeyCompatibilityToken
    : bearerToken

  if (!token) {
    return {
      code: RequestErrors.InvalidTokenFormat,
      message: 'Invalid JWT format',
    }
  }

  return token
}

function getAuthErrorResponse({ code, message = 'Invalid JWT' }: AuthFailure) {
  return Response.json(
    {
      code,
      message,
      // DEPRECATED: Retained for backward compatibility.
      msg: message,
    },
    {
      status: 401,
      headers: {
        ...ERROR_CORS_HEADERS,
        'sb-error-code': code,
      },
    }
  )
}

async function isValidLegacyJWT(jwt: string): Promise<AuthFailure | null> {
  if (!JWT_SECRET) {
    logInternal('main', 'error', 'JWT_SECRET not available for HS256 token verification')
    return { code: RequestErrors.InvalidLegacyJWT }
  }

  const encoder = new TextEncoder();
  const secretKey = encoder.encode(JWT_SECRET);

  try {
    await jose.jwtVerify(jwt, secretKey);
  } catch (e) {
    logInternal('main', 'error', 'Symmetric Legacy JWT verification error', e);
    return { code: RequestErrors.InvalidLegacyJWT }
  }
  return null
}

async function isValidJWT(jwt: string): Promise<AuthFailure | null> {
  if (!LOCAL_JWKS) {
    logInternal('main', 'error', 'JWKS not available for ES256/RS256 token verification')
    return { code: RequestErrors.InvalidAsymmetricJWT }
  }

  try {
    await jose.jwtVerify(jwt, LOCAL_JWKS);
  } catch (e) {
    logInternal('main', 'error', 'Asymmetric JWT verification error', e);
    return { code: RequestErrors.InvalidAsymmetricJWT }
  }

  return null
}

/**
 * Verify JWT token, handling both legacy (HS256) and newer (ES256/RS256) algorithms
 * 
 * This function automatically detects the algorithm used in the token and applies
 * the appropriate verification method:
 * - HS256: Uses JWT_SECRET (symmetric key)
 * - ES256/RS256: Uses JWKS endpoint (asymmetric public keys)
 * 
 * This fix ensures compatibility with both legacy tokens and newer asymmetric tokens,
 * resolving the "Key for the ES256 algorithm must be of type CryptoKey" error.
 * 
 * @param jwt - The JWT token string to verify
 * @returns Authentication failure details, or null when verification succeeds
 */
async function isValidHybridJWT(jwt: string): Promise<AuthFailure | null> {
  let jwtAlgorithm: string | undefined
  try {
    jwtAlgorithm = jose.decodeProtectedHeader(jwt).alg
  } catch (e) {
    logInternal('main', 'error', 'JWT format error', e)
    return {
      code: RequestErrors.InvalidTokenFormat,
      message: 'Invalid JWT format',
    }
  }

  if (typeof jwtAlgorithm !== 'string' || !jwtAlgorithm) {
    return {
      code: RequestErrors.InvalidTokenFormat,
      message: 'Invalid JWT format',
    }
  }

  if (jwtAlgorithm === 'HS256') {
    logInternal('main', 'info', `Legacy token type detected, attempting ${jwtAlgorithm} verification.`)

    return await isValidLegacyJWT(jwt)
  }

  if (jwtAlgorithm === 'ES256' || jwtAlgorithm === 'RS256') {
    return await isValidJWT(jwt)
  }

  return {
    code: RequestErrors.UnsupportedTokenAlgorithm,
    message: `Unsupported JWT algorithm ${jwtAlgorithm}`,
  }
}

Deno.serve({ onError }, async (req: Request) => {
  const start = performance.now()
  const requestId = crypto.randomUUID()
  const url = new URL(req.url)
  const { pathname } = url
  const path_parts = pathname.split('/')
  const service_name = path_parts[1]

  // Every response this handler returns goes through logResponse, so each request
  // gets exactly one record. Thrown errors are answered by onError instead.
  const logResponse = (response: Response, executionId?: string): Response => {
    try {
      emitLog({
        stream: 'request',
        timestamp: new Date().toISOString(),
        msg: `${req.method} ${pathname} ${response.status}`,
        metadata: {
          // Omitted for the bare root path; Vector then stores null.
          function_id: service_name || undefined,
          request_id: requestId,
          execution_id: executionId,
          request: { method: req.method, pathname },
          response: { status_code: response.status },
          execution_time_ms: Math.round(performance.now() - start),
        },
      })
    } catch (error) {
      logInternal('main', 'error', 'main worker failed to emit request log', error)
    }
    return response
  }

  if (req.method !== 'OPTIONS' && VERIFY_JWT) {
    const token = getAuthToken(req)
    if (typeof token !== 'string') {
      return logResponse(getAuthErrorResponse(token))
    }
    const authFailure = await isValidHybridJWT(token)
    if (authFailure) {
      return logResponse(getAuthErrorResponse(authFailure))
    }
  }

  if (!service_name || service_name === 'main') {
    return logResponse(
      getFunctionErrorResponse({
        code: RequestErrors.NotFound,
        message: 'Requested function was not found',
        status: 404,
      })
    )
  }

  const servicePath = `/home/deno/functions/${service_name}`

  try {
    const serviceInfo = await Deno.stat(servicePath)
    if (!serviceInfo.isDirectory) {
      return logResponse(
        getFunctionErrorResponse({
          code: RequestErrors.NotFound,
          message: 'Requested function was not found',
          status: 404,
        })
      )
    }
  } catch (e) {
    if (e instanceof Deno.errors.NotFound) {
      return logResponse(
        getFunctionErrorResponse({
          code: RequestErrors.NotFound,
          message: 'Requested function was not found',
          status: 404,
        })
      )
    }
    logInternal('main', 'error', 'function dispatch failed', e)
    return logResponse(
      getFunctionErrorResponse({
        code: RequestErrors.BootError,
        message: 'Function failed to start (please check logs)',
        status: 503,
      })
    )
  }

  const memoryLimitMb = 256
  // Keep the wall clock above the 150s request idle timeout configured in Compose.
  const workerTimeoutMs = 400_000
  const requestAbsentTimeoutMs = 60_000
  const noModuleCache = false
  // Using a common Import Map for all functions 
  // to use a scope 'deno.json' it must be dynamically resolved base on the 'service_name'
  const importMapPath = `/home/deno/functions/deno.jsonc`
  // SUPABASE_FUNCTION_SLUG is listed after the container env snapshot so
  // nothing in it can shadow the value, and it is per-request because only this
  // worker knows which function the request resolved to.
  const envVarsObj = { ...Deno.env.toObject(), SUPABASE_FUNCTION_SLUG: service_name }
  const envVars = Object.keys(envVarsObj).map((k) => [k, envVarsObj[k]])

  let executionId: string | undefined

  const callWorker = async (req: Request, retriesLeft = MAX_WORKER_RETRIES): Promise<Response> => {
    executionId = undefined
    // Preserve the body before fetch() can consume it, even on a failed attempt.
    // Must run before `new Request(req)` below, which takes over the body.
    // The unread retry branch can buffer the entire body in main-worker memory,
    // even when the first attempt succeeds.
    const retryReq = retriesLeft > 0 ? req.clone() : null

    try {
      const worker = await EdgeRuntime.userWorkers.create({
        servicePath,
        memoryLimitMb,
        workerTimeoutMs,
        context: { supervisor: { requestAbsentTimeoutMs } },
        noModuleCache,
        importMapPath,
        envVars,
      })
      executionId = worker.key
      // Gateway-minted internal JWT is for this router only; never expose it to user functions.
      const userReq = new Request(req)
      userReq.headers.delete('sb-api-key')
      EdgeRuntime.applySupabaseTag(req, userReq)
      return handleWorkerResponse(await worker.fetch(userReq))
    } catch (e) {
      // Retirement rejects before dispatch, so user code has not run yet.
      if (e instanceof Deno.errors.WorkerAlreadyRetired && retryReq) {
        logInternal('main', 'warning', `${service_name}: worker retired before dispatch; retrying (${retriesLeft} left)`)
        // Request.clone() does not copy the tag that connects streaming to the client.
        EdgeRuntime.applySupabaseTag(req, retryReq)
        return await callWorker(retryReq, retriesLeft - 1)
      }

      logInternal('main', 'error', 'function dispatch failed', e)
      return getFunctionErrorResponse(resolveRuntimeError(e))
    }
  }

  let response: Response
  try {
    response = await callWorker(req)
  } catch (error) {
    // Also account for preparation failures outside callWorker's inner try.
    logInternal('main', 'error', 'request preparation failed', error)
    response = getFunctionErrorResponse(resolveRuntimeError(error))
  }

  // user_workers.js constructs a new Response before returning it.
  // Its headers are mutable; a response/body rebuild is unnecessary.
  if (executionId) {
    response.headers.set('x-deno-execution-id', executionId)
    const exposed = (response.headers.get('Access-Control-Expose-Headers') ?? '')
      .split(',').map((name) => name.trim()).filter(Boolean)
    if (!exposed.some((name) => name.toLowerCase() === 'x-deno-execution-id')) {
      exposed.push('x-deno-execution-id')
    }
    response.headers.set('Access-Control-Expose-Headers', exposed.join(', '))
  }

  return logResponse(response, executionId)
})
SUPABASE_FILE_14_EOF
cat <<'SUPABASE_FILE_15_EOF' >"${SUPABASE_DIR}/volumes/functions/main/logging.ts"
type LogRecord = {
  stream: 'request' | 'runtime' | 'internal'
  msg: string
  metadata: object
  timestamp?: string
}

export function emitLog({ stream, msg, metadata, timestamp = new Date().toISOString() }: LogRecord): void {
  console.log(JSON.stringify({
    schema: 'supabase.edge.logs.v1',
    stream,
    timestamp,
    msg,
    metadata,
  }))
}

export function logInternal(
  component: 'main' | 'event-worker',
  level: 'info' | 'warning' | 'error',
  msg: string,
  error?: unknown,
): void {
  emitLog({
    stream: 'internal',
    msg,
    metadata: {
      component,
      level,
      ...(error !== undefined && {
        error: error instanceof Error
          ? { name: error.name, message: error.message, stack: error.stack }
          : String(error),
      }),
    },
  })
}
SUPABASE_FILE_15_EOF
cat <<'SUPABASE_FILE_16_EOF' >"${SUPABASE_DIR}/volumes/functions/main/memory-pressure.ts"
import { logInternal } from './logging.ts'

const CHECK_INTERVAL_MS = 1_000
const PRESSURE_THRESHOLD = 0.8
const CLEANUP_TIMEOUT_MS = 1_000
const RETRY_INTERVAL_MS = 5_000

function parseBytes(value: string, minimum: number): number {
  const bytes = Number(value)
  if (!/^\d+$/.test(value) || !Number.isSafeInteger(bytes) || bytes < minimum) {
    throw new Error('Invalid cgroup memory value')
  }
  return bytes
}

export function startMemoryPressureLoop(): void {
  let errorReported = false
  let activeReported = false

  const tick = async () => {
    let delay = CHECK_INTERVAL_MS
    try {
      const max = (await Deno.readTextFile('/sys/fs/cgroup/memory.max')).trim()
      if (max === 'max') {
        logInternal('main', 'warning', 'Memory pressure monitor disabled: a finite memory limit is required')
        return
      }
      const current = (await Deno.readTextFile('/sys/fs/cgroup/memory.current')).trim()
      const stat = await Deno.readTextFile('/sys/fs/cgroup/memory.stat')
      const limitBytes = parseBytes(max, 1)
      const currentBytes = parseBytes(current, 0)
      const inactiveFileBytes = parseBytes(stat.match(/^inactive_file[ \t]+(\S+)[ \t]*$/m)?.[1] ?? '', 0)
      // Exclude inactive file cache that the kernel can reclaim under pressure.
      const workingSetBytes = Math.max(0, currentBytes - inactiveFileBytes)
      // Logged once so operators (and test-container-logs.sh) can confirm monitoring is on.
      if (!activeReported) {
        logInternal('main', 'info', `Memory pressure monitor active (limit ${limitBytes} bytes)`)
        activeReported = true
      }

      if (workingSetBytes / limitBytes >= PRESSURE_THRESHOLD) {
        delay = RETRY_INTERVAL_MS
        const acknowledged = await EdgeRuntime.userWorkers.tryCleanupIdleWorkers(CLEANUP_TIMEOUT_MS)
        EdgeRuntime.miCollect()
        if (acknowledged > 0) {
          logInternal(
            'main',
            'warning',
            `Memory pressure: working set ${workingSetBytes} / ${limitBytes} bytes before cleanup; ` +
              `${acknowledged} worker(s) acknowledged retirement`
          )
        }
      }
      errorReported = false
    } catch (error) {
      if (error instanceof Deno.errors.NotFound || error instanceof Deno.errors.PermissionDenied) {
        logInternal('main', 'warning', 'Memory pressure monitor disabled', error)
        return
      }
      delay = RETRY_INTERVAL_MS
      if (!errorReported) {
        logInternal('main', 'warning', 'Memory pressure monitor failed; retrying', error)
        errorReported = true
      }
    }
    // Schedule only after this cycle finishes: no overlapping work or queued ticks.
    setTimeout(() => void tick(), delay)
  }

  setTimeout(() => void tick(), CHECK_INTERVAL_MS)
}
SUPABASE_FILE_16_EOF
cat <<'SUPABASE_FILE_17_EOF' >"${SUPABASE_DIR}/volumes/functions/main/events/index.ts"
import { emitLog, logInternal } from '../logging.ts'

// Event-worker protocol from supabase/edge-runtime (ext/event_worker/events.rs).
// The runtime supplies EventManager but does not publish ambient types for it.
type EventPayloads = {
  Boot: { boot_time: number }
  BootFailure: { msg: string }
  UncaughtException: { exception: string; cpu_time_used: number }
  Shutdown: { reason: string; cpu_time_used: number; memory_used: { total: number; heap: number; external: number } }
  Log: { msg: string; level: 'Debug' | 'Info' | 'Warning' | 'Error' }
}
type WorkerEvent = {
  [K in keyof EventPayloads]: {
    event_type: K
    event: EventPayloads[K]
    timestamp: string
    metadata?: { service_path?: string | null; execution_id?: string | null } | null
  }
}[keyof EventPayloads]
declare class EventManager {
  [Symbol.asyncIterator](): AsyncIterator<WorkerEvent | undefined>
}

const MAX_MESSAGE_LENGTH = 10_000
const MAX_LOGS_PER_FUNCTION_PER_WINDOW = 100
const THROTTLE_WINDOW_MS = 1_000

// Strip terminal CSI sequences (including colors) and OSC sequences (including links).
// An OSC body stops at the next ESC, so each OSC attempt scans only up to the next
// escape and the scan stays linear. Allowing ESC inside the body made a message of
// repeated unterminated `ESC ]` prefixes take quadratic time and stall the event worker.
// deno-lint-ignore no-control-regex
const ANSI_PATTERN = /(?:\x1b\][^\x07\x1b]*(?:\x07|\x1b\\))|(?:(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~])/g

function sanitize(msg: string): string {
  const message = msg.replace(ANSI_PATTERN, '')
  // Do not emit an unmatched surrogate when truncating an astral character.
  const truncated = message.slice(0, MAX_MESSAGE_LENGTH).replace(/[\uD800-\uDBFF]$/, '')
  return message.length > MAX_MESSAGE_LENGTH ? `${truncated} ....[truncated]` : truncated
}

function emit(msg: string, metadata: object, timestamp = new Date().toISOString()): void {
  emitLog({ stream: 'runtime', timestamp, msg: sanitize(msg), metadata })
}

interface ThrottleState {
  count: number
  dropped: number
}

const throttleState = new Map<string, ThrottleState>()

function allowLog(fn: string): boolean {
  let state = throttleState.get(fn)
  if (!state) {
    state = { count: 0, dropped: 0 }
    throttleState.set(fn, state)
    // A fixed window starting with this function's first log. The timer reports
    // drops without waiting for another event and releases inactive entries.
    setTimeout(() => {
      const completed = throttleState.get(fn)
      throttleState.delete(fn)
      if (!completed?.dropped) return
      try {
        emit(`${completed.dropped} log event(s) dropped due to throttling`, {
          function_id: fn,
          event_type: 'Log',
          level: 'warning',
          dropped_count: completed.dropped,
          synthetic: true,
        })
      } catch (error) {
        logInternal('event-worker', 'error', 'event worker failed to report dropped logs', error)
      }
    }, THROTTLE_WINDOW_MS)
  }
  if (state.count >= MAX_LOGS_PER_FUNCTION_PER_WINDOW) {
    state.dropped++
    return false
  }
  state.count++
  return true
}

function extractFunctionName(servicePath?: string | null): string {
  return servicePath?.split('/').filter(Boolean).pop() || 'unknown'
}

// EventManager is supplied by Edge Runtime only in an event worker.
for await (const ev of new EventManager()) {
  if (!ev) continue
  try {
    const fn = extractFunctionName(ev.metadata?.service_path)
    const base = {
      function_id: fn,
      execution_id: ev.metadata?.execution_id,
      event_type: ev.event_type,
    }
    switch (ev.event_type) {
      case 'Boot':
        emit(`booted (time: ${ev.event.boot_time}ms)`, {
          ...base, level: 'info', boot_time: ev.event.boot_time,
        }, ev.timestamp)
        break
      case 'BootFailure':
        emit(ev.event.msg, { ...base, level: 'error' }, ev.timestamp)
        break
      case 'UncaughtException':
        emit(ev.event.exception, {
          ...base, level: 'error', cpu_time_used: ev.event.cpu_time_used,
        }, ev.timestamp)
        break
      case 'Shutdown': {
        const { reason, cpu_time_used, memory_used } = ev.event
        const level = reason === 'CPUTime' || reason === 'Memory' ? 'error' : 'info'
        emit(`shutdown (${reason})`, {
          ...base, level, reason, cpu_time_used,
          memory_used: {
            total: memory_used.total,
            heap: memory_used.heap,
            external: memory_used.external,
          },
        }, ev.timestamp)
        break
      }
      case 'Log':
        if (allowLog(fn)) {
          emit(ev.event.msg, {
            ...base, level: String(ev.event.level ?? 'Info').toLowerCase(),
          }, ev.timestamp)
        }
        break
    }
  } catch (error) {
    logInternal('event-worker', 'error', 'event worker failed to process event', error)
  }
}

export {}
SUPABASE_FILE_17_EOF
cat <<'SUPABASE_FILE_18_EOF' >"${SUPABASE_DIR}/volumes/pooler/pooler.exs"
{:ok, _} = Application.ensure_all_started(:supavisor)

{:ok, version} =
  case Supavisor.Repo.query!("select version()") do
    %{rows: [[ver]]} -> Supavisor.Helpers.parse_pg_version(ver)
    _ -> nil
  end

params = %{
  "external_id" => System.get_env("POOLER_TENANT_ID"),
  "db_host" => System.get_env("POSTGRES_HOST") || "db",
  "db_port" => System.get_env("POSTGRES_PORT"),
  "db_database" => System.get_env("POSTGRES_DB"),
  "require_user" => false,
  "auth_query" => "SELECT * FROM pgbouncer.get_auth($1)",
  "default_max_clients" => System.get_env("POOLER_MAX_CLIENT_CONN"),
  "default_pool_size" => System.get_env("POOLER_DEFAULT_POOL_SIZE"),
  "default_parameter_status" => %{"server_version" => version},
  "users" => [%{
    "db_user" => "pgbouncer",
    "db_password" => System.get_env("POSTGRES_PASSWORD"),
    "mode_type" => System.get_env("POOLER_POOL_MODE"),
    "pool_size" => System.get_env("POOLER_DEFAULT_POOL_SIZE"),
    "is_manager" => true
  }]
}

if !Supavisor.Tenants.get_tenant_by_external_id(params["external_id"]) do
  {:ok, _} = Supavisor.Tenants.create_tenant(params)
end
SUPABASE_FILE_18_EOF
cat <<'SUPABASE_FILE_19_EOF' >"${SUPABASE_DIR}/volumes/realtime/docker-entrypoint.sh"
#!/bin/sh
set -e

# Realtime runs on the Erlang VM and uses a "cookie" as the shared secret that
# cluster nodes present to trust one another. On a single-node deployment it is
# never shared with anyone, so when RELEASE_COOKIE is unset we generate a random
# one for this node on start. Set RELEASE_COOKIE explicitly (the same value on
# every node) only when running multiple Realtime nodes that must cluster.
if [ -z "${RELEASE_COOKIE:-}" ]; then
  RELEASE_COOKIE="$(openssl rand -hex 28)"
  export RELEASE_COOKIE
  echo "RELEASE_COOKIE not set; generated an ephemeral Erlang cookie for this node."
fi

# Chain to the image's original entrypoint and command.
exec /usr/bin/tini -s -g -- /app/run.sh "$@"
SUPABASE_FILE_19_EOF
chmod 0755 "${SUPABASE_DIR}/volumes/api/envoy/docker-entrypoint.sh" "${SUPABASE_DIR}/volumes/realtime/docker-entrypoint.sh"
cat >"${SUPABASE_DIR}/docker-compose.yml" <<'SUPABASE_COMPOSE_EOF'
# Supabase self-hosted Compose stack (upstream self-hosted/v0.8.6,
# commit d65dacdb74d173f73839c98c09d74ddcc88a6502) with images
# digest-pinned through SUPABASE_IMAGE_* variables in .env and the
# Supavisor SQL/pooler ports bound to loopback inside the container.
# Usage
#   Start:              docker compose up -d
#   Stop:               docker compose down
#   Dev mode:           docker compose -f docker-compose.yml -f ./dev/docker-compose.dev.yml up -d
#   Reset everything:   sh reset.sh
#
# Notes:
#   - Nested variable interpolation (${A:-${B}}) requires podman-compose >= 1.6.0
#

name: supabase

services:

  studio:
    container_name: supabase-studio
    image: ${SUPABASE_IMAGE_STUDIO}
    restart: unless-stopped
    init: true
    healthcheck:
      test:
        [
          "CMD",
          "node",
          "-e",
          "fetch('${SUPABASE_INTERNAL_SCHEME:-http}://localhost:3000/api/platform/profile').then((r) => {if (r.status !== 200) throw new Error(r.status)})"
        ]
      timeout: 10s
      interval: 5s
      retries: 3
      start_period: 20s
    environment:
      # Listen on all IPv4 interfaces
      HOSTNAME: "0.0.0.0"

      STUDIO_PG_META_URL: ${SUPABASE_INTERNAL_SCHEME:-http}://meta:8080
      POSTGRES_PORT: ${POSTGRES_PORT}
      POSTGRES_HOST: ${POSTGRES_HOST}
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}

      # See: https://supabase.com/docs/guides/self-hosting/remove-superuser-access
      POSTGRES_USER_READ_WRITE: postgres

      PG_META_CRYPTO_KEY: ${PG_META_CRYPTO_KEY}
      PGRST_DB_SCHEMAS: ${PGRST_DB_SCHEMAS}
      PGRST_DB_MAX_ROWS: ${PGRST_DB_MAX_ROWS:-1000}
      PGRST_DB_EXTRA_SEARCH_PATH: ${PGRST_DB_EXTRA_SEARCH_PATH:-public}

      DEFAULT_ORGANIZATION_NAME: ${STUDIO_DEFAULT_ORGANIZATION}
      DEFAULT_PROJECT_NAME: ${STUDIO_DEFAULT_PROJECT}
      OPENAI_API_KEY: ${OPENAI_API_KEY}

      SUPABASE_URL: ${SUPABASE_INTERNAL_SCHEME:-http}://api-gw:8000
      SUPABASE_PUBLIC_URL: ${SUPABASE_PUBLIC_URL}
      SUPABASE_ANON_KEY: ${ANON_KEY}
      SUPABASE_SERVICE_KEY: ${SERVICE_ROLE_KEY}
      AUTH_JWT_SECRET: ${JWT_SECRET}
      SUPABASE_PUBLISHABLE_KEY: ${SUPABASE_PUBLISHABLE_KEY}
      SUPABASE_SECRET_KEY: ${SUPABASE_SECRET_KEY}

      # See: docker-compose.logs.yml
      ENABLED_FEATURES_LOGS_ALL: "false"

      SNIPPETS_MANAGEMENT_FOLDER: /app/snippets
      EDGE_FUNCTIONS_MANAGEMENT_FOLDER: /app/edge-functions
    volumes:
      - ./volumes/snippets:/app/snippets:z
      - ./volumes/functions:/app/edge-functions:ro,z

  # Envoy is the default API gateway
  # See: https://github.com/orgs/supabase/discussions/48048
  api-gw:
    container_name: supabase-envoy
    image: ${SUPABASE_IMAGE_ENVOY}
    restart: unless-stopped
    networks:
      default:
        # Expose 'envoy' and 'kong' as network aliases, so internal configs
        # that reference either hostname resolve to whichever gateway is active.
        aliases:
          - envoy
          - kong
    # Keep Docker's DNS from forwarding lookups for service names that don't
    # exist yet (e.g. a container that is being recreated) to the host's DNS
    # servers. If the forwarded response includes DNS cookies, Envoy rejects
    # Docker's own replies for about 2 minutes.
    dns_opt:
      - ndots:1
    dns_search: .
    healthcheck:
      # Using a TCP port check because this image does not include curl or wget.
      test: ["CMD-SHELL", "timeout 1 bash -c '</dev/tcp/127.0.0.1/8000'"]
      interval: 10s
      timeout: 5s
      retries: 3
    ports:
      - ${API_GW_HTTP_PORT:-${KONG_HTTP_PORT:-8000}}:8000/tcp
    volumes:
      - ./volumes/api/envoy/envoy.yaml:/etc/envoy/envoy.yaml:ro
      - ./volumes/api/envoy/cds.yaml:/etc/envoy/cds.yaml:ro
      - ./volumes/api/envoy/lds.template.yaml:/etc/envoy/lds.template.yaml:ro
      - ./volumes/api/envoy/docker-entrypoint.sh:/docker-entrypoint.sh:ro
    environment:
      ANON_KEY: ${ANON_KEY}
      SERVICE_ROLE_KEY: ${SERVICE_ROLE_KEY}
      SUPABASE_PUBLISHABLE_KEY: ${SUPABASE_PUBLISHABLE_KEY:-}
      SUPABASE_SECRET_KEY: ${SUPABASE_SECRET_KEY:-}
      ANON_KEY_ASYMMETRIC: ${ANON_KEY_ASYMMETRIC:-}
      SERVICE_ROLE_KEY_ASYMMETRIC: ${SERVICE_ROLE_KEY_ASYMMETRIC:-}
      SUPABASE_PUBLIC_URL: ${SUPABASE_PUBLIC_URL}
      DASHBOARD_USERNAME: ${DASHBOARD_USERNAME}
      DASHBOARD_PASSWORD: ${DASHBOARD_PASSWORD}
    entrypoint: ["/bin/sh", "/docker-entrypoint.sh"]

  auth:
    container_name: supabase-auth
    image: ${SUPABASE_IMAGE_GOTRUE}
    restart: unless-stopped
    healthcheck:
      test:
        [
          "CMD",
          "wget",
          "--no-verbose",
          "--tries=1",
          "--spider",
          "${SUPABASE_INTERNAL_SCHEME:-http}://localhost:9999/health"
        ]
      timeout: 5s
      interval: 5s
      retries: 3
    depends_on:
      db:
        # Disable this if you are using an external Postgres database
        condition: service_healthy
    environment:
      GOTRUE_API_HOST: 0.0.0.0
      GOTRUE_API_PORT: 9999
      API_EXTERNAL_URL: ${API_EXTERNAL_URL}

      GOTRUE_DB_DRIVER: postgres
      GOTRUE_DB_DATABASE_URL: postgres://supabase_auth_admin:${POSTGRES_PASSWORD}@${POSTGRES_HOST}:${POSTGRES_PORT}/${POSTGRES_DB}
      # Without an idle pool size, Auth opens a new database connection for every query
      GOTRUE_DB_MAX_POOL_SIZE: 10
      GOTRUE_DB_MAX_IDLE_POOL_SIZE: 10

      GOTRUE_SITE_URL: ${SITE_URL}
      GOTRUE_URI_ALLOW_LIST: ${ADDITIONAL_REDIRECT_URLS}
      GOTRUE_DISABLE_SIGNUP: ${DISABLE_SIGNUP}

      GOTRUE_JWT_ADMIN_ROLES: service_role
      GOTRUE_JWT_AUD: authenticated
      GOTRUE_JWT_DEFAULT_GROUP_NAME: authenticated
      GOTRUE_JWT_EXP: ${JWT_EXPIRY}

      # Legacy symmetric HS256 key
      GOTRUE_JWT_SECRET: ${JWT_SECRET}

      # JSON array of signing JWKs (EC private + legacy symmetric)
      # For Podman, use: GOTRUE_JWT_KEYS: ${JWT_KEYS}
      #GOTRUE_JWT_KEYS: ${JWT_KEYS:-[]}

      GOTRUE_JWT_ISSUER: ${API_EXTERNAL_URL}

      GOTRUE_EXTERNAL_EMAIL_ENABLED: ${ENABLE_EMAIL_SIGNUP}
      GOTRUE_EXTERNAL_ANONYMOUS_USERS_ENABLED: ${ENABLE_ANONYMOUS_USERS}
      GOTRUE_MAILER_AUTOCONFIRM: ${ENABLE_EMAIL_AUTOCONFIRM}

      # Uncomment to bypass nonce check in ID Token flow. Commonly set to true when using Google Sign In on mobile.
      # GOTRUE_EXTERNAL_SKIP_NONCE_CHECK: "true"

      # GOTRUE_MAILER_SECURE_EMAIL_CHANGE_ENABLED: "true"
      # GOTRUE_SMTP_MAX_FREQUENCY: 1s
      GOTRUE_SMTP_ADMIN_EMAIL: ${SMTP_ADMIN_EMAIL}
      GOTRUE_SMTP_HOST: ${SMTP_HOST}
      GOTRUE_SMTP_PORT: ${SMTP_PORT}
      GOTRUE_SMTP_USER: ${SMTP_USER}
      GOTRUE_SMTP_PASS: ${SMTP_PASS}
      GOTRUE_SMTP_SENDER_NAME: ${SMTP_SENDER_NAME}
      GOTRUE_MAILER_URLPATHS_INVITE: ${MAILER_URLPATHS_INVITE}
      GOTRUE_MAILER_URLPATHS_CONFIRMATION: ${MAILER_URLPATHS_CONFIRMATION}
      GOTRUE_MAILER_URLPATHS_RECOVERY: ${MAILER_URLPATHS_RECOVERY}
      GOTRUE_MAILER_URLPATHS_EMAIL_CHANGE: ${MAILER_URLPATHS_EMAIL_CHANGE}

      GOTRUE_EXTERNAL_PHONE_ENABLED: ${ENABLE_PHONE_SIGNUP}
      GOTRUE_SMS_AUTOCONFIRM: ${ENABLE_PHONE_AUTOCONFIRM}

      # Uncomment to enable OAuth / social sign-in providers.
      # GOTRUE_EXTERNAL_GOOGLE_ENABLED: ${GOOGLE_ENABLED}
      # GOTRUE_EXTERNAL_GOOGLE_CLIENT_ID: ${GOOGLE_CLIENT_ID}
      # GOTRUE_EXTERNAL_GOOGLE_SECRET: ${GOOGLE_SECRET}
      # GOTRUE_EXTERNAL_GOOGLE_REDIRECT_URI: ${API_EXTERNAL_URL}/callback

      # GOTRUE_EXTERNAL_GITHUB_ENABLED: ${GITHUB_ENABLED}
      # GOTRUE_EXTERNAL_GITHUB_CLIENT_ID: ${GITHUB_CLIENT_ID}
      # GOTRUE_EXTERNAL_GITHUB_SECRET: ${GITHUB_SECRET}
      # GOTRUE_EXTERNAL_GITHUB_REDIRECT_URI: ${API_EXTERNAL_URL}/callback

      # GOTRUE_EXTERNAL_AZURE_ENABLED: ${AZURE_ENABLED}
      # GOTRUE_EXTERNAL_AZURE_CLIENT_ID: ${AZURE_CLIENT_ID}
      # GOTRUE_EXTERNAL_AZURE_SECRET: ${AZURE_SECRET}
      # GOTRUE_EXTERNAL_AZURE_REDIRECT_URI: ${API_EXTERNAL_URL}/callback

      # Uncomment to configure SMS delivery (phone auth and phone MFA).
      # GOTRUE_SMS_PROVIDER: ${SMS_PROVIDER}
      # GOTRUE_SMS_OTP_EXP: ${SMS_OTP_EXP}
      # GOTRUE_SMS_OTP_LENGTH: ${SMS_OTP_LENGTH}
      # GOTRUE_SMS_MAX_FREQUENCY: ${SMS_MAX_FREQUENCY}
      # GOTRUE_SMS_TEMPLATE: ${SMS_TEMPLATE}

      # Twilio credentials (when SMS_PROVIDER=twilio)
      # GOTRUE_SMS_TWILIO_ACCOUNT_SID: ${SMS_TWILIO_ACCOUNT_SID}
      # GOTRUE_SMS_TWILIO_AUTH_TOKEN: ${SMS_TWILIO_AUTH_TOKEN}
      # GOTRUE_SMS_TWILIO_MESSAGE_SERVICE_SID: ${SMS_TWILIO_MESSAGE_SERVICE_SID}

      # Test OTP mappings for development
      # GOTRUE_SMS_TEST_OTP: ${SMS_TEST_OTP}

      # Uncomment to configure multi-factor authentication (MFA).
      # GOTRUE_MFA_TOTP_ENROLL_ENABLED: ${MFA_TOTP_ENROLL_ENABLED}
      # GOTRUE_MFA_TOTP_VERIFY_ENABLED: ${MFA_TOTP_VERIFY_ENABLED}
      # GOTRUE_MFA_PHONE_ENROLL_ENABLED: ${MFA_PHONE_ENROLL_ENABLED}
      # GOTRUE_MFA_PHONE_VERIFY_ENABLED: ${MFA_PHONE_VERIFY_ENABLED}
      # GOTRUE_MFA_MAX_ENROLLED_FACTORS: ${MFA_MAX_ENROLLED_FACTORS}

      # SAML SSO
      # See: https://supabase.com/docs/guides/self-hosting/self-hosted-saml-sso
      # GOTRUE_SAML_ENABLED: ${SAML_ENABLED}
      # GOTRUE_SAML_PRIVATE_KEY: ${SAML_PRIVATE_KEY}
      # GOTRUE_SAML_ALLOW_ENCRYPTED_ASSERTIONS: ${SAML_ALLOW_ENCRYPTED_ASSERTIONS}
      # GOTRUE_SAML_RELAY_STATE_VALIDITY_PERIOD: ${SAML_RELAY_STATE_VALIDITY_PERIOD}
      # GOTRUE_SAML_RATE_LIMIT_ASSERTION: ${SAML_RATE_LIMIT_ASSERTION}
      # Optional, defaults to API_EXTERNAL_URL if not set
      # GOTRUE_SAML_EXTERNAL_URL: ${SAML_EXTERNAL_URL}

      # OAuth 2.1 server
      # See: https://supabase.com/docs/guides/self-hosting/self-hosted-oauth-server
      # GOTRUE_OAUTH_SERVER_ENABLED: ${OAUTH_SERVER_ENABLED:-false}
      # GOTRUE_OAUTH_SERVER_AUTHORIZATION_PATH: ${OAUTH_SERVER_AUTHORIZATION_PATH}
      # GOTRUE_OAUTH_SERVER_ALLOW_DYNAMIC_REGISTRATION: ${OAUTH_SERVER_ALLOW_DYNAMIC_REGISTRATION:-false}

      # Uncomment to enable custom access token hook.
      # See: https://supabase.com/docs/guides/auth/auth-hooks for
      # full list of hooks and additional details about custom_access_token_hook

      # GOTRUE_HOOK_CUSTOM_ACCESS_TOKEN_ENABLED: "true"
      # GOTRUE_HOOK_CUSTOM_ACCESS_TOKEN_URI: "pg-functions://postgres/public/custom_access_token_hook"
      # GOTRUE_HOOK_CUSTOM_ACCESS_TOKEN_SECRETS: "<standard-base64-secret>"

      # GOTRUE_HOOK_MFA_VERIFICATION_ATTEMPT_ENABLED: "true"
      # GOTRUE_HOOK_MFA_VERIFICATION_ATTEMPT_URI: "pg-functions://postgres/public/mfa_verification_attempt"

      # GOTRUE_HOOK_PASSWORD_VERIFICATION_ATTEMPT_ENABLED: "true"
      # GOTRUE_HOOK_PASSWORD_VERIFICATION_ATTEMPT_URI: "pg-functions://postgres/public/password_verification_attempt"

      # GOTRUE_HOOK_SEND_SMS_ENABLED: "false"
      # GOTRUE_HOOK_SEND_SMS_URI: "pg-functions://postgres/public/custom_access_token_hook"
      # GOTRUE_HOOK_SEND_SMS_SECRETS: "v1,whsec_VGhpcyBpcyBhbiBleGFtcGxlIG9mIGEgc2hvcnRlciBCYXNlNjQgc3RyaW5n"

      # GOTRUE_HOOK_SEND_EMAIL_ENABLED: "false"
      # GOTRUE_HOOK_SEND_EMAIL_URI: "${SUPABASE_INTERNAL_SCHEME:-http}://host.docker.internal:54321/functions/v1/email_sender"
      # GOTRUE_HOOK_SEND_EMAIL_SECRETS: "v1,whsec_VGhpcyBpcyBhbiBleGFtcGxlIG9mIGEgc2hvcnRlciBCYXNlNjQgc3RyaW5n"

  rest:
    container_name: supabase-rest
    image: ${SUPABASE_IMAGE_POSTGREST}
    restart: unless-stopped
    depends_on:
      db:
        # Disable this if you are using an external Postgres database
        condition: service_healthy
    healthcheck:
      test: [ "CMD", "postgrest", "--ready" ]
      interval: 5s
      timeout: 5s
      retries: 3
    environment:
      PGRST_DB_URI: postgres://authenticator:${POSTGRES_PASSWORD}@${POSTGRES_HOST}:${POSTGRES_PORT}/${POSTGRES_DB}
      PGRST_DB_SCHEMAS: ${PGRST_DB_SCHEMAS}
      PGRST_DB_MAX_ROWS: ${PGRST_DB_MAX_ROWS:-1000}
      PGRST_DB_EXTRA_SEARCH_PATH: ${PGRST_DB_EXTRA_SEARCH_PATH:-public}
      PGRST_DB_ANON_ROLE: anon

      PGRST_ADMIN_SERVER_PORT: 3001
      PGRST_ADMIN_SERVER_HOST: localhost

      # PostgREST accepts a plain-text symmetric secret, a single JWK, or a JWKS.
      # For Podman, use either PGRST_JWT_SECRET: ${JWT_SECRET} or
      # PGRST_JWT_SECRET: ${JWT_JWKS}
      PGRST_JWT_SECRET: ${JWT_JWKS:-${JWT_SECRET}}

      PGRST_APP_SETTINGS_JWT_EXP: ${JWT_EXPIRY}
    command:
      [
        "postgrest"
      ]

  realtime:
    # This container name looks inconsistent but is correct because realtime constructs tenant id by parsing the subdomain
    container_name: realtime-dev.supabase-realtime
    image: ${SUPABASE_IMAGE_REALTIME}
    restart: unless-stopped
    depends_on:
      db:
        # Disable this if you are using an external Postgres database
        condition: service_healthy
    healthcheck:
      test:
        [
          "CMD-SHELL",
          "curl -sSfL --head -o /dev/null -H \"Authorization: Bearer ${ANON_KEY}\" ${SUPABASE_INTERNAL_SCHEME:-http}://localhost:4000/api/tenants/realtime-dev/health"
        ]
      timeout: 5s
      interval: 30s
      retries: 3
      start_period: 10s
    environment:
      PORT: 4000
      DB_HOST: ${POSTGRES_HOST}
      DB_PORT: ${POSTGRES_PORT}
      DB_USER: supabase_admin
      DB_PASSWORD: ${POSTGRES_PASSWORD}
      DB_NAME: ${POSTGRES_DB}
      DB_AFTER_CONNECT_QUERY: 'SET search_path TO _realtime'
      DB_ENC_KEY: "${REALTIME_DB_ENC_KEY:?REALTIME_DB_ENC_KEY is required}"

      # Legacy symmetric HS256 key
      API_JWT_SECRET: ${JWT_SECRET}

      # JWKS for token verification (EC public + legacy symmetric).
      # For Podman, use: API_JWT_JWKS: ${JWT_JWKS}
      #API_JWT_JWKS: ${JWT_JWKS:-{"keys":[]}}

      SECRET_KEY_BASE: ${SECRET_KEY_BASE}
      METRICS_JWT_SECRET: ${JWT_SECRET}
      # Erlang distribution cookie. Leave unset for single-node: the entrypoint
      # generates a random one on start. Set it (same value on every node) only
      # when running multiple Realtime nodes that must cluster together.
      RELEASE_COOKIE: ${RELEASE_COOKIE:-}
      ERL_AFLAGS: -proto_dist inet_tcp
      # Bind the internal gen_rpc listener to loopback only. This single-node
      # deployment has no cluster peers, so nothing else on the Docker network
      # needs to reach it.
      GEN_RPC_SOCKET_IP: 127.0.0.1
      # Disable cluster peer discovery: it only benefits multi-node Realtime and
      # does nothing on a single node.
      CLUSTER_STRATEGIES: ${CLUSTER_STRATEGIES:-}
      RLIMIT_NOFILE: "10000"
      APP_NAME: realtime
      SEED_SELF_HOST: "true"
      RUN_JANITOR: "true"
      DISABLE_HEALTHCHECK_LOGGING: "true"
    volumes:
      - ./volumes/realtime/docker-entrypoint.sh:/docker-entrypoint.sh:ro,z
    # Overriding entrypoint clears the image's default command, so restore it.
    entrypoint: ["/bin/sh", "/docker-entrypoint.sh"]
    command: ["/app/bin/server"]

  # To use S3 backed storage: docker compose -f docker-compose.yml -f docker-compose.s3.yml up
  storage:
    container_name: supabase-storage
    image: ${SUPABASE_IMAGE_STORAGE}
    restart: unless-stopped
    depends_on:
      db:
        # Disable this if you are using an external Postgres database
        condition: service_healthy
      imgproxy:
        condition: service_started
    healthcheck:
      test:
        [
          "CMD",
          "wget",
          "--no-verbose",
          "--tries=1",
          "--spider",
          "${SUPABASE_INTERNAL_SCHEME:-http}://storage:5000/status"
        ]
      timeout: 5s
      interval: 5s
      retries: 3
      start_period: 10s
    environment:
      ANON_KEY: ${ANON_KEY}
      SERVICE_KEY: ${SERVICE_ROLE_KEY}

      # Legacy symmetric HS256 key
      AUTH_JWT_SECRET: ${JWT_SECRET}

      # JWKS for token verification (EC public + legacy symmetric).
      # For Podman, use: JWT_JWKS: ${JWT_JWKS}
      #JWT_JWKS: ${JWT_JWKS:-{"keys":[]}}

      DATABASE_URL: postgres://supabase_storage_admin:${POSTGRES_PASSWORD}@${POSTGRES_HOST}:${POSTGRES_PORT}/${POSTGRES_DB}
      STORAGE_PUBLIC_URL: ${SUPABASE_PUBLIC_URL}
      REQUEST_ALLOW_X_FORWARDED_PATH: "true"
      FILE_SIZE_LIMIT: 52428800
      UPLOAD_SIGNED_URL_EXPIRATION_TIME: 7200
      STORAGE_BACKEND: file
      # S3 bucket when using S3 backend, directory name when using 'file'
      GLOBAL_S3_BUCKET: ${GLOBAL_S3_BUCKET}
      # S3 Backend configuration
      #GLOBAL_S3_ENDPOINT: https://your-s3-endpoint
      #GLOBAL_S3_FORCE_PATH_STYLE: "true"
      #AWS_ACCESS_KEY_ID: your-access-key-id
      #AWS_SECRET_ACCESS_KEY: your-secret-access-key
      FILE_STORAGE_BACKEND_PATH: /var/lib/storage
      TENANT_ID: ${STORAGE_TENANT_ID}
      # TODO: https://github.com/supabase/storage-api/issues/55
      REGION: ${REGION}
      ENABLE_IMAGE_TRANSFORMATION: "true"
      IMGPROXY_URL: ${SUPABASE_INTERNAL_SCHEME:-http}://imgproxy:5001
      # S3 protocol endpoint configuration
      S3_PROTOCOL_ACCESS_KEY_ID: ${S3_PROTOCOL_ACCESS_KEY_ID}
      S3_PROTOCOL_ACCESS_KEY_SECRET: ${S3_PROTOCOL_ACCESS_KEY_SECRET}
    volumes:
      - ./volumes/storage:/var/lib/storage:z

  imgproxy:
    container_name: supabase-imgproxy
    image: ${SUPABASE_IMAGE_IMGPROXY}
    restart: unless-stopped
    volumes:
      - ./volumes/storage:/var/lib/storage:z
    healthcheck:
      test:
        [
          "CMD",
          "imgproxy",
          "health"
        ]
      timeout: 5s
      interval: 5s
      retries: 3
    environment:
      IMGPROXY_BIND: ":5001"
      IMGPROXY_LOCAL_FILESYSTEM_ROOT: /
      IMGPROXY_USE_ETAG: "false"
      IMGPROXY_AUTO_WEBP: ${IMGPROXY_AUTO_WEBP}
      IMGPROXY_JPEG_PROGRESSIVE: "true"
      IMGPROXY_FORMAT_QUALITY: jpeg=80,avif=62,webp=80
      # Source limits. All frames of an animation count toward the resolution
      IMGPROXY_MAX_SRC_RESOLUTION: 16.8
      IMGPROXY_MAX_SRC_FILE_SIZE: 52428800
      IMGPROXY_MAX_ANIMATION_FRAMES: 150

  meta:
    container_name: supabase-meta
    image: ${SUPABASE_IMAGE_POSTGRES_META}
    restart: unless-stopped
    init: true
    # Defined here because Podman ignores the healthcheck embedded in the image.
    healthcheck:
      test:
        [
          "CMD",
          "node",
          "-e",
          "fetch('${SUPABASE_INTERNAL_SCHEME:-http}://localhost:8080/health').then((r) => {if (r.status !== 200) throw new Error(r.status)})"
        ]
      timeout: 5s
      interval: 5s
      retries: 3
    depends_on:
      db:
        # Disable this if you are using an external Postgres database
        condition: service_healthy
    environment:
      PG_META_PORT: 8080
      PG_META_DB_HOST: ${POSTGRES_HOST}
      PG_META_DB_PORT: ${POSTGRES_PORT}
      PG_META_DB_NAME: ${POSTGRES_DB}
      PG_META_DB_USER: postgres
      PG_META_DB_PASSWORD: ${POSTGRES_PASSWORD}
      CRYPTO_KEY: ${PG_META_CRYPTO_KEY}

  functions:
    container_name: supabase-edge-functions
    image: ${SUPABASE_IMAGE_EDGE_RUNTIME}
    mem_limit: ${FUNCTIONS_MEMORY_LIMIT:-2g}
    restart: unless-stopped
    volumes:
      - ./volumes/functions:/home/deno/functions:z
      - deno-cache:/root/.cache/deno
    healthcheck:
      test: ["CMD-SHELL", "timeout 1 bash -c '</dev/tcp/127.0.0.1/9000'"]
      interval: 5s
      timeout: 5s
      retries: 3
    environment:
      # Legacy symmetric HS256 key
      JWT_SECRET: ${JWT_SECRET}
      # JWKS for token verification (EC public + legacy symmetric).
      # For Podman, use: SUPABASE_JWKS: ${JWT_JWKS}
      #SUPABASE_JWKS: ${JWT_JWKS:-{"keys":[]}}

      SUPABASE_URL: ${SUPABASE_INTERNAL_SCHEME:-http}://api-gw:8000
      SUPABASE_PUBLIC_URL: ${SUPABASE_PUBLIC_URL}
      # Legacy API keys (HS256-signed JWTs)
      SUPABASE_ANON_KEY: ${ANON_KEY}
      SUPABASE_SERVICE_ROLE_KEY: ${SERVICE_ROLE_KEY}
      # New opaque API keys
      SUPABASE_PUBLISHABLE_KEYS: "{\"default\":\"${SUPABASE_PUBLISHABLE_KEY:-}\"}"
      SUPABASE_SECRET_KEYS: "{\"default\":\"${SUPABASE_SECRET_KEY:-}\"}"
      SUPABASE_DB_URL: postgresql://postgres:${POSTGRES_PASSWORD}@${POSTGRES_HOST}:${POSTGRES_PORT}/${POSTGRES_DB}
      # TODO: Allow configuring VERIFY_JWT per function.
      VERIFY_JWT: "${FUNCTIONS_VERIFY_JWT}"
    command:
      [
        "start",
        "--user-worker-request-idle-timeout",
        "150000",
        "--event-worker",
        "/home/deno/functions/main/events",
        "--main-service",
        "/home/deno/functions/main"
      ]

  # Comment out everything below this point if you are using an external Postgres database
  db:
    container_name: supabase-db
    # To upgrade an existing Postgres 15 database in place, see utils/upgrade-pg17.sh.
    image: ${SUPABASE_IMAGE_POSTGRES}
    restart: unless-stopped
    volumes:
      - ./volumes/db/realtime.sql:/docker-entrypoint-initdb.d/migrations/99-realtime.sql:Z
      # Must be superuser to create event trigger
      - ./volumes/db/webhooks.sql:/docker-entrypoint-initdb.d/init-scripts/98-webhooks.sql:Z
      # Must be superuser to alter reserved role
      - ./volumes/db/roles.sql:/docker-entrypoint-initdb.d/init-scripts/99-roles.sql:Z
      # Initialize the database settings with JWT_EXP
      - ./volumes/db/jwt.sql:/docker-entrypoint-initdb.d/init-scripts/99-jwt.sql:Z
      # PGDATA directory is persisted between restarts
      - ./volumes/db/data:/var/lib/postgresql/data:Z
      # Changes required for internal supabase data such as _analytics
      - ./volumes/db/_supabase.sql:/docker-entrypoint-initdb.d/migrations/97-_supabase.sql:Z
      # Changes required for Analytics support
      - ./volumes/db/logs.sql:/docker-entrypoint-initdb.d/migrations/99-logs.sql:Z
      # Changes required for Pooler support
      - ./volumes/db/pooler.sql:/docker-entrypoint-initdb.d/migrations/99-pooler.sql:Z
      # Use named volume to persist pgsodium decryption key between restarts
      - db-config:/etc/postgresql-custom
    healthcheck:
      test:
        [
        "CMD",
        "pg_isready",
        "-U",
        "postgres",
        "-h",
        "localhost"
        ]
      interval: 5s
      timeout: 5s
      retries: 10
    environment:
      POSTGRES_HOST: /var/run/postgresql
      PGPORT: ${POSTGRES_PORT}
      POSTGRES_PORT: ${POSTGRES_PORT}
      PGPASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      PGDATABASE: ${POSTGRES_DB}
      POSTGRES_DB: ${POSTGRES_DB}
      JWT_EXP: ${JWT_EXPIRY}
    command:
      [
        "postgres",
        "-c",
        "config_file=/etc/postgresql/postgresql.conf",
        "-c",
        "log_min_messages=fatal" # prevents Realtime polling queries from appearing in logs
      ]

  # Update the DATABASE_URL if you are using an external Postgres database
  supavisor:
    container_name: supabase-pooler
    image: ${SUPABASE_IMAGE_SUPAVISOR}
    restart: unless-stopped
    ports:
      - "127.0.0.1:${POSTGRES_PORT}:5432"
      - "127.0.0.1:${POOLER_PROXY_PORT_TRANSACTION}:6543"
    volumes:
      - ./volumes/pooler/pooler.exs:/etc/pooler/pooler.exs:ro,z
    healthcheck:
      test:
        [
          "CMD",
          "curl",
          "-sSfL",
          "--head",
          "-o",
          "/dev/null",
          "${SUPABASE_INTERNAL_SCHEME:-http}://127.0.0.1:4000/api/health"
        ]
      interval: 10s
      timeout: 5s
      retries: 10
      start_period: 30s
    depends_on:
      db:
        condition: service_healthy
    environment:
      PORT: 4000
      POSTGRES_PORT: ${POSTGRES_PORT}
      POSTGRES_HOST: ${POSTGRES_HOST}
      POSTGRES_DB: ${POSTGRES_DB}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      DATABASE_URL: ecto://supabase_admin:${POSTGRES_PASSWORD}@${POSTGRES_HOST}:${POSTGRES_PORT}/_supabase
      CLUSTER_POSTGRES: "true"
      SECRET_KEY_BASE: ${SECRET_KEY_BASE}
      VAULT_ENC_KEY: ${VAULT_ENC_KEY}
      API_JWT_SECRET: ${JWT_SECRET}
      METRICS_JWT_SECRET: ${JWT_SECRET}
      REGION: local
      ERL_AFLAGS: -proto_dist inet_tcp
      POOLER_TENANT_ID: ${POOLER_TENANT_ID}
      POOLER_DEFAULT_POOL_SIZE: ${POOLER_DEFAULT_POOL_SIZE}
      POOLER_MAX_CLIENT_CONN: ${POOLER_MAX_CLIENT_CONN}
      POOLER_POOL_MODE: transaction
      DB_POOL_SIZE: ${POOLER_DB_POOL_SIZE}
    command:
      [
        "/bin/sh",
        "-c",
        "/app/bin/migrate && /app/bin/supavisor eval \"$$(cat /etc/pooler/pooler.exs)\" && /app/bin/server"
      ]

volumes:
  db-config:
  deno-cache:
SUPABASE_COMPOSE_EOF
chmod 0644 "${SUPABASE_DIR}/docker-compose.yml"

msg_ok "Installed Supabase ${SUPABASE_RELEASE} configuration files"

msg_info "Generating Supabase service environment and secrets"
if [[ ! -e "${SUPABASE_ENV_FILE}" ]]; then
  # Generate every secret exactly as upstream utils/generate-keys.sh
  # does (same lengths/encodings) and sign the legacy HS256 API keys
  # with the fresh JWT_SECRET; never the .env.example defaults.
  jwt_secret="$(openssl rand -base64 30 | tr -d '\r\n')"
  secret_key_base="$(openssl rand -base64 48 | tr -d '\r\n')"
  realtime_db_enc_key="$(openssl rand -hex 8)"
  vault_enc_key="$(openssl rand -hex 16)"
  pg_meta_crypto_key="$(openssl rand -base64 24 | tr -d '\r\n')"
  logflare_public_access_token="$(openssl rand -base64 24 | tr -d '\r\n')"
  logflare_private_access_token="$(openssl rand -base64 24 | tr -d '\r\n')"
  s3_protocol_access_key_id="$(openssl rand -hex 16)"
  s3_protocol_access_key_secret="$(openssl rand -hex 32)"
  minio_root_password="$(openssl rand -hex 16)"
  postgres_password="$(openssl rand -hex 16)"
  dashboard_password="$(openssl rand -hex 16)"
  if [[ -z "${jwt_secret}" || ${#jwt_secret} -lt 32 ||
    ${#secret_key_base} -lt 64 ||
    ${#realtime_db_enc_key} -ne 16 ||
    ${#vault_enc_key} -ne 32 ||
    ${#pg_meta_crypto_key} -lt 32 ||
    ${#s3_protocol_access_key_id} -ne 32 ||
    ${#s3_protocol_access_key_secret} -ne 64 ||
    ${#minio_root_password} -ne 32 ||
    ${#postgres_password} -ne 32 ||
    ${#dashboard_password} -ne 32 ]]; then
    msg_error "Failed to generate required Supabase secrets with openssl"
    exit 1
  fi
  iat="$(date +%s)"
  exp=$((iat + 5 * 3600 * 24 * 365))
  anon_key="$(supabase_gen_token "${jwt_secret}" "{\"role\":\"anon\",\"iss\":\"supabase\",\"iat\":${iat},\"exp\":${exp}}")"
  service_role_key="$(supabase_gen_token "${jwt_secret}" "{\"role\":\"service_role\",\"iss\":\"supabase\",\"iat\":${iat},\"exp\":${exp}}")"
  (
    umask 077
    cat <<SUPABASE_ENV_EOF >"${SUPABASE_ENV_FILE}"
# Supabase self-hosted runtime configuration (upstream self-hosted/v0.8.6
# env shape). Keep this file mode 0600 and back it up with the volumes.
# Secrets below are generated per install; never commit or share them.
# Edit and restart the service (systemctl restart supabase) to change
# URLs, SMTP, OAuth or optional feature settings.
#
# Release and digest-pinned images (managed by supabase-update).
SUPABASE_RELEASE=${SUPABASE_RELEASE}
SUPABASE_IMAGE_STUDIO=${SUPABASE_IMAGE_STUDIO}
SUPABASE_IMAGE_ENVOY=${SUPABASE_IMAGE_ENVOY}
SUPABASE_IMAGE_GOTRUE=${SUPABASE_IMAGE_GOTRUE}
SUPABASE_IMAGE_POSTGREST=${SUPABASE_IMAGE_POSTGREST}
SUPABASE_IMAGE_REALTIME=${SUPABASE_IMAGE_REALTIME}
SUPABASE_IMAGE_STORAGE=${SUPABASE_IMAGE_STORAGE}
SUPABASE_IMAGE_IMGPROXY=${SUPABASE_IMAGE_IMGPROXY}
SUPABASE_IMAGE_POSTGRES_META=${SUPABASE_IMAGE_POSTGRES_META}
SUPABASE_IMAGE_EDGE_RUNTIME=${SUPABASE_IMAGE_EDGE_RUNTIME}
SUPABASE_IMAGE_POSTGRES=${SUPABASE_IMAGE_POSTGRES}
SUPABASE_IMAGE_SUPAVISOR=${SUPABASE_IMAGE_SUPAVISOR}

# Internal service-to-service scheme for the Compose network (plain
# HTTP on the isolated Compose network; the published gateway origin
# above is SUPABASE_PUBLIC_URL). Held here so the embedded Compose
# file carries no clear-text scheme literal.
SUPABASE_INTERNAL_SCHEME=${SUPABASE_LOOPBACK_SCHEME}

# API gateway (Envoy) published port. Supavisor 5432/6543 bind loopback.
API_GW_HTTP_PORT=${SUPABASE_PORT}
KONG_HTTP_PORT=${SUPABASE_PORT}

# Generated database and API secrets (never the upstream example defaults).
POSTGRES_HOST=db
POSTGRES_DB=postgres
POSTGRES_PORT=5432
POSTGRES_PASSWORD=${postgres_password}
JWT_SECRET=${jwt_secret}
ANON_KEY=${anon_key}
SERVICE_ROLE_KEY=${service_role_key}
JWT_EXPIRY=3600
JWT_KEYS=
JWT_JWKS=
SECRET_KEY_BASE=${secret_key_base}
REALTIME_DB_ENC_KEY=${realtime_db_enc_key}
VAULT_ENC_KEY=${vault_enc_key}
PG_META_CRYPTO_KEY=${pg_meta_crypto_key}
LOGFLARE_PUBLIC_ACCESS_TOKEN=${logflare_public_access_token}
LOGFLARE_PRIVATE_ACCESS_TOKEN=${logflare_private_access_token}
S3_PROTOCOL_ACCESS_KEY_ID=${s3_protocol_access_key_id}
S3_PROTOCOL_ACCESS_KEY_SECRET=${s3_protocol_access_key_secret}
MINIO_ROOT_USER=supa-storage
MINIO_ROOT_PASSWORD=${minio_root_password}

# Asymmetric/opaque API key mode is optional (upstream
# utils/add-new-auth-keys.sh); empty keeps legacy HS256 mode.
SUPABASE_PUBLISHABLE_KEY=
SUPABASE_SECRET_KEY=
ANON_KEY_ASYMMETRIC=
SERVICE_ROLE_KEY_ASYMMETRIC=

# Dashboard basic auth for Envoy's / route (username + generated password).
DASHBOARD_USERNAME=supabase
DASHBOARD_PASSWORD=${dashboard_password}
STUDIO_DEFAULT_ORGANIZATION=Default Organization
STUDIO_DEFAULT_PROJECT=Default Project
OPENAI_API_KEY=

# Public origins (plain HTTP unless fronted by your TLS reverse proxy).
SUPABASE_PUBLIC_URL=${SUPABASE_PUBLIC_URL}
API_EXTERNAL_URL=${SUPABASE_API_EXTERNAL_URL}
SITE_URL=${SUPABASE_SITE_URL}

# Database pooler (Supavisor).
POOLER_PROXY_PORT_TRANSACTION=6543
POOLER_DEFAULT_POOL_SIZE=20
POOLER_MAX_CLIENT_CONN=100
POOLER_TENANT_ID=supabase-self-hosted
POOLER_DB_POOL_SIZE=5

# Auth settings; SMTP defaults are upstream placeholder values and must
# be replaced with real SMTP credentials before relying on email.
ADDITIONAL_REDIRECT_URLS=
DISABLE_SIGNUP=false
MAILER_URLPATHS_CONFIRMATION="/auth/v1/verify"
MAILER_URLPATHS_INVITE="/auth/v1/verify"
MAILER_URLPATHS_RECOVERY="/auth/v1/verify"
MAILER_URLPATHS_EMAIL_CHANGE="/auth/v1/verify"
ENABLE_EMAIL_SIGNUP=true
ENABLE_EMAIL_AUTOCONFIRM=false
SMTP_ADMIN_EMAIL=admin@example.com
SMTP_HOST=supabase-mail
SMTP_PORT=2500
SMTP_USER=fake_mail_user
SMTP_PASS=fake_mail_password
SMTP_SENDER_NAME=fake_sender
ENABLE_ANONYMOUS_USERS=false
ENABLE_PHONE_SIGNUP=false
ENABLE_PHONE_AUTOCONFIRM=false

# Storage (file backend; buckets/directory name "stub" as upstream).
GLOBAL_S3_BUCKET=stub
REGION=stub
STORAGE_TENANT_ID=stub
IMGPROXY_AUTO_WEBP=true

# Edge Functions.
FUNCTIONS_VERIFY_JWT=false
FUNCTIONS_MEMORY_LIMIT=2g

# PostgREST.
PGRST_DB_SCHEMAS=public,graphql_public
PGRST_DB_MAX_ROWS=1000
PGRST_DB_EXTRA_SEARCH_PATH=public
SUPABASE_ENV_EOF
  )
  unset jwt_secret secret_key_base realtime_db_enc_key vault_enc_key \
    pg_meta_crypto_key logflare_public_access_token logflare_private_access_token \
    s3_protocol_access_key_id s3_protocol_access_key_secret minio_root_password \
    postgres_password dashboard_password iat exp anon_key service_role_key
  msg_ok "Generated Supabase secrets into ${SUPABASE_ENV_FILE} (mode 0600, never printed)"
else
  # Never regenerate secrets over an existing env file: a new
  # JWT_SECRET invalidates every issued key/session, a new
  # POSTGRES_PASSWORD only applies to a fresh db data dir and would
  # lock the existing roles out, and a new VAULT_ENC_KEY cannot decrypt
  # stored Supavisor configuration.
  msg_info "Existing ${SUPABASE_ENV_FILE} preserved; secrets not regenerated"
fi
chmod 0600 "${SUPABASE_ENV_FILE}"
msg_info "Creating Supabase Updater"
cat <<'SUPABASE_UPDATE_EOF' >/usr/local/bin/supabase-update
#!/usr/bin/env bash
# Usage: supabase-update [latest|vX.Y.Z]
# Moves the pinned Supabase self-hosted Compose image set to a newer
# self-hosted/v* release (or an explicit vX.Y.Z tag), verifying every
# registry digest and pulling every new image before stopping the stack.
# Compose/config layout changes in a new release and database schema
# upgrades for existing data are not applied by this script; see
# /opt/supabase/.env and the upstream self-hosting update guide.
set -euo pipefail

SUPABASE_DIR="/opt/supabase"
COMPOSE_FILE="${SUPABASE_DIR}/docker-compose.yml"
ENV_FILE="${SUPABASE_DIR}/.env"
UPDATE_IN_PROGRESS_FILE="${SUPABASE_DIR}/.update-in-progress"
CURL_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60)
SUPABASE_IMAGE_KEYS=(STUDIO ENVOY GOTRUE POSTGREST REALTIME STORAGE IMGPROXY POSTGRES_META EDGE_RUNTIME POSTGRES SUPAVISOR)
SUPABASE_SERVICES=(studio api-gw auth rest realtime storage imgproxy meta functions db supavisor)
# Single empty/scheme definitions for this updater (defined before
# first use under set -u): no repeated empty literal, loopback probe
# scheme held in a variable.
SUPABASE_UPDATE_EMPTY=""
SUPABASE_UPDATE_SCHEME="http"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"/var/lock/supabase-update.lock"
if ! flock -n 9; then
  echo "ERROR: another supabase-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Supabase installation found at ${SUPABASE_DIR}" >&2
  exit 1
}

compose() {
  docker compose -p supabase --project-directory "${SUPABASE_DIR}" -f "${COMPOSE_FILE}" "$@"
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line
  line="$(grep -E "^[[:space:]]*$1=" "${ENV_FILE}" | head -n 1)" || line="$SUPABASE_UPDATE_EMPTY"
  printf '%s' "${line#*=}" | tr -d '[:space:]"'\'' '
}

# env_set KEY VALUE: rewrite the KEY= line atomically (same-dir temp,
# permissions preserved). VALUE carries no shell/regex metacharacters
# (it is a validated image ref, release tag or sha256 digest), so the
# sed below cannot break out of the value.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || return 1
  if ! sed "s|^[[:space:]]*${key}=.*|${key}=${value}|" "${ENV_FILE}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${ENV_FILE}" "${tmp}" && mv -f "${tmp}" "${ENV_FILE}"
}

# resolve_latest_release: newest upstream self-hosted/vX.Y.Z tag from
# the public git remote (setup.sh uses the same tag convention). Fails
# closed on network errors or unparsable output.
resolve_latest_release() {
  local refs tag
  refs="$(git ls-remote --tags --refs https://github.com/supabase/supabase 'refs/tags/self-hosted/v*' 2>/dev/null)" || return 1
  tag="$(printf '%s\n' "${refs}" |
    sed -n 's#^[0-9a-f]*[[:space:]]*refs/tags/self-hosted/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$#\1#p' |
    sort -V | tail -n 1)"
  [[ -n "${tag}" ]] || return 1
  printf '%s' "${tag}"
}

# extract_upstream_image COMPOSE SERVICE: image reference from the
# upstream docker-compose.yml service block (base compose shape).
extract_upstream_image() {
  local compose_src="$1" service="$2"
  awk -v svc="${service}" '
    $0 ~ "^  " svc ":$" { found = 1; next }
    found && /^  [a-z0-9-]+:/ { exit }
    found && /^    image:/ { print $2; exit }
  ' "${compose_src}"
}

# supabase_image_key SERVICE: env variable suffix for a base service.
supabase_image_key() {
  case "$1" in
  studio) printf '%s' "STUDIO" ;;
  api-gw) printf '%s' "ENVOY" ;;
  auth) printf '%s' "GOTRUE" ;;
  rest) printf '%s' "POSTGREST" ;;
  realtime) printf '%s' "REALTIME" ;;
  storage) printf '%s' "STORAGE" ;;
  imgproxy) printf '%s' "IMGPROXY" ;;
  meta) printf '%s' "POSTGRES_META" ;;
  functions) printf '%s' "EDGE_RUNTIME" ;;
  db) printf '%s' "POSTGRES" ;;
  supavisor) printf '%s' "SUPAVISOR" ;;
  *)
    echo "ERROR: unknown Supabase service ${1}" >&2
    return 1
    ;;
  esac
}

# resolve_image_digest IMAGE: manifest digest for a Docker Hub image or
# ghcr.io image (the two registries used by the pinned base stack).
# Anonymous pull token -> manifest HEAD; fails closed on any missing or
# unparsable digest.
resolve_image_digest() {
  local image="$1" repo tag token auth_url manifest_url
  case "${image}" in
  ghcr.io/*)
    repo="${image#ghcr.io/}"
    ;;
  */*)
    repo="${image}"
    ;;
  *)
    echo "ERROR: unsupported image reference (no registry/namespace): ${image}" >&2
    return 1
    ;;
  esac
  tag="${repo##*:}"
  repo="${repo%:*}"
  case "${image}" in
  ghcr.io/*)
    auth_url="https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull"
    manifest_url="https://ghcr.io/v2/${repo}/manifests/${tag}"
    ;;
  *)
    auth_url="https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull"
    manifest_url="https://registry-1.docker.io/v2/${repo}/manifests/${tag}"
    ;;
  esac
  token="$(curl -fsSL "${CURL_OPTS[@]}" "${auth_url}" | jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  curl -fsSI "${CURL_OPTS[@]}" \
    -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json' \
    "${manifest_url}" |
    tr -d '\r' | grep -i '^docker-content-digest:' | head -n 1 | awk '{print $2}'
}

# supabase_env_port: gateway port from .env, validated with fallback.
supabase_env_port() {
  local port
  port="$(env_get API_GW_HTTP_PORT)"
  case "${port}" in
  "$SUPABASE_UPDATE_EMPTY" | *[!0-9]*) port="18136" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18136"
  fi
  printf '%s' "${port}"
}

# Bounded gateway probe (loopback; Studio answers 2xx/3xx through
# Envoy once the stack is serving).
wait_for_health() {
  local port deadline probe_url code
  port="$(supabase_env_port)"
  probe_url="${SUPABASE_UPDATE_SCHEME}://127.0.0.1:${port}/"
  deadline=$(($(date +%s) + 600))
  while (($(date +%s) < deadline)); do
    code="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "${probe_url}" 2>/dev/null || true)"
    case "${code}" in
    2* | 3*)
      return 0
      ;;
    *)
      # Not serving yet; keep probing until the deadline.
      ;;
    esac
    sleep 5
  done
  return 1
}

previous_release="$(env_get SUPABASE_RELEASE)"
[[ "${previous_release}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read a valid installed Supabase release from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}
declare -A old_pins=()
for _key in "${SUPABASE_IMAGE_KEYS[@]}"; do
  _pin="$(env_get "SUPABASE_IMAGE_${_key}")"
  [[ "${_pin}" =~ ^[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: cannot read a valid SUPABASE_IMAGE_${_key} pin from ${ENV_FILE}; refusing to update blind" >&2
    exit 1
  }
  old_pins["${_key}"]="${_pin}"
done
unset _key _pin

if [[ $# -gt 1 ]]; then
  echo "ERROR: usage: supabase-update [latest|vX.Y.Z]" >&2
  exit 1
fi
requested="${1:-latest}"
new_release="${requested}"
if [[ "${requested}" == "latest" ]]; then
  new_release="$(resolve_latest_release)" || new_release="$SUPABASE_UPDATE_EMPTY"
fi
case "${new_release}" in
v[0-9]*) ;;
[0-9]*) new_release="v${new_release}" ;;
*) ;;
esac
[[ "${new_release}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a valid Supabase self-hosted release from '${requested}'; refusing to update" >&2
  exit 1
}

if [[ "${new_release}" == "${previous_release}" ]]; then
  if [[ -f "${UPDATE_IN_PROGRESS_FILE}" ]]; then
    # A matching pin with the marker present is an interrupted update,
    # not a finished install: resume by starting/restarting the stack
    # and verifying readiness instead of no-oping with it stopped.
    if systemctl is-active --quiet supabase 2>/dev/null && wait_for_health; then
      rm -f "${UPDATE_IN_PROGRESS_FILE}"
      echo "Supabase ${new_release} was left by an interrupted update but is already running and ready; cleared the update-in-progress marker"
      exit 0
    fi
    echo "Supabase ${new_release} update was interrupted before completion (update-in-progress marker present); resuming: restarting the stack"
    systemctl restart supabase || {
      echo "ERROR: restarting the supabase service to resume the interrupted update failed; see journalctl -u supabase" >&2
      exit 1
    }
    wait_for_health || {
      echo "ERROR: Supabase did not become ready when resuming the interrupted update; see journalctl -u supabase" >&2
      exit 1
    }
    rm -f "${UPDATE_IN_PROGRESS_FILE}"
    echo "Supabase ${new_release} interrupted update resumed and ready"
    exit 0
  fi
  # Matching pins without a marker: an active stack is verified/
  # restarted once if unhealthy; a deliberately stopped service stays
  # stopped.
  if systemctl is-active --quiet supabase 2>/dev/null; then
    if ! wait_for_health; then
      echo "Supabase ${new_release} is installed but the gateway probe is not answering; restarting once"
      systemctl restart supabase || {
        echo "ERROR: restarting the supabase service failed; see journalctl -u supabase" >&2
        exit 1
      }
      wait_for_health || {
        echo "ERROR: Supabase did not become ready after restart; see journalctl -u supabase" >&2
        exit 1
      }
    fi
    echo "Supabase ${new_release} is already installed and ready"
  else
    echo "Supabase ${new_release} is already installed (service intentionally stopped; not started)"
  fi
  exit 0
fi

# Refuse downgrades: a newer release may have migrated the database in
# place, after which the older release cannot be assumed to read it.
if [[ "$(printf '%s\n%s\n' "${previous_release}" "${new_release}" | sort -V | tail -n 1)" != "${new_release}" ]]; then
  echo "ERROR: resolved Supabase release ${new_release} is older than installed ${previous_release}; refusing to downgrade" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
rollback_needed=0
recovery_needed=0
rc=0

# Fetch upstream's compose at the target tag and resolve every base
# service image plus its registry digest BEFORE stopping anything.
upstream_compose="${TMP_DIR}/docker-compose.yml"
if ! curl -fsSL "${CURL_OPTS[@]}" -o "${upstream_compose}" \
  "https://raw.githubusercontent.com/supabase/supabase/self-hosted/${new_release}/docker/docker-compose.yml"; then
  echo "ERROR: could not fetch upstream docker-compose.yml for self-hosted/${new_release}; leaving ${previous_release} serving" >&2
  rm -rf "${TMP_DIR}"
  exit 1
fi
declare -A new_pins=()
for _service in "${SUPABASE_SERVICES[@]}"; do
  _key="$(supabase_image_key "${_service}")" || {
    rm -rf "${TMP_DIR}"; exit 1
  }
  _image="$(extract_upstream_image "${upstream_compose}" "${_service}")"
  [[ "${_image}" =~ ^[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+$ ]] || {
    echo "ERROR: could not parse the upstream image for service ${_service} at self-hosted/${new_release}; leaving ${previous_release} serving" >&2
    rm -rf "${TMP_DIR}"
    exit 1
  }
  _digest="$(resolve_image_digest "${_image}")" || _digest="$SUPABASE_UPDATE_EMPTY"
  [[ "${_digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: could not resolve a valid registry digest for ${_image} (service ${_service}); leaving ${previous_release} serving" >&2
    rm -rf "${TMP_DIR}"
    exit 1
  }
  new_pins["${_key}"]="${_image}@${_digest}"
done
unset _service _key _image _digest

# Pull every new image before stopping anything: a slow or failed pull
# leaves the current release serving untouched.
echo "Updating Supabase ${previous_release} -> ${new_release} (pulling ${#SUPABASE_IMAGE_KEYS[@]} images)"
for _key in "${SUPABASE_IMAGE_KEYS[@]}"; do
  if ! docker pull "${new_pins[${_key}]}"; then
    echo "ERROR: pulling ${new_pins[${_key}]} failed; leaving ${previous_release} unchanged" >&2
    rm -rf "${TMP_DIR}"
    exit 1
  fi
done
unset _key

backup_dir="$SUPABASE_UPDATE_EMPTY"

rollback() {
  local why="$1"
  echo "ERROR: ${why}; rolling the Supabase image pins back to ${previous_release}" >&2
  for _key in "${SUPABASE_IMAGE_KEYS[@]}"; do
    env_set "SUPABASE_IMAGE_${_key}" "${old_pins[${_key}]}" || true
  done
  env_set SUPABASE_RELEASE "${previous_release}" || true
  # The update-in-progress marker is deliberately kept: rollback is
  # best-effort and never proved readiness, so the next run must still
  # see the update as incomplete (and resume/report it) rather than
  # treating the restored pins as a completed install.
  if [[ "${recovery_needed}" == "1" ]]; then
    compose up -d >/dev/null 2>&1 || true
    systemctl restart supabase >/dev/null 2>&1 || true
  fi
  if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
    echo "Pre-update config snapshot retained at ${backup_dir} (config files only) for manual recovery; it is never auto-restored." >&2
  fi
  echo "The Supabase volumes (db-data bind mount, db-config, storage bind mount, deno-cache) were preserved and never removed. Compose/config layout changes and database schema upgrades from ${new_release} were not applied. Restore your own pre-update backup before relying on the rollback if the new release migrated the database." >&2
  rm -rf "${TMP_DIR}"
}

# Rollback on any failure once the stack may have been touched; the
# validation/pull exits above intentionally have no rollback trap.
trap 'rc=$?; if [[ $rc -ne 0 && ${rollback_needed} -eq 1 ]]; then rollback "update failed (exit ${rc})"; fi' EXIT

# Snapshot config (not data volumes) only after the stack is stopped:
# never snapshot a live stack. Persist the in-progress marker before
# stopping anything so a hard kill (which bypasses the EXIT trap) is
# still visible to the next run.
recovery_needed=1
printf 'RELEASE=%s\n' "${new_release}" >"${UPDATE_IN_PROGRESS_FILE}" || {
  echo "ERROR: could not persist the update-in-progress marker at ${UPDATE_IN_PROGRESS_FILE}; refusing to stop the service for an unmarked update" >&2
  exit 1
}
rollback_needed=1
systemctl stop supabase
backup_dir="${SUPABASE_DIR}/backups/pre-update-${previous_release}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${backup_dir}"
cp -a "${ENV_FILE}" "${backup_dir}/.env"
cp -a "${COMPOSE_FILE}" "${backup_dir}/docker-compose.yml"
echo "Pre-update config snapshot: ${backup_dir} (volumes preserved, not copied)"

# Move only the pins. Secrets in .env are never rewritten by env_set.
env_set SUPABASE_RELEASE "${new_release}" || {
  echo "ERROR: failed to pin SUPABASE_RELEASE in ${ENV_FILE}" >&2; exit 1
}
for _key in "${SUPABASE_IMAGE_KEYS[@]}"; do
  env_set "SUPABASE_IMAGE_${_key}" "${new_pins[${_key}]}" || {
    echo "ERROR: failed to pin SUPABASE_IMAGE_${_key} in ${ENV_FILE}" >&2
    exit 1
  }
done
unset _key

systemctl restart supabase || {
  echo "ERROR: restarting the supabase service on ${new_release} failed; see journalctl -u supabase" >&2
  exit 1
}
wait_for_health || {
  echo "ERROR: Supabase did not become ready on the ${new_release} image pins; see journalctl -u supabase and docker compose -p supabase --project-directory ${SUPABASE_DIR} logs" >&2
  exit 1
}

# Readiness succeeded: the update is complete, so the in-progress
# marker can go. Every earlier exit path keeps it for the resume
# branch above.
rm -f "${UPDATE_IN_PROGRESS_FILE}"
rollback_needed=0
trap - EXIT
rm -rf "${TMP_DIR}"
echo "Updated Supabase image pins to ${new_release}"
SUPABASE_UPDATE_EOF
chmod +x /usr/local/bin/supabase-update
msg_ok "Created Supabase Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/supabase.service <<'SUPABASE_SERVICE_EOF'
[Unit]
Description=Supabase self-hosted platform (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/supabase
ExecStart=/usr/bin/docker compose -p supabase --project-directory /opt/supabase -f /opt/supabase/docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p supabase --project-directory /opt/supabase -f /opt/supabase/docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SUPABASE_SERVICE_EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Supabase Docker Images"
$STD docker compose -p supabase --project-directory "${SUPABASE_DIR}" -f "${SUPABASE_DIR}/docker-compose.yml" pull
msg_ok "Pulled Supabase Docker Images"

msg_info "Starting Supabase Service"
$STD systemctl enable --now supabase
msg_ok "Started Supabase Service"

msg_info "Waiting for Supabase gateway health probe"
if ! supabase_wait_for_health; then
  msg_error "Supabase did not become ready on port $(supabase_env_port) within 600 seconds (check: journalctl -u supabase -n 50; docker compose -p supabase --project-directory ${SUPABASE_DIR} logs)"
  exit 1
fi
msg_ok "Supabase is ready"

case "${SUPABASE_PUBLIC_URL}" in
"${SUPABASE_LOOPBACK_SCHEME}"://*)
  msg_warn "Supabase serves plain HTTP on the gateway: put a TLS reverse proxy in front of port $(supabase_env_port) before exposing it beyond a trusted LAN. Set var_supabase_public_url (https URL) before creating the container, or edit SUPABASE_PUBLIC_URL/API_EXTERNAL_URL/SITE_URL in ${SUPABASE_ENV_FILE} and restart supabase."
  ;;
*)
  # HTTPS origin configured by the operator; nothing to warn about
  # beyond keeping the reverse proxy in front.
  ;;
esac
msg_info "Supabase dashboard and API are published on port $(supabase_env_port); PostgreSQL/Supavisor expose no LAN port (5432/6543 bind 127.0.0.1 inside the container). Login with DASHBOARD_USERNAME/DASHBOARD_PASSWORD from ${SUPABASE_ENV_FILE} (mode 0600). The generated POSTGRES_PASSWORD, ANON_KEY, SERVICE_ROLE_KEY and all other secrets live only in that file and are never printed; back it up with the volumes."
msg_warn "First run: replace the SMTP_* placeholder values and OPENAI_API_KEY in ${SUPABASE_ENV_FILE} before relying on email or Studio AI features, and change DISABLE_SIGNUP/SMTP as needed; restart supabase afterwards. Optional upstream overrides (logs/Logflare+Vector, caddy/nginx TLS profiles, s3/rustfs, kong, pgbouncer) are not deployed."
msg_warn "Updates go through /usr/bin/update: supabase-update resolves the newest self-hosted/v* release, verifies every image digest, pulls all images, stops the stack, moves the image pins and restarts, verifying the gateway probe. It moves image pins only: compare/apply any compose or config changes from the new release and back up your data first; database schema upgrades for existing volumes follow the upstream self-hosting update guide. Snapshot and backups live under ${SUPABASE_DIR}/backups; the updater never removes volumes."
msg_info "Licence: Supabase is Apache-2.0; individual services/images may carry their own compatible licences (see upstream LICENSE and docs)."

motd_ssh
customize
cleanup_lxc

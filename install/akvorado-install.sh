#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/akvorado/akvorado

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream releases (verified against the published release digests):
# - Akvorado v2026.12.0 single binary carrying all four components
#   (orchestrator/inlet/outlet/console), as documented at
#   https://www.akvorado.net/docs/install
# - Apache Kafka 4.3.2, the version upstream's docker/versions.yml pins
AKVORADO_VERSION="2026.12.0"
AKVORADO_SHA256_AMD64="125188d64c4753b76ff890bbe25a78b257ecae74f6d359b26467381d30e87959"
AKVORADO_SHA256_ARM64="ea7824d6526ffec37c30a00f7cd12bf4c68a9bb170ce6595ccedd478d63df365"

KAFKA_VERSION="4.3.2"
KAFKA_SHA256="023a48609152d9ca621709448e2db71ca080b96258447a7d39d2798c262a8526"

case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64)
  AKVORADO_ARCH="amd64"
  AKVORADO_SHA256="$AKVORADO_SHA256_AMD64"
  ;;
arm64)
  AKVORADO_ARCH="arm64"
  AKVORADO_SHA256="$AKVORADO_SHA256_ARM64"
  ;;
*)
  msg_error "Unsupported architecture: $(dpkg --print-architecture 2>/dev/null || uname -m)"
  exit 1
  ;;
esac

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Bounded readiness probes. The TCP probe uses a subshell so the test
# connection is closed immediately; the HTTP probe accepts any HTTP
# response (the orchestrator/console root paths are not health endpoints).
wait_for_tcp_port() {
  local port="$1"
  local deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

wait_for_http_port() {
  local port="$1"
  local deadline=$((SECONDS + 60))
  local code=""
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg
msg_ok "Installed Dependencies"

# Kafka needs a JVM (17+); setup_java is the core helper (see install/signoz-install.sh).
JAVA_VERSION="21" setup_java

msg_info "Installing ClickHouse"
# Same apt repository setup as install/signoz-install.sh. ClickHouse listens
# on loopback by default, which is all the single-host layout below needs:
# nothing else in this container is reachable from outside except the
# Akvorado console (8080) and the flow/BMP listeners.
curl -fsSL "${CURL_HTTPS_OPTS[@]}" "https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key" | gpg --dearmor -o /usr/share/keyrings/clickhouse-keyring.gpg
cat <<EOF >/etc/apt/sources.list.d/clickhouse.sources
Types: deb
URIs: https://packages.clickhouse.com/deb
Suites: stable
Components: main
Architectures: $(arch_resolve)
Signed-By: /usr/share/keyrings/clickhouse-keyring.gpg
EOF
apt_update_safe
export DEBIAN_FRONTEND=noninteractive
$STD apt-get install -y clickhouse-server clickhouse-client
$STD systemctl enable -q --now clickhouse-server
msg_info "Waiting for ClickHouse to become healthy"
if ! wait_for_http_port 8123; then
  msg_error "ClickHouse did not become healthy within 60 seconds. Check: journalctl -u clickhouse-server"
  exit 1
fi
msg_ok "Installed ClickHouse"

msg_info "Installing Kafka ${KAFKA_VERSION}"
KAFKA_TARBALL="kafka_2.13-${KAFKA_VERSION}.tgz"
KAFKA_URL="https://dlcdn.apache.org/kafka/${KAFKA_VERSION}/${KAFKA_TARBALL}"
KAFKA_TMP="$(mktemp -d)"
# No EXIT trap here: catch_errors already installed the core on_exit
# handler, which writes the .done marker a detached install waits for.
# Replacing it (and then clearing it) would break that reporting, so
# every failure branch below cleans up its temp directory explicitly.
if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "${KAFKA_TMP}/${KAFKA_TARBALL}" "$KAFKA_URL"; then
  msg_error "Download of ${KAFKA_TARBALL} failed; refusing to install"
  rm -rf "$KAFKA_TMP"
  exit 1
fi
if ! echo "${KAFKA_SHA256}  ${KAFKA_TMP}/${KAFKA_TARBALL}" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for ${KAFKA_TARBALL}; refusing to install"
  rm -rf "$KAFKA_TMP"
  exit 1
fi
msg_ok "Verified Kafka package checksum"
mkdir -p /opt/kafka
if ! $STD tar -xzf "${KAFKA_TMP}/${KAFKA_TARBALL}" -C /opt/kafka --strip-components=1; then
  msg_error "Extraction of ${KAFKA_TARBALL} failed; refusing to install"
  rm -rf "$KAFKA_TMP"
  exit 1
fi
rm -rf "$KAFKA_TMP"
msg_ok "Installed Kafka ${KAFKA_VERSION}"

msg_info "Creating Kafka User and Directories"
if ! id kafka >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin kafka
fi
mkdir -p /etc/kafka /var/lib/kafka/data
chown -R kafka:kafka /var/lib/kafka
chmod 750 /var/lib/kafka
msg_ok "Created Kafka User and Directories"

# Single-node KRaft broker, loopback only: the Akvorado inlet/outlet and
# orchestrator all run in this container. This mirrors the KRaft settings
# of upstream's docker/docker-compose.yml (single broker+controller).
if [[ ! -f /etc/kafka/server.properties ]]; then
  msg_info "Writing Kafka configuration"
  cat <<'EOF' >/etc/kafka/server.properties
# Single-node KRaft configuration for the local Akvorado stack.
# Mirrors upstream docker/docker-compose.yml, bound to loopback.
process.roles=broker,controller
node.id=1
controller.quorum.voters=1@127.0.0.1:9093
listeners=PLAINTEXT://127.0.0.1:9092,CONTROLLER://127.0.0.1:9093
inter.broker.listener.name=PLAINTEXT
advertised.listeners=PLAINTEXT://127.0.0.1:9092
controller.listener.names=CONTROLLER
listener.security.protocol.map=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT
num.partitions=1
offsets.topic.replication.factor=1
transaction.state.log.replication.factor=1
transaction.state.log.min.isr=1
share.coordinator.state.topic.replication.factor=1
log.dirs=/var/lib/kafka/data
EOF
  chown root:kafka /etc/kafka/server.properties
  chmod 640 /etc/kafka/server.properties
  msg_ok "Wrote Kafka configuration to /etc/kafka/server.properties"
fi

# Format the KRaft storage exactly once. meta.properties is the marker the
# broker itself writes; a reinstall must never reformat live data.
if [[ ! -f /var/lib/kafka/data/meta.properties ]]; then
  msg_info "Formatting Kafka storage (KRaft)"
  KAFKA_CLUSTER_ID="$(runuser -u kafka -- /opt/kafka/bin/kafka-storage.sh random-uuid)"
  if [[ -z "$KAFKA_CLUSTER_ID" ]]; then
    msg_error "Failed to generate a Kafka cluster ID; refusing to start Kafka"
    exit 1
  fi
  if ! runuser -u kafka -- /opt/kafka/bin/kafka-storage.sh format --ignore-formatted -t "$KAFKA_CLUSTER_ID" -c /etc/kafka/server.properties >/dev/null 2>&1; then
    msg_error "Kafka storage format failed. Check: journalctl -u kafka (not created yet)"
    exit 1
  fi
  msg_ok "Formatted Kafka storage"
fi

msg_info "Creating Kafka Service"
KAFKA_JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v java)")")")"
cat <<EOF >/etc/systemd/system/kafka.service
[Unit]
Description=Apache Kafka broker (KRaft, single-node, for Akvorado)
Documentation=https://kafka.apache.org/documentation/
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=kafka
Group=kafka
Environment=JAVA_HOME=${KAFKA_JAVA_HOME}
ExecStart=/opt/kafka/bin/kafka-server-start.sh /etc/kafka/server.properties
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/var/lib/kafka

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now kafka
msg_info "Waiting for Kafka to become healthy"
if ! wait_for_tcp_port 9092; then
  msg_error "Kafka did not become healthy within 60 seconds. Check: journalctl -u kafka"
  exit 1
fi
msg_ok "Kafka is healthy"

msg_info "Installing Akvorado ${AKVORADO_VERSION}"
AKVORADO_BIN="akvorado-${AKVORADO_ARCH}"
AKVORADO_URL="https://github.com/akvorado/akvorado/releases/download/v${AKVORADO_VERSION}/${AKVORADO_BIN}"
AKVORADO_TMP="$(mktemp -d)"
if ! $STD curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "${AKVORADO_TMP}/akvorado" "$AKVORADO_URL"; then
  msg_error "Download of ${AKVORADO_BIN} failed; refusing to install"
  rm -rf "$AKVORADO_TMP"
  exit 1
fi
if ! echo "${AKVORADO_SHA256}  ${AKVORADO_TMP}/akvorado" | sha256sum -c - >/dev/null 2>&1; then
  msg_error "Checksum verification failed for ${AKVORADO_BIN}; refusing to install"
  rm -rf "$AKVORADO_TMP"
  exit 1
fi
msg_ok "Verified Akvorado binary checksum"
chmod 755 "${AKVORADO_TMP}/akvorado"
# Rename-over swap (never truncate a running executable in place).
install -m 0755 "${AKVORADO_TMP}/akvorado" "/usr/local/bin/.akvorado.new.$$"
mv -f "/usr/local/bin/.akvorado.new.$$" /usr/local/bin/akvorado
rm -rf "$AKVORADO_TMP"
msg_ok "Installed Akvorado ${AKVORADO_VERSION}"

msg_info "Creating Akvorado User and Directories"
if ! id akvorado >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin akvorado
fi
mkdir -p /etc/akvorado /var/lib/akvorado /usr/share/GeoIP
chown akvorado:akvorado /var/lib/akvorado
chmod 750 /etc/akvorado /var/lib/akvorado
msg_ok "Created Akvorado User and Directories"

# Single-host configuration, following upstream's config/akvorado.yaml +
# config/inlet.yaml + config/outlet.yaml + config/console.yaml layout,
# with service hostnames replaced by loopback addresses. The Docker setup
# runs each component in its own container, so all four default to :8080;
# on one host the (unauthenticated, secret-bearing) orchestrator API and
# the inlet/outlet HTTP endpoints are pinned to loopback ports and only
# the console keeps the public :8080. File permissions are 0640
# root:akvorado because it may later hold Kafka/ClickHouse credentials.
if [[ ! -f /etc/akvorado/akvorado.yaml ]]; then
  msg_info "Writing Akvorado configuration"
  cat <<'EOF' >/etc/akvorado/akvorado.yaml
# Akvorado configuration. Reference: https://www.akvorado.net/docs/configuration
# Validate after edits with:
#   akvorado orchestrator /etc/akvorado/akvorado.yaml --dump --check
# Then restart the orchestrator; inlet/outlet/console refetch their
# configuration from it automatically:
#   systemctl restart akvorado-orchestrator
#
# Single-host layout:
# - orchestrator: loopback-only config API on 127.0.0.1:18080 (upstream
#   Docker Compose likewise only exposes its private 8080 on loopback)
# - console: web UI on :8080
# - inlet/outlet: loopback-only HTTP on 127.0.0.1:18082 / 127.0.0.1:18083
http:
  listen: 127.0.0.1:18080

kafka:
  topic: flows
  brokers:
    - 127.0.0.1:9092
  topic-configuration:
    num-partitions: 8
    replication-factor: 1
    config-entries:
      segment.bytes: 1073741824
      retention.ms: 86400000 # 1 day
      cleanup.policy: delete
      compression.type: producer

clickhousedb:
  servers:
    - 127.0.0.1:9000

clickhouse:
  orchestrator-url: http://127.0.0.1:18080
  prometheus-endpoint: /metrics

inlet:
  http:
    listen: 127.0.0.1:18082
  flow:
    inputs:
      - type: udp
        decoder: netflow
        listen: :2055
        workers: 4
        receive-buffer: 212992
      - type: udp
        decoder: netflow
        listen: :4739
        workers: 4
        receive-buffer: 212992
      - type: udp
        decoder: sflow
        listen: :6343
        workers: 4
        receive-buffer: 212992

outlet:
  http:
    listen: 127.0.0.1:18083
  geoip:
    optional: true
    asn-database:
      - /usr/share/GeoIP/asn.mmdb
    geo-database:
      - /usr/share/GeoIP/country.mmdb
  networks:
    networks:
      192.0.2.0/24:
        name: ipv4-customers
        role: customers
      203.0.113.0/24:
        name: ipv4-servers
        role: servers
      2a01:db8:cafe:1::/64:
        name: ipv6-customers
        role: customers
      2a01:db8:cafe:2::/64:
        name: ipv6-servers
        role: servers
    network-sources: []
  metadata:
    providers:
      - type: snmp
        credentials:
          ::/0:
            communities: public
  routing:
    provider:
      type: bmp
      receive-buffer: 212992
  core:
    exporter-classifiers:
      - ClassifySiteRegex(Exporter.Name, "^([^-]+)-", "$1")
      - ClassifyRegion("europe")
      - ClassifyTenant("acme")
      - ClassifyRole("edge")
    interface-classifiers:
      - |
        ClassifyConnectivityRegex(Interface.Description, "^(?i)(transit|pni|ppni|ix):? ", "$1") &&
        ClassifyProviderRegex(Interface.Description, "^\\S+?\\s(\\S+)", "$1") &&
        ClassifyExternal()
      - ClassifyInternal()

console:
  http:
    listen: :8080
EOF
  chown root:akvorado /etc/akvorado/akvorado.yaml
  chmod 640 /etc/akvorado/akvorado.yaml
  msg_ok "Wrote Akvorado configuration to /etc/akvorado/akvorado.yaml"
fi

msg_info "Validating Akvorado Configuration"
if ! /usr/local/bin/akvorado orchestrator /etc/akvorado/akvorado.yaml --check >/dev/null 2>&1; then
  msg_error "Akvorado configuration is invalid. Dump details with: akvorado orchestrator /etc/akvorado/akvorado.yaml --dump --check"
  exit 1
fi
msg_ok "Akvorado configuration is valid"

msg_info "Creating Akvorado Services"
cat <<'EOF' >/etc/systemd/system/akvorado-orchestrator.service
[Unit]
Description=Akvorado orchestrator (configuration and ClickHouse migrations)
Documentation=https://www.akvorado.net/docs/
Wants=network-online.target kafka.service clickhouse-server.service
After=network-online.target kafka.service clickhouse-server.service

[Service]
Type=simple
User=akvorado
Group=akvorado
ExecStart=/usr/local/bin/akvorado orchestrator /etc/akvorado/akvorado.yaml
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/akvorado-inlet.service
[Unit]
Description=Akvorado inlet (NetFlow/IPFIX/sFlow receiver)
Documentation=https://www.akvorado.net/docs/
Wants=network-online.target kafka.service akvorado-orchestrator.service
After=network-online.target kafka.service akvorado-orchestrator.service

[Service]
Type=simple
User=akvorado
Group=akvorado
ExecStart=/usr/local/bin/akvorado inlet http://127.0.0.1:18080
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/akvorado-outlet.service
[Unit]
Description=Akvorado outlet (enrichment, Kafka to ClickHouse)
Documentation=https://www.akvorado.net/docs/
Wants=network-online.target kafka.service clickhouse-server.service akvorado-orchestrator.service
After=network-online.target kafka.service clickhouse-server.service akvorado-orchestrator.service

[Service]
Type=simple
User=akvorado
Group=akvorado
Environment=AKVORADO_CFG_OUTLET_METADATA_CACHEPERSISTFILE=/var/lib/akvorado/metadata.cache
Environment=AKVORADO_CFG_OUTLET_FLOW_STATEPERSISTFILE=/var/lib/akvorado/flow.state
ExecStart=/usr/local/bin/akvorado outlet http://127.0.0.1:18080
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/var/lib/akvorado

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' >/etc/systemd/system/akvorado-console.service
[Unit]
Description=Akvorado console (web UI)
Documentation=https://www.akvorado.net/docs/
Wants=network-online.target clickhouse-server.service akvorado-orchestrator.service
After=network-online.target clickhouse-server.service akvorado-orchestrator.service

[Service]
Type=simple
User=akvorado
Group=akvorado
Environment=AKVORADO_CFG_CONSOLE_DATABASE_DSN=/var/lib/akvorado/console.sqlite
ExecStart=/usr/local/bin/akvorado console http://127.0.0.1:18080
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/var/lib/akvorado

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created Akvorado Services"

msg_info "Starting Akvorado Orchestrator"
$STD systemctl enable -q --now akvorado-orchestrator
if ! wait_for_tcp_port 18080; then
  msg_error "Akvorado orchestrator did not become healthy within 60 seconds. Check: journalctl -u akvorado-orchestrator"
  exit 1
fi
msg_ok "Akvorado orchestrator is healthy"

msg_info "Starting Akvorado Inlet, Outlet and Console"
$STD systemctl enable -q --now akvorado-inlet akvorado-outlet akvorado-console
if ! wait_for_http_port 8080; then
  msg_error "Akvorado console did not become healthy within 60 seconds. Check: journalctl -u akvorado-console -u akvorado-inlet -u akvorado-outlet"
  exit 1
fi
msg_ok "Akvorado console is healthy (${LOCAL_IP}:8080)"

motd_ssh
customize
cleanup_lxc

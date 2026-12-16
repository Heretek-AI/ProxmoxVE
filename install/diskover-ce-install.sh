#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/diskoverdata/diskover-community

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Diskover CE settings. All values can be preset for unattended installs.
#   DISKOVER_VERSION    Tap package version (default: 2.3.5, the version
#                       pinned by homebrew-tap pkg/packages.json and
#                       its formula; "latest" is refused because the
#                       per-package release manifest is releases-shaped
#                       and cannot resolve latest).
#   DISKOVER_HOST       Listen address written to DISKOVER_CE_HOST
#                       (default: var_diskover_ce_host from the ct
#                       script, else 127.0.0.1, the tap formula service
#                       bind). The PHP built-in server speaks plain HTTP;
#                       set 0.0.0.0 or a LAN address only behind a TLS
#                       reverse proxy on a trusted network.
#   DISKOVER_PORT       Listen port (default: var_diskover_ce_port from
#                       the ct script, else 18140, the tap registry port;
#                       upstream's nginx sample uses 8000).
#   ES_HEAP             Elasticsearch JVM heap size written to
#                       /etc/elasticsearch/jvm.options.d/heap.options
#                       (default: 1g, sized for the 4 GiB LXC default).
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes for
#                       this package).
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package diskover-ce-latest rolling release).
# The tap package is a self-locating launcher plus the upstream Python
# indexer source, PHP diskover-web source/vendor tree and pinned Python
# wheel closure. Elasticsearch 8.x is provisioned in this container as
# a single-node loopback instance (upstream requires 8.x; the formula
# does not bundle it), and PHP 8 CLI with sqlite3/curl plus Python 3 are
# installed for the launcher. Diskover CE needs no generated application
# secret: upstream seeds the fixed web login diskover/darkdata in the
# SQLite database on first request and the operator must change it
# immediately. The mode-0600 env file holds non-secret bind/state/ES
# settings and is preserved across installs and updates.
DISKOVER_VERSION="${DISKOVER_VERSION:-2.3.5}"
DISKOVER_HOST="${DISKOVER_HOST:-${var_diskover_ce_host:-127.0.0.1}}"
DISKOVER_PORT="${DISKOVER_PORT:-${var_diskover_ce_port:-18140}}"
ES_HEAP="${ES_HEAP:-1g}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable per-service env file and state root outside the versioned tap
# keg, so updates never orphan the SQLite database. The env file is
# mode 0600 even though it carries no generated secret.
DISKOVER_CE_ENV_FILE="/opt/diskover-ce/diskover-ce.env"
DISKOVER_CE_VAR_DIR="/opt/diskover-ce/var/diskover-ce"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
diskover_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

diskover_port_normalize() {
  local port="$1"
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]]; then
    return 1
  fi
  # Force base 10 so leading zeroes are not parsed as octal.
  port=$((10#$port))
  if ((port < 1 || port > 65535)); then
    return 1
  fi
  printf '%s\n' "$port"
}

diskover_port_valid() {
  diskover_port_normalize "$1" >/dev/null
}

diskover_version_valid() {
  local version="$1"
  if [[ "$version" == "latest" ]]; then
    return 1
  fi
  if [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ && "$version" != *".."* ]]; then
    return 0
  fi
  return 1
}

if ! diskover_port_valid "$DISKOVER_PORT"; then
  msg_error "Invalid DISKOVER_PORT value: $DISKOVER_PORT (expected an integer 1-65535)"
  exit 1
fi
DISKOVER_PORT="$(diskover_port_normalize "$DISKOVER_PORT")"
if ! diskover_host_valid "$DISKOVER_HOST"; then
  msg_error "Invalid DISKOVER_HOST value: $DISKOVER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! diskover_version_valid "$DISKOVER_VERSION"; then
  msg_error "Invalid DISKOVER_VERSION value: $DISKOVER_VERSION (expected an exact version such as 2.3.5)"
  exit 1
fi
DISKOVER_CE_DEFAULT_HOST="$DISKOVER_HOST"
DISKOVER_CE_DEFAULT_PORT="$DISKOVER_PORT"

# Read one KEY from the per-service env file without printing values to
# the terminal or executing the file as shell code. Callers pass only the
# fixed non-secret key names below. Surrounding whitespace and matching
# single/double quotes are stripped to match systemd EnvironmentFile
# parsing; the last assignment wins.
diskover_ce_env_value() {
  local key="$1" line value=""
  if [[ ! -r "$DISKOVER_CE_ENV_FILE" ]]; then
    return 0
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=(.*)$ ]]; then
      value="${BASH_REMATCH[1]}"
    fi
  done <"$DISKOVER_CE_ENV_FILE"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  case "$value" in
  \"*\")
    value="${value#\"}"
    value="${value%\"}"
    ;;
  \'*\')
    value="${value#\'}"
    value="${value%\'}"
    ;;
  *)
    ;;
  esac
  printf '%s\n' "$value"
}

# HOST/PORT from the env file (operator-editable after install),
# falling back to the validated install-time values.
diskover_ce_config_host() {
  local host=""
  if [[ -s "$DISKOVER_CE_ENV_FILE" ]]; then
    host="$(diskover_ce_env_value DISKOVER_CE_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9._-]*)
    host="$DISKOVER_CE_DEFAULT_HOST"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$host"
}

diskover_ce_config_port() {
  local port=""
  if [[ -s "$DISKOVER_CE_ENV_FILE" ]]; then
    port="$(diskover_ce_env_value DISKOVER_CE_PORT)"
  fi
  if ! port="$(diskover_port_normalize "$port")"; then
    port="$DISKOVER_CE_DEFAULT_PORT"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
diskover_ce_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

# One bounded probe of the login page: diskover-web answers GET
# /login.php with HTTP 200 and a page containing "diskover ce" once the
# PHP built-in server is up (the page does not require Elasticsearch).
diskover_ce_health_once() {
  local probe_url="$1" probe code body
  probe="$(curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 -w '\n%{http_code}' "$probe_url" 2>/dev/null || true)"
  code="${probe##*$'\n'}"
  body="${probe%$'\n'*}"
  body="${body//$'\n'/}"
  [[ "$code" == "200" && "$body" == *"diskover ce"* ]]
}

diskover_ce_wait_for_site() {
  local host port probe_host deadline probe_url
  host="$(diskover_ce_config_host)"
  port="$(diskover_ce_config_port)"
  probe_host="$(diskover_ce_probe_host "$host")"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/login.php"
    ;;
  *)
    probe_url="${probe_host}:${port}/login.php"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if diskover_ce_health_once "$probe_url"; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Seed the editable per-service env file once. Prefer an existing file
# untouched (preserves operator edits across reinstalls) and only enforce
# its owner-only mode; no application secret is generated.
diskover_seed_env() {
  local env_file="$1" host="$2" port="$3" var_dir="$4"
  mkdir -p "$(dirname -- "$env_file")" "$var_dir"
  chmod 700 "$(dirname -- "$env_file")" "$var_dir"
  if [[ -e "$env_file" ]]; then
    chmod 600 "$env_file"
    return 0
  fi
  (
    umask 077
    {
      printf '# Diskover CE service environment (systemd EnvironmentFile, mode 0600).\n'
      printf '# Upstream seeds the fixed web login diskover/darkdata in the SQLite\n'
      printf '# database on first request; change it immediately in Settings.\n'
      printf '# Bind/state/Elasticsearch settings live here; no generated application secret.\n'
      printf '# Apply edits with: systemctl restart diskover-ce\n'
      printf 'DISKOVER_CE_HOST=%s\n' "$host"
      printf 'DISKOVER_CE_PORT=%s\n' "$port"
      printf 'DISKOVER_CE_VAR=%s\n' "$var_dir"
      printf 'DATABASE=%s/db/diskoverdb.sqlite3\n' "$var_dir"
      printf 'ES_HOST=127.0.0.1\n'
      printf 'ES_PORT=9200\n'
      printf 'TZ=UTC\n'
    } >"$env_file"
  )
  chmod 600 "$env_file"
}

# Roll the tap package back, relink the launcher, restart the previous
# version, and probe it when an update fails after the current swap.
diskover_ce_rollback_and_probe() {
  if tap_pkg_rollback diskover-ce; then
    ln -sf /opt/diskover-ce/current/bin/diskover-ce /usr/local/bin/diskover-ce
    systemctl restart diskover-ce || true
    if diskover_ce_wait_for_site; then
      msg_error "Rolled back to the previous Diskover CE version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the /login.php probe; check journalctl -u diskover-ce"
    fi
  else
    msg_error "Rollback failed; check journalctl -u diskover-ce"
  fi
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  gnupg \
  jq \
  openssl \
  php-cli \
  php-curl \
  php-mbstring \
  php-sqlite3 \
  php-xml \
  python3 \
  zstd
msg_ok "Installed Dependencies"

for diskover_php_ext in sqlite3 curl; do
  if ! php -m 2>/dev/null | grep -qi "^${diskover_php_ext}$"; then
    msg_error "PHP extension ${diskover_php_ext} is missing; diskover-web requires PHP 8 with sqlite3 and curl."
    exit 1
  fi
done
unset diskover_php_ext

msg_info "Installing Elasticsearch 8.x"
setup_deb822_repo \
  "elasticsearch" \
  "https://artifacts.elastic.co/GPG-KEY-elasticsearch" \
  "https://artifacts.elastic.co/packages/8.x/apt" \
  "stable" \
  "main"
$STD apt install -y elasticsearch
msg_ok "Installed Elasticsearch 8.x"

msg_info "Configuring Elasticsearch"
mkdir -p /var/lib/elasticsearch /var/log/elasticsearch
chown -R elasticsearch:elasticsearch /var/lib/elasticsearch /var/log/elasticsearch
cat <<EOF >/etc/elasticsearch/elasticsearch.yml
cluster.name: diskover
node.name: diskover-node-1
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch
network.host: 127.0.0.1
http.port: 9200
discovery.type: single-node
xpack.security.enabled: false
xpack.security.enrollment.enabled: false
xpack.ml.enabled: false
EOF
cat <<EOF >/etc/elasticsearch/jvm.options.d/heap.options
-Xms${ES_HEAP}
-Xmx${ES_HEAP}
EOF
cat <<EOF >/etc/security/limits.d/elasticsearch.conf
elasticsearch soft nofile 65535
elasticsearch hard nofile 65535
elasticsearch soft memlock unlimited
elasticsearch hard memlock unlimited
EOF
systemctl enable -q --now elasticsearch
msg_ok "Configured Elasticsearch"

msg_info "Waiting for Elasticsearch"
es_deadline=$((SECONDS + 120))
es_ready=0
while ((SECONDS < es_deadline)); do
  if curl -sS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 http://127.0.0.1:9200/_cluster/health 2>/dev/null | grep -q '"status"'; then
    es_ready=1
    break
  fi
  sleep 2
done
if [[ "$es_ready" != "1" ]]; then
  msg_error "Elasticsearch did not become ready on 127.0.0.1:9200; check journalctl -u elasticsearch"
  exit 1
fi
msg_ok "Elasticsearch ready"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (diskover-ce-latest / diskover-ce-<version>, never the
# repository-wide latest), so point tap-pkg at the rolling tag unless
# the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset
# value. The rolling release's manifest lists the exact pinned version
# artifact diskover-ce-${DISKOVER_VERSION}-linux-x86_64.tar.zst.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/diskover-ce-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Diskover CE from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest (releases/2.3.5/linux-x86_64), so "latest" fails closed.
# Keep the pin in step with homebrew-tap pkg/packages.json.
if ! tap_pkg_install diskover-ce "$DISKOVER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of diskover-ce failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=diskover-ce); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/diskover-ce/current/bin/diskover-ce ]]; then
  msg_error "Tap package activated but /opt/diskover-ce/current/bin/diskover-ce is missing or not executable."
  exit 1
fi
ln -sf /opt/diskover-ce/current/bin/diskover-ce /usr/local/bin/diskover-ce
msg_ok "Installed Diskover CE from the tap ($(diskover-ce --version 2>/dev/null || printf 'version probe failed'))"

# The launcher embeds its PHP runtime path. In the standalone package
# that is relocated to "php" from PATH; an absolute path that does not
# exist here means the package was not relocated for standalone hosts.
# Fail closed instead of writing a service that cannot start.
diskover_ce_launcher_php="$(sed -n 's/^DISKOVER_CE_PHP="\(.*\)"$/\1/p' "$(readlink -f /opt/diskover-ce/current/bin/diskover-ce)" | head -n 1)"
case "$diskover_ce_launcher_php" in
/*)
  if [[ ! -x "$diskover_ce_launcher_php" ]]; then
    msg_error "Diskover CE launcher points at nonexistent PHP runtime ${diskover_ce_launcher_php}; refusing to enable a dead service."
    exit 1
  fi
  ;;
php | "")
  if [[ -z "$diskover_ce_launcher_php" ]]; then
    msg_error "Diskover CE launcher is missing DISKOVER_CE_PHP; refusing to enable a dead service."
    exit 1
  fi
  if ! command -v php >/dev/null 2>&1; then
    msg_error "Diskover CE launcher PHP runtime 'php' is not on PATH."
    exit 1
  fi
  ;;
*)
  if ! command -v "$diskover_ce_launcher_php" >/dev/null 2>&1; then
    msg_error "Diskover CE launcher PHP runtime '${diskover_ce_launcher_php}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset diskover_ce_launcher_php

msg_info "Seeding Diskover CE service environment"
if [[ -s "$DISKOVER_CE_ENV_FILE" ]]; then
  msg_info "Existing ${DISKOVER_CE_ENV_FILE} preserved; settings not regenerated"
fi
diskover_seed_env "$DISKOVER_CE_ENV_FILE" "$DISKOVER_HOST" "$DISKOVER_PORT" "$DISKOVER_CE_VAR_DIR"
msg_ok "Seeded ${DISKOVER_CE_ENV_FILE} (mode 0600; no generated application secret)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/diskover-ce.service
[Unit]
Description=Diskover CE web UI (PHP built-in server)
After=network-online.target elasticsearch.service
Wants=network-online.target elasticsearch.service

[Service]
Type=simple
EnvironmentFile=${DISKOVER_CE_ENV_FILE}
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/diskover-ce serve
WorkingDirectory=/opt/diskover-ce
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q diskover-ce
systemctl restart diskover-ce
msg_ok "Created Service"

msg_info "Waiting for Diskover CE login page probe"
if ! diskover_ce_wait_for_site; then
  msg_error "Diskover CE did not pass the /login.php probe within 120 seconds on $(diskover_ce_config_host):$(diskover_ce_config_port). Check: journalctl -u diskover-ce"
  exit 1
fi
msg_ok "Diskover CE login page probe passed"

case "$(diskover_ce_config_host)" in
127.* | localhost)
  msg_info "Note: Diskover CE binds loopback ($(diskover_ce_config_host):$(diskover_ce_config_port)) in plain HTTP. For LAN or public use set DISKOVER_CE_HOST/DISKOVER_CE_PORT in ${DISKOVER_CE_ENV_FILE}, put a TLS reverse proxy in front (the packaged PHP built-in server has no TLS listener configured), and restart: systemctl restart diskover-ce."
  ;;
*)
  msg_info "Warning: Diskover CE binds $(diskover_ce_config_host):$(diskover_ce_config_port) in plain HTTP (the packaged PHP built-in server has no TLS listener configured). Do not expose it raw to the internet; front it with a TLS reverse proxy and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: Elasticsearch 8.x runs in this container on loopback 127.0.0.1:9200 with xpack.security disabled (upstream's local single-node config; data in /var/lib/elasticsearch, heap ${ES_HEAP} in /etc/elasticsearch/jvm.options.d/heap.options). For an external or shared cluster set ES_HOST/ES_PORT/ES_USER/ES_PASS/ES_HTTPS/ES_SSLVERIFICATION in ${DISKOVER_CE_ENV_FILE} or in the web UI Settings, and enable Elasticsearch TLS/authentication on that cluster."
msg_info "Note: Upstream seeds the fixed default web login diskover/darkdata on first request; change it immediately after first login under Settings -> Profile -> Change Password. The SQLite config/user database lives at ${DISKOVER_CE_VAR_DIR}/db/diskoverdb.sqlite3 (mode 0600, outside the versioned keg) together with ${DISKOVER_CE_ENV_FILE}."
msg_info "Note: Scans are one-shot CLI jobs, not a daemon: schedule 'diskover-ce scan' with cron or a systemd timer (for example 'diskover-ce scan -i diskover-test /path/to/crawl'). Updates use /usr/bin/update with tap_pkg_update pinned to the exact version ${DISKOVER_VERSION} because the per-package diskover-ce-latest release ships a releases-shaped manifest (latest resolution fails closed)."

motd_ssh
customize
cleanup_lxc

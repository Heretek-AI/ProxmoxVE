#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://peergos.org/ | Server: https://github.com/Peergos/Peergos

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Peergos settings. All values can be preset for unattended installs.
#   PEERGOS_VERSION     Release version to install (default: latest,
#                       or an exact version such as 1.46.0)
#   PEERGOS_PORT        Listen port (default: 18023; upstream's default
#                       is 8000). The service always binds the loopback
#                       NAME localhost (see the probe note below), never
#                       an IP literal.
# Installs upstream's fat Peergos.jar directly from Peergos/web-ui
# GitHub Releases plus the launcher wrapper at /usr/local/bin/peergos.
# Temurin JDK 25 is provisioned via setup_java (Adoptium repo) and
# verified before the service is enabled. Nothing is seeded: the daemon
# generates its config file (with the server identity keys), SQLite
# stores and local blockstore inside PEERGOS_PATH on first start.
PEERGOS_VERSION="${PEERGOS_VERSION:-latest}"
PEERGOS_PORT="${PEERGOS_PORT:-18023}"
PEERGOS_REPO="Peergos/web-ui"
PEERGOS_JAR="/opt/peergos/share/peergos/Peergos.jar"
PEERGOS_VERSION_FILE="/opt/peergos/.version"
PEERGOS_DATA_DIR="/opt/peergos/var/peergos"

case "$PEERGOS_PORT" in
*[!0-9]* | '')
  msg_error "Invalid PEERGOS_PORT value: $PEERGOS_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((PEERGOS_PORT < 1 || PEERGOS_PORT > 65535)); then
  msg_error "PEERGOS_PORT out of range (1-65535): $PEERGOS_PORT"
  exit 1
fi
if [[ "$PEERGOS_VERSION" != "latest" && (! "$PEERGOS_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PEERGOS_VERSION" == *".."*) ]]; then
  msg_error "Invalid PEERGOS_VERSION value: $PEERGOS_VERSION"
  exit 1
fi

# Major version of the java on PATH (empty when java is missing or
# unparseable). OpenJDK prints e.g. openjdk version "25.0.1".
peergos_java_major() {
  java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

# Bounded web UI probe: the daemon answers GET / with HTTP 200 once
# it is serving. The probe MUST use the name localhost, never the
# IP literal 127.0.0.1: upstream's web handler treats an IP-literal
# host as a domain name and serves the UI from a sandbox subpath
# that 404s at the root, so the service binds -listen-host localhost
# and the probe matches it.
peergos_wait_for_ui() {
  local deadline code
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s --proto '=http' --proto-redir '=http' -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://localhost:${PEERGOS_PORT}/" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  unzip
msg_ok "Installed Dependencies"

msg_info "Installing Java 25 (Temurin JDK)"
JAVA_VERSION="25" setup_java
peergos_major="$(peergos_java_major)"
if [[ -z "$peergos_major" ]] || ((peergos_major < 25)); then
  msg_error "Peergos requires Java 25 or newer on PATH (found: ${peergos_major:-none}); refusing to enable a service the jar would reject."
  exit 1
fi
msg_ok "Installed Java 25 (java -version major ${peergos_major})"
unset peergos_major

msg_info "Downloading Peergos release from GitHub"
if [[ "$PEERGOS_VERSION" == "latest" ]]; then
  peergos_api_url="https://api.github.com/repos/${PEERGOS_REPO}/releases/latest"
else
  peergos_api_url="https://api.github.com/repos/${PEERGOS_REPO}/releases/tags/v${PEERGOS_VERSION#v}"
fi
peergos_release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 30 "$peergos_api_url")"
peergos_resolved_tag="$(printf '%s' "$peergos_release_json" | jq -r '.tag_name // empty')"
peergos_resolved_ver="${peergos_resolved_tag#v}"
peergos_jar_url="$(printf '%s' "$peergos_release_json" | jq -r '.assets[] | select(.name == "Peergos.jar") | .browser_download_url' | head -n 1)"
peergos_jar_sha256="$(printf '%s' "$peergos_release_json" | jq -r '.assets[] | select(.name == "Peergos.jar") | .digest // empty' | head -n 1)"
if [[ -z "$peergos_resolved_ver" || -z "$peergos_jar_url" ]]; then
  msg_error "Failed to resolve Peergos.jar from ${peergos_api_url}"
  exit 1
fi
mkdir -p "$(dirname "$PEERGOS_JAR")" /opt/peergos/var
peergos_tmp_jar="$(mktemp /tmp/peergos-jar.XXXXXX)"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 10 --max-time 300 -o "$peergos_tmp_jar" "$peergos_jar_url"; then
  rm -f "$peergos_tmp_jar"
  msg_error "Failed to download Peergos.jar from ${peergos_jar_url}"
  exit 1
fi
if [[ "$peergos_jar_sha256" == sha256:* ]]; then
  peergos_expected_hex="${peergos_jar_sha256#sha256:}"
  if ! printf '%s  %s\n' "$peergos_expected_hex" "$peergos_tmp_jar" | sha256sum -c --status; then
    rm -f "$peergos_tmp_jar"
    msg_error "SHA-256 verification failed for downloaded Peergos.jar"
    exit 1
  fi
  unset peergos_expected_hex
fi
if ! unzip -p "$peergos_tmp_jar" META-INF/MANIFEST.MF >/dev/null 2>&1; then
  rm -f "$peergos_tmp_jar"
  msg_error "Downloaded Peergos.jar is not a valid archive"
  exit 1
fi
mv -f "$peergos_tmp_jar" "$PEERGOS_JAR"
chmod 0644 "$PEERGOS_JAR"
printf '%s\n' "$peergos_resolved_ver" >"$PEERGOS_VERSION_FILE"
unset peergos_api_url peergos_release_json peergos_resolved_tag peergos_jar_url peergos_jar_sha256 peergos_tmp_jar
msg_ok "Downloaded Peergos v${peergos_resolved_ver}"
unset peergos_resolved_ver

msg_info "Creating Peergos launcher"
cat <<'LAUNCHER_EOF' >/usr/local/bin/peergos
#!/usr/bin/env bash
set -euo pipefail
PEERGOS_JAVA="${PEERGOS_JAVA:-java}"
PEERGOS_ROOT="/opt/peergos"
exec "$PEERGOS_JAVA" --enable-native-access=ALL-UNNAMED -jar "$PEERGOS_ROOT/share/peergos/Peergos.jar" "$@"
LAUNCHER_EOF
chmod 0755 /usr/local/bin/peergos
peergos_version_probe="$(PEERGOS_PATH="$PEERGOS_DATA_DIR" peergos version 2>/dev/null || true)"
msg_ok "Created Peergos launcher${peergos_version_probe:+ (${peergos_version_probe})}"
unset peergos_version_probe

msg_info "Creating Peergos data directory"
mkdir -p "$PEERGOS_DATA_DIR"
chmod 700 "$PEERGOS_DATA_DIR"
msg_ok "Created data directory (daemon generates config and stores on first start; nothing is seeded)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/peergos.service
[Unit]
Description=Peergos peer-to-peer encrypted file storage server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=PEERGOS_PATH=${PEERGOS_DATA_DIR}
ExecStart=/usr/local/bin/peergos daemon -port ${PEERGOS_PORT} -listen-host localhost -useIPFS false -generate-token true
WorkingDirectory=/opt/peergos/var
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q peergos
systemctl restart peergos
msg_ok "Created Service"

msg_info "Waiting for Peergos web UI probe"
if ! peergos_wait_for_ui; then
  msg_error "Peergos did not pass the web UI probe (http://localhost:${PEERGOS_PORT}/ expected HTTP 200) within 120 seconds. Check: journalctl -u peergos"
  exit 1
fi
msg_ok "Peergos web UI probe passed"

msg_info "Note: first sign-up needs a single-use token. -generate-token true prints a signup URL with a fresh token on every start: read it with 'journalctl -u peergos'. Mint more tokens with: PEERGOS_PATH=${PEERGOS_DATA_DIR} peergos quota token create (new users get the upstream default 1 GiB quota)."
msg_info "Note: the service binds the loopback name localhost:${PEERGOS_PORT} by default and speaks plain HTTP with no TLS listener. For internet use, keep the loopback bind, put a TLS reverse proxy in front of http://localhost:${PEERGOS_PORT}/, and add '-public-domain <domain> -public-server true' to ExecStart in /etc/systemd/system/peergos.service, then: systemctl daemon-reload && systemctl restart peergos. Do not expose the port raw; CLI flags in the unit win over the generated config file."
msg_info "Note: -useIPFS false stores blocks on the local disk blockstore under ${PEERGOS_DATA_DIR}/.ipfs instead of an external IPFS node. Back up ${PEERGOS_DATA_DIR} (generated config, identity keys and stores) as a whole."

motd_ssh
customize
cleanup_lxc

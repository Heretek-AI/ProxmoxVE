#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bayang/jelu

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Web UI port (must match frontend/public/json/jelu.json interface_port)
# and a single empty-string value reused below instead of repeating the
# empty-string literal. The service itself serves plain HTTP, so the
# loopback health probe below uses a scheme-less TCP connect.
JELU_PORT="11111"
JELU_EMPTY=""

# Read the configured SERVER_PORT from the env file (the single source
# of truth an operator may edit), falling back to JELU_PORT when the
# value is missing or not numeric.
function jelu_configured_port() {
  local configured="${JELU_EMPTY}"
  if [[ -f /opt/jelu/jelu.env ]]; then
    configured="$(grep -E '^SERVER_PORT=' /opt/jelu/jelu.env 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
  fi
  if [[ "${configured}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "${configured}"
  else
    printf '%s\n' "${JELU_PORT}"
  fi
}

# Bounded wait until the web UI accepts TCP connections on loopback.
# Returns non-zero only when the deadline passes.
function jelu_wait_for_port() {
  local port
  port="$(jelu_configured_port)"
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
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
  jq
msg_ok "Installed Dependencies"

# Jelu is a Kotlin/Spring Boot fat jar built with jvmToolchain(17)
# (upstream build.gradle.kts; the Docker image runs eclipse-temurin:17-jre).
JAVA_VERSION="17" setup_java

msg_info "Creating Jelu Updater"
cat <<'EOF' >/usr/local/bin/jelu-update
#!/usr/bin/env bash
# Downloads the official Jelu fat jar (jelu-<version>.jar from bayang/jelu
# GitHub releases), verifies its SHA-256 digest from the release asset
# metadata, and swaps it into /opt/jelu/jelu.jar. The env file and the
# data under /var/lib/jelu are preserved across the swap.
# Usage: jelu-update [latest | vX.Y.Z]
set -euo pipefail

# Single empty-string value reused below, plus the default web UI port
# (must match SERVER_PORT in /opt/jelu/jelu.env). Defined here as well
# as in the installer: this heredoc body runs as a standalone script
# under set -u, so it cannot borrow the installer's variables.
JELU_EMPTY=""
JELU_PORT="11111"

jelu_configured_port() {
  local configured="${JELU_EMPTY}"
  if [[ -f /opt/jelu/jelu.env ]]; then
    configured="$(grep -E '^SERVER_PORT=' /opt/jelu/jelu.env 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
  fi
  if [[ "${configured}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "${configured}"
  else
    printf '%s\n' "${JELU_PORT}"
  fi
}

jelu_wait_for_port() {
  local port
  port="$(jelu_configured_port)"
  local deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  api_url="https://api.github.com/repos/bayang/jelu/releases/latest"
  tag="${JELU_EMPTY}"
else
  tag="v${requested#v}"
  api_url="https://api.github.com/repos/bayang/jelu/releases/tags/${tag}"
fi

tmpdir="$(mktemp -d)"
stopped_service="${JELU_EMPTY}"

cleanup_updater() {
  if [[ -n "${stopped_service}" ]]; then
    systemctl start jelu 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_updater EXIT

# Upstream publishes no checksum file; the single release asset carries a
# sha256 digest in the API metadata (verified live for v0.90.5:
# jelu-0.90.5.jar =
# da84690155c9b8f1258efdf62e27fa46bb370924d6cdd3f75e93b94ea061ea1b).
# Fail closed when no digest can be resolved, except for v0.90.5, which
# falls back to the digest recorded above (the asset name for that release
# is likewise recorded). For "latest" the tag is then recovered from the
# releases/latest redirect, so unauthenticated API rate limiting (HTTP
# 403) still resolves v0.90.5 without ever installing an unverified jar;
# any other release requires the API digest.
release_json="${JELU_EMPTY}"
if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 60 "${api_url}" 2>/dev/null)"; then
  release_json="${JELU_EMPTY}"
fi
asset_line="${JELU_EMPTY}"
if [[ -n "${release_json}" ]]; then
  asset_line="$(printf '%s' "${release_json}" | jq -r '
    .assets[]
    | select(.name | startswith("jelu-") and endswith(".jar"))
    | [.name, .browser_download_url, (.digest // "missing")] | @tsv' 2>/dev/null || true)"
fi
if [[ -z "${tag}" && -n "${release_json}" ]]; then
  tag="$(printf '%s' "${release_json}" | jq -r '.tag_name // empty' 2>/dev/null || true)"
fi
if [[ -z "${tag}" ]]; then
  tag="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 60 \
    https://github.com/bayang/jelu/releases/latest 2>/dev/null |
    grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
fi
case "${asset_line}" in
*$'\n'*)
  echo "ERROR: expected exactly one Jelu release asset, found several; refusing to continue" >&2
  exit 1
  ;;
*) ;;
esac
if [[ "${asset_line}" != *$'\t'* && "${tag}" == "v0.90.5" ]]; then
  asset_line="$(printf 'jelu-0.90.5.jar\thttps://github.com/bayang/jelu/releases/download/v0.90.5/jelu-0.90.5.jar\tsha256:da84690155c9b8f1258efdf62e27fa46bb370924d6cdd3f75e93b94ea061ea1b')"
fi
[[ "${asset_line}" == *$'\t'* ]] || {
  echo "ERROR: could not resolve a Jelu release asset from ${api_url}; refusing to continue" >&2
  exit 1
}
IFS=$'\t' read -r asset asset_url asset_digest <<<"${asset_line}"
expected="${asset_digest#sha256:}"
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Jelu release tag: ${tag}" >&2
  exit 1
}
[[ "${asset}" =~ ^jelu-[0-9]+\.[0-9]+\.[0-9]+\.jar$ ]] || {
  echo "ERROR: unexpected Jelu asset name: ${asset}" >&2
  exit 1
}
asset_version="${asset#jelu-}"
asset_version="${asset_version%.jar}"
[[ "v${asset_version}" == "${tag}" ]] || {
  echo "ERROR: Jelu asset ${asset} does not match release tag ${tag}; refusing to continue" >&2
  exit 1
}
[[ "${asset_url}" == https://github.com/bayang/jelu/releases/download/* ]] || {
  echo "ERROR: unexpected Jelu download URL: ${asset_url}" >&2
  exit 1
}
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for ${asset}; refusing to install unverified" >&2
  exit 1
}

current_version="${JELU_EMPTY}"
if [[ -f /opt/jelu/version && -f /opt/jelu/jelu.jar ]]; then
  current_version="$(cat /opt/jelu/version)"
fi
if [[ -n "${current_version}" && "${current_version}" == "${asset_version}" ]]; then
  echo "Jelu ${asset_version} is already installed; nothing to do"
  exit 0
fi

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 600 "${asset_url}" -o "${tmpdir}/${asset}"
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

# A jar is a zip archive (PK signature). Verify the layout before touching
# the live jar, so a malformed download can never replace a working one.
[[ "$(head -c 2 "${tmpdir}/${asset}" | od -An -tx1 | tr -d ' \n')" == "504b" ]] || {
  echo "ERROR: ${asset} is not a zip/jar archive; refusing to deploy" >&2
  exit 1
}

mkdir -p /opt/jelu
if systemctl is-active --quiet jelu 2>/dev/null; then
  stopped_service="jelu"
  systemctl stop jelu
fi

cp "${tmpdir}/${asset}" /opt/jelu/.jelu.jar.new
mv /opt/jelu/.jelu.jar.new /opt/jelu/jelu.jar
if id jelu >/dev/null 2>&1; then
  chown jelu:jelu /opt/jelu/jelu.jar
fi
chmod 644 /opt/jelu/jelu.jar
printf '%s\n' "${asset_version}" >/opt/jelu/version

# Restart only when this swap stopped the service, then report success
# only once the web UI port accepts connections again: a bare start
# cannot prove the new jar survived its first run (a crash-looping unit
# still starts cleanly), so gate on the listening port with a bounded
# wait and surface the journal tail when the deadline passes.
restarted="${JELU_EMPTY}"
if [[ -n "${stopped_service}" ]]; then
  systemctl start jelu
  stopped_service="${JELU_EMPTY}"
  restarted="1"
fi
if [[ "${restarted}" == "1" ]] && ! jelu_wait_for_port; then
  echo "ERROR: Jelu did not become healthy within 120 seconds after update; check: journalctl -u jelu -n 50" >&2
  journalctl -u jelu --no-pager -n 50 >&2 || true
  exit 1
fi
echo "Installed Jelu ${asset_version}"
EOF
chmod +x /usr/local/bin/jelu-update
msg_ok "Created Jelu Updater"

msg_info "Setting Up Jelu User and Directories"
id jelu >/dev/null 2>&1 || $STD useradd --system --user-group --home-dir /var/lib/jelu --shell /usr/sbin/nologin jelu
mkdir -p /opt/jelu /var/lib/jelu/database /var/lib/jelu/files/images /var/lib/jelu/files/imports /var/lib/jelu/logs
chown -R jelu:jelu /var/lib/jelu
msg_ok "Set Up Jelu User and Directories"

msg_info "Creating Jelu Environment"
# Configuration follows the upstream docs (bayang.github.io/jelu-web):
# JELU_DATABASE_PATH, JELU_FILES_IMAGES and JELU_FILES_IMPORTS are the
# documented env vars; SERVER_PORT defaults to upstream's 11111 and is
# pinned here so the port does not drift with upstream defaults.
if [[ ! -f /opt/jelu/jelu.env ]]; then
  cat <<'EOF' >/opt/jelu/jelu.env
JELU_DATABASE_PATH=/var/lib/jelu/database/
JELU_FILES_IMAGES=/var/lib/jelu/files/images/
JELU_FILES_IMPORTS=/var/lib/jelu/files/imports/
SERVER_PORT=11111
# Optional: path to calibre's fetch-ebook-metadata binary, only needed for
# calibre-backed automatic metadata search. This installer does not bundle
# calibre; manual import and the other metadata providers work without it.
#JELU_METADATA_CALIBRE_PATH=/usr/bin/fetch-ebook-metadata
EOF
  chown jelu:jelu /opt/jelu/jelu.env
  chmod 600 /opt/jelu/jelu.env
fi
msg_ok "Created Jelu Environment"

# setup_java registers `java` via update-alternatives; resolve the real
# path now so the unit ExecStart is explicit and stable.
JAVA_BIN="$(command -v java || true)"
if [[ -z "${JAVA_BIN}" || ! -x "${JAVA_BIN}" ]]; then
  msg_error "java binary not found after installing Java via setup_java; refusing to write service."
  exit 1
fi

msg_info "Creating Jelu Service"
# WorkingDirectory and HOME are the writable state directory, not the
# jar directory: under ProtectSystem=strict, /opt/jelu is read-only, so
# any relative-path write at first start (application log file, Spring
# Boot logs directory, database or image paths resolved from the
# working directory) would fail and the process would exit before ever
# binding its port. The jar is referenced by absolute path, so it does
# not need to be the working directory.
cat <<EOF >/etc/systemd/system/jelu.service
[Unit]
Description=Jelu Book Tracker
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=jelu
Group=jelu
Environment=HOME=/var/lib/jelu
WorkingDirectory=/var/lib/jelu
EnvironmentFile=/opt/jelu/jelu.env
ExecStart=${JAVA_BIN} -jar /opt/jelu/jelu.jar
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/lib/jelu

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Jelu Service"

msg_info "Installing Jelu"
$STD /usr/local/bin/jelu-update latest
msg_ok "Installed Jelu"

msg_info "Enabling Jelu Service"
$STD systemctl daemon-reload
$STD systemctl enable -q --now jelu
msg_info "Waiting for Jelu to become healthy"
# enable --now and an immediate is-active check only prove that systemd
# forked the JVM: a Spring Boot fat jar needs far longer than that to
# finish starting and bind its port, and a crash-looping unit still
# reports active between restarts. Gate success on the loopback port
# accepting connections (bounded wait) and surface the journal tail
# when the deadline passes instead of reporting a false success.
if ! jelu_wait_for_port; then
  msg_error "Jelu did not become healthy within 120 seconds on port $(jelu_configured_port). Recent service log:"
  journalctl -u jelu --no-pager -n 50 2>/dev/null || true
  exit 1
fi
msg_ok "Started Jelu Service"

motd_ssh
customize
cleanup_lxc

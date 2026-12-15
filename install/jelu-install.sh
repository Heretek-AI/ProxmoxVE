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

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  api_url="https://api.github.com/repos/bayang/jelu/releases/latest"
  tag=""
else
  tag="v${requested#v}"
  api_url="https://api.github.com/repos/bayang/jelu/releases/tags/${tag}"
fi

tmpdir="$(mktemp -d)"
stopped_service=""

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
release_json=""
if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 60 "${api_url}" 2>/dev/null)"; then
  release_json=""
fi
asset_line=""
if [[ -n "${release_json}" ]]; then
  asset_line="$(printf '%s' "${release_json}" | jq -r '
    .assets[]
    | select(.name | startswith("jelu-") and endswith(".jar"))
    | [.name, .browser_download_url, (.digest // "")] | @tsv' 2>/dev/null || true)"
  if [[ -z "${tag}" && -n "${release_json}" ]]; then
    tag="$(printf '%s' "${release_json}" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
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

if [[ -f /opt/jelu/version && -f /opt/jelu/jelu.jar ]]; then
  current_version="$(cat /opt/jelu/version)"
  if [[ "${current_version}" == "${asset_version}" ]]; then
    echo "Jelu ${asset_version} is already installed; nothing to do"
    exit 0
  fi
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

if [[ -n "${stopped_service}" ]]; then
  systemctl start jelu
  stopped_service=""
fi
echo "Installed Jelu ${asset_version}"
EOF
chmod +x /usr/local/bin/jelu-update
msg_ok "Created Jelu Updater"

msg_info "Setting Up Jelu User and Directories"
id jelu >/dev/null 2>&1 || $STD useradd --system --user-group --home-dir /var/lib/jelu --shell /usr/sbin/nologin jelu
mkdir -p /opt/jelu /var/lib/jelu/database /var/lib/jelu/files/images /var/lib/jelu/files/imports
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

msg_info "Creating Jelu Service"
cat <<EOF >/etc/systemd/system/jelu.service
[Unit]
Description=Jelu Book Tracker
After=network.target

[Service]
Type=simple
User=jelu
Group=jelu
WorkingDirectory=/opt/jelu
EnvironmentFile=/opt/jelu/jelu.env
ExecStart=/usr/bin/java -jar /opt/jelu/jelu.jar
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
if ! systemctl is-active --quiet jelu; then
  msg_error "Jelu failed to start; check: journalctl -u jelu"
  exit 1
fi
msg_ok "Started Jelu Service"

motd_ssh
customize
cleanup_lxc

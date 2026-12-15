#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/airdcpp-web/airdcpp-webclient

# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

readonly CURL_HTTPS_PROTO="=https"

APP_DIR="/opt/airdcpp"
DATA_DIR="/var/lib/airdcpp"
CONFIG_DIR="${DATA_DIR}/config"
# Pinned upstream portable Linux build. Upstream documents the portable
# binaries as the Linux install (airdcpp-web.github.io docs: unpack the
# archive and run ./airdcppd); the third-party Docker image wraps this
# same tarball, but nested Docker inside an LXC is impractical, so this
# installer runs the tarball natively under systemd. The Windows
# desktop application is a separate GUI build and is not installed.
# Upstream publishes no checksum file for the tarball, so the SHA256
# below pins the exact archive this installer was verified against;
# moves to a newer release must bump this pin in the repository and
# propagate it to existing containers (see ct/airdcpp.sh).
AIRDCPP_VERSION="2.14.0"
AIRDCPP_TARBALL="airdcpp_${AIRDCPP_VERSION}_webui-${AIRDCPP_VERSION}_64-bit_portable.tar.gz"
AIRDCPP_TARBALL_URL="https://web-builds.airdcpp.net/stable/${AIRDCPP_TARBALL}"
AIRDCPP_TARBALL_SHA256="fe89c40d1bbb11350e5e175f60ca9de325dbc6e5a778024429ba1bdf633bad1a"

# The pinned archive is the 64-bit build (SSE3 x86_64). Upstream also
# publishes 32-bit and armhf builds; neither is pinned here, so fail
# honestly on other architectures instead of installing the wrong tarball.
case "$(uname -m)" in
x86_64 | amd64) ;;
*)
  msg_error "AirDC++ installer here is x86_64-only (pinned 64-bit portable build); unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  nodejs \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating AirDC++ User"
if ! id airdcpp >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${DATA_DIR}" --shell /usr/sbin/nologin airdcpp
fi
install -d -m 0750 -o airdcpp -g airdcpp "${DATA_DIR}" "${CONFIG_DIR}" "${DATA_DIR}/Downloads" "${DATA_DIR}/Share"
msg_ok "Created AirDC++ User"

workdir="$(mktemp -d)"

msg_info "Downloading AirDC++ ${AIRDCPP_VERSION}"
if ! curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --retry 3 --connect-timeout 30 --max-time 900 -o "${workdir}/${AIRDCPP_TARBALL}" "${AIRDCPP_TARBALL_URL}"; then
  msg_error "Download of ${AIRDCPP_TARBALL} failed"
  rm -rf "${workdir}"
  exit 1
fi
msg_ok "Downloaded AirDC++ ${AIRDCPP_VERSION}"

msg_info "Verifying AirDC++ SHA256 checksum"
if ! printf '%s  %s\n' "${AIRDCPP_TARBALL_SHA256}" "${workdir}/${AIRDCPP_TARBALL}" | sha256sum -c --quiet -; then
  msg_error "SHA256 mismatch for ${AIRDCPP_TARBALL} - refusing to install"
  rm -rf "${workdir}"
  exit 1
fi
msg_ok "Verified AirDC++ SHA256 checksum"

msg_info "Installing AirDC++ ${AIRDCPP_VERSION}"
install -d -m 0755 "${APP_DIR}"
if ! tar -xzf "${workdir}/${AIRDCPP_TARBALL}" -C "${APP_DIR}" --strip-components=1; then
  msg_error "Failed to unpack ${AIRDCPP_TARBALL}"
  rm -rf "${workdir}"
  exit 1
fi
if [[ ! -x "${APP_DIR}/airdcppd" || ! -f "${APP_DIR}/web-resources/index.html" ]]; then
  msg_error "Unpacked AirDC++ tree is incomplete"
  rm -rf "${workdir}"
  exit 1
fi
version_output="$("${APP_DIR}/airdcppd" -v 2>/dev/null || true)"
if [[ "${version_output}" != *"${AIRDCPP_VERSION}"* ]]; then
  msg_error "Installed airdcppd does not report version ${AIRDCPP_VERSION} (${version_output})"
  rm -rf "${workdir}"
  exit 1
fi
printf '%s\n' "${AIRDCPP_VERSION}" >"${APP_DIR}/VERSION"
# The Docker image links the favicon into the web root; do the same
# here (first hashed favicon file wins).
favicon=""
for favicon in "${APP_DIR}/web-resources/images/"favicon.*.ico; do
  if [[ -f "${favicon}" ]]; then
    ln -sf "images/$(basename "${favicon}")" "${APP_DIR}/web-resources/favicon.ico"
  fi
  break
done
msg_ok "Installed AirDC++ ${AIRDCPP_VERSION}"

msg_info "Creating AirDC++ Configuration"
# Seed the client settings the way the Docker image does (download
# directory, empty share directory, fixed incoming ADC ports with
# connection autodetection off so the published ports stay stable),
# pointed at this layout. The app rewrites this file with its full
# settings schema on first start. Web ports 5600 (HTTP) and 5601
# (HTTPS, self-signed certificate generated on first start) are set
# by the upstream --configure wizard below, not by hand-editing the
# web-server.json schema here.
install -m 0644 -o airdcpp -g airdcpp /dev/null "${CONFIG_DIR}/DCPlusPlus.xml"
cat >"${CONFIG_DIR}/DCPlusPlus.xml" <<'EOF'
<DCPlusPlus>
	<Settings>
		<DownloadDirectory type="string">/var/lib/airdcpp/Downloads/</DownloadDirectory>
		<AutoDetectIncomingConnection type="int">0</AutoDetectIncomingConnection>
		<InPort type="int">21248</InPort>
		<UDPPort type="int">21248</UDPPort>
		<TLSPort type="int">21249</TLSPort>
	</Settings>
	<Share Token="0" Name="Default">
		<Directory Virtual="Share">/var/lib/airdcpp/Share/</Directory>
		<NoShare/>
	</Share>
</DCPlusPlus>
EOF
chown airdcpp:airdcpp "${CONFIG_DIR}/DCPlusPlus.xml"
msg_ok "Created AirDC++ Configuration"

msg_info "Creating AirDC++ Admin User"
# Upstream --configure prompts in order: HTTP port, HTTPS port, then
# (with no existing users) username, password, password again. Feed
# a guest-locally generated password through stdin and run it as the
# service user so every generated file is owned correctly. Never seed
# the Docker image default admin credential: its password is a known
# published value, and the hash stored by AirDC++ is a Tiger hash of
# the plaintext this wizard hashes for us.
airdcpp_password="$(openssl rand -hex 16)"
if [[ -z "${airdcpp_password}" ]]; then
  msg_error "Failed to generate AirDC++ web password"
  rm -rf "${workdir}"
  exit 1
fi
if ! printf '%s\n%s\n%s\n%s\n%s\n' "5600" "5601" "admin" "${airdcpp_password}" "${airdcpp_password}" |
  runuser -u airdcpp -- env HOME="${DATA_DIR}" "${APP_DIR}/airdcppd" -c="${CONFIG_DIR}" --configure >"${workdir}/configure.log" 2>&1; then
  msg_error "AirDC++ --configure failed; output follows"
  cat "${workdir}/configure.log" >&2
  rm -rf "${workdir}"
  exit 1
fi
if [[ ! -s "${CONFIG_DIR}/web-users.json" || ! -s "${CONFIG_DIR}/web-server.json" ]]; then
  msg_error "AirDC++ --configure did not write web configuration"
  rm -rf "${workdir}"
  exit 1
fi
chown -R airdcpp:airdcpp "${DATA_DIR}"
chmod 0600 "${CONFIG_DIR}/web-users.json"
msg_ok "Created AirDC++ Admin User"

msg_info "Creating Credentials File"
install -m 0600 /dev/null /root/airdcpp-credentials
cat <<EOF >/root/airdcpp-credentials
AirDC++ Credentials
===================
Web UI URL: <container-ip>:5600 (HTTP) or <container-ip>:5601 (HTTPS, self-signed)
Username: admin
Password: ${airdcpp_password}
Config: ${CONFIG_DIR} (DCPlusPlus.xml, web-server.json, web-users.json)

Rotate the password with: systemctl stop airdcpp, then run
runuser -u airdcpp -- /opt/airdcpp/airdcppd -c=/var/lib/airdcpp/config --add-user,
then: systemctl start airdcpp
EOF
chmod 0600 /root/airdcpp-credentials
msg_ok "Created Credentials File"

msg_info "Recording AirDC++ SHA256 Pin"
# The update path verifies newer tarballs against this pin; it lives
# outside the app tree so a code swap never touches it.
install -m 0600 -o root -g root /dev/null /root/.airdcpp-pin
printf '%s\n' "${AIRDCPP_TARBALL_SHA256}" >/root/.airdcpp-pin
chmod 0600 /root/.airdcpp-pin
msg_ok "Recorded AirDC++ SHA256 Pin"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/airdcpp.service
[Unit]
Description=AirDC++ Web Client
Documentation=https://airdcpp-web.github.io/docs/installation/linux-binaries.html
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=airdcpp
Group=airdcpp
WorkingDirectory=/opt/airdcpp
Environment=HOME=/var/lib/airdcpp
Environment=LANG=C.UTF-8
Environment=LC_ALL=C.UTF-8
ExecStart=/opt/airdcpp/airdcppd -c=/var/lib/airdcpp/config --web-resources=/opt/airdcpp/web-resources
Restart=on-failure
RestartSec=5
SyslogIdentifier=airdcppd
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectClock=yes
ProtectControlGroups=yes
ProtectHome=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/airdcpp
LockPersonality=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictRealtime=yes
RestrictSUIDSGID=yes
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now airdcpp
msg_ok "Created Service"

# Bounded web-UI probe: the root document only answers clients that
# send an Accept header for HTML (upstream FileServer behaviour), and
# the install is only done once the UI serves its title and the
# generated admin credential authenticates against the API
# (extensions endpoint returns an empty list). Probe URLs are
# scheme-less: curl defaults to plain HTTP on loopback.
msg_info "Checking AirDC++ Web UI"
airdcpp_ready=0
for attempt in $(seq 1 30); do
  if curl -fsSL -H "Accept: text/html" --max-time 3 "127.0.0.1:5600/" 2>/dev/null | grep -q "<title>AirDC++ Web Client</title>"; then
    airdcpp_ready=1
    break
  fi
  sleep 2
done
if [[ "${airdcpp_ready}" -ne 1 ]]; then
  msg_error "AirDC++ web UI did not answer on port 5600; check: journalctl -u airdcpp -f"
  rm -rf "${workdir}"
  exit 1
fi
if ! curl -fsSL -u "admin:${airdcpp_password}" --max-time 3 "127.0.0.1:5600/api/v1/extensions" >/dev/null 2>&1; then
  msg_error "AirDC++ API did not authenticate the generated admin user; check: journalctl -u airdcpp -f"
  rm -rf "${workdir}"
  exit 1
fi
msg_ok "AirDC++ Web UI responding on port 5600"
unset airdcpp_password
rm -rf "${workdir}"

motd_ssh
customize
cleanup_lxc

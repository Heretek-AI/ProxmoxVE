#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/krateng/maloja

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Maloja (krateng/maloja) is a self-hosted music scrobble database.
# Upstream strongly recommends Docker/Podman and offers no bare-metal
# support beyond "using venv should help" (README "How to install").
# This installer takes that venv path honestly: malojaserver 3.2.12
# from PyPI (the PyPI project "maloja" is an unrelated VMware toolkit;
# the scrobbler package is malojaserver, entry point maloja) in a
# dedicated venv under /opt/maloja, with all state in one generated
# data directory selected by MALOJA_DATA_DIRECTORY.
#
# malojaserver 3.2.12 requires Python ==3.12.* (pyproject.toml), while
# Debian 13 ships Python 3.13, so the interpreter comes from core's
# setup_uv with PYTHON_VERSION=3.12 (uv-managed CPython), the same
# pattern ct/changedetection.sh uses. The sdist is fetched over HTTPS
# with protocol pinning and its SHA-256 verified against the PyPI
# digest before pip installs it, so a redirect or a tampered file
# cannot silently substitute the code that runs.
readonly CURL_HTTPS_PROTO="=https"
MALOJA_VERSION="3.2.12"
MALOJA_SDIST_SHA256="797e1b78fbc9c96b856d6c111bd85e02b12aa0ea50358e2be7db383b081057ec"
MALOJA_DIR="/opt/maloja"
MALOJA_DATA_DIR="/var/lib/maloja"
VENV_PATH="${MALOJA_DIR}/venv"
MALOJA_TMP=""
cleanup_maloja_tmp() {
  if [[ -n "${MALOJA_TMP}" && -d "${MALOJA_TMP}" ]]; then
    rm -rf "${MALOJA_TMP}"
  fi
}
trap cleanup_maloja_tmp EXIT

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  libmagic1
msg_ok "Installed Dependencies"

msg_info "Creating Maloja User"
if ! id maloja >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "${MALOJA_DATA_DIR}" --shell /usr/sbin/nologin maloja
fi
install -d -m 0750 -o maloja -g maloja "${MALOJA_DATA_DIR}"
msg_ok "Created Maloja User"

PYTHON_VERSION="3.12" setup_uv

msg_info "Installing Maloja ${MALOJA_VERSION}"
# Fetch the exact pinned sdist before building the venv, so a failed
# download aborts before anything is installed.
MALOJA_TMP="$(mktemp -d)"
curl -fsSL --proto "${CURL_HTTPS_PROTO}" --proto-redir "${CURL_HTTPS_PROTO}" --tlsv1.2 \
  -o "${MALOJA_TMP}/malojaserver-${MALOJA_VERSION}.tar.gz" \
  "https://files.pythonhosted.org/packages/2d/fe/ce91e9169c8691d02983e8a01aa6c84713838844d4c6d6b2efa710dccb58/malojaserver-${MALOJA_VERSION}.tar.gz"
[[ -s "${MALOJA_TMP}/malojaserver-${MALOJA_VERSION}.tar.gz" ]] || {
  msg_error "Downloaded Maloja sdist is missing or empty; aborting install"
  exit 1
}
actual_sha256="$(sha256sum "${MALOJA_TMP}/malojaserver-${MALOJA_VERSION}.tar.gz" | awk '{print $1}')"
if [[ "${actual_sha256}" != "${MALOJA_SDIST_SHA256}" ]]; then
  msg_error "Maloja sdist SHA-256 mismatch (got ${actual_sha256}, expected ${MALOJA_SDIST_SHA256}); aborting install"
  exit 1
fi
msg_ok "Verified Maloja sdist SHA-256"

install -d -m 0755 "${MALOJA_DIR}"
$STD uv venv --clear --python 3.12 "${VENV_PATH}"
if ! "${VENV_PATH}/bin/python" --version >/dev/null 2>&1; then
  msg_error "Venv python does not run"
  exit 1
fi
$STD "${VENV_PATH}/bin/python" -m ensurepip --upgrade
$STD "${VENV_PATH}/bin/python" -m pip install --upgrade pip
$STD "${VENV_PATH}/bin/python" -m pip install "${MALOJA_TMP}/malojaserver-${MALOJA_VERSION}.tar.gz"
installed_version="$("${VENV_PATH}/bin/maloja" --version 2>/dev/null | tr -d '[:space:]')"
if [[ "${installed_version}" != "${MALOJA_VERSION}" ]]; then
  msg_error "Installed Maloja reports version ${installed_version:-unknown}, expected ${MALOJA_VERSION}"
  exit 1
fi
printf '%s\n' "${MALOJA_VERSION}" >"${MALOJA_DIR}/VERSION"
msg_ok "Installed Maloja ${MALOJA_VERSION}"

msg_info "Creating Maloja Configuration"
# Seed settings.ini in the generated data directory. MALOJA_DATA_DIRECTORY
# makes config, state, logs and cache all live under it (config at its
# root, logs/ and cache/ below it), and settings.ini is read from there.
# The file is created at mode 0600 owned by the service user BEFORE any
# content lands in it, because settings.ini may later hold API keys and
# third-party secrets. Changing settings while the server runs is
# documented upstream as unsafe (it can be overwritten), so edit while
# stopped. All other settings keep upstream defaults, in particular
# host=* (dual stack) and port=42010.
install -m 0600 -o maloja -g maloja /dev/null "${MALOJA_DATA_DIR}/settings.ini"
printf '[MALOJA]\ndirectory_config = %s\n' "${MALOJA_DATA_DIR}" >"${MALOJA_DATA_DIR}/settings.ini"
chown -R maloja:maloja "${MALOJA_DATA_DIR}"
chmod 0600 "${MALOJA_DATA_DIR}/settings.ini"
msg_ok "Created Maloja Configuration"

msg_info "Creating Credentials File"
# Upstream's first-run setup is interactive (prompts for external API
# keys, an optional scrobble API key, and the admin password). The
# systemd unit sets MALOJA_SKIP_SETUP=yes (non-interactive, skipping
# the prompts) and MALOJA_FORCE_PASSWORD from a root-only env file
# generated here, so the install is unattended and the admin password
# is known to the operator without ever being committed to this repo.
# FORCE_PASSWORD is an environment-only setting upstream: it
# overwrites the admin password on every startup, so the env file
# must stay root-only and manual password rotation means editing it
# (see the credentials file) - deleting it falls back to a freshly
# generated random password printed to the journal on next start.
maloja_password="$(openssl rand -hex 16)"
if [[ -z "${maloja_password}" ]]; then
  msg_error "Failed to generate Maloja admin password"
  exit 1
fi
install -m 0600 /dev/null "${MALOJA_DIR}/maloja.env"
{
  printf 'MALOJA_SKIP_SETUP=yes\n'
  printf 'MALOJA_FORCE_PASSWORD=%s\n' "${maloja_password}"
  printf 'MALOJA_DATA_DIRECTORY=%s\n' "${MALOJA_DATA_DIR}"
} >"${MALOJA_DIR}/maloja.env"
chmod 0600 "${MALOJA_DIR}/maloja.env"

install -m 0600 /dev/null /root/maloja-credentials
cat >/root/maloja-credentials <<EOF
Maloja Credentials
==================
Web UI URL: <container-ip>:42010
Admin password: ${maloja_password}
Data directory: ${MALOJA_DATA_DIR} (settings.ini, malojadb.sqlite, auth/, apikeys.yml, logs/, cache/)
Service env (root-only): ${MALOJA_DIR}/maloja.env holds MALOJA_FORCE_PASSWORD; upstream reapplies it on every startup, so rotate by editing that file (mode 0600) and restarting: systemctl restart maloja
EOF
chmod 0600 /root/maloja-credentials
msg_ok "Created Credentials File"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/maloja.service
[Unit]
Description=Maloja self-hosted music scrobble database
Documentation=https://github.com/krateng/maloja/blob/master/README.md
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=maloja
Group=maloja
WorkingDirectory=/opt/maloja
EnvironmentFile=/opt/maloja/maloja.env
Environment=HOME=/var/lib/maloja
Environment=PYTHONUNBUFFERED=1
ExecStart=/opt/maloja/venv/bin/maloja run
Restart=on-failure
RestartSec=10
SyslogIdentifier=maloja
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
ProtectSystem=strict
ReadWritePaths=/var/lib/maloja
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
msg_ok "Created Service"

msg_info "Starting Maloja Service"
$STD systemctl enable --now maloja
msg_ok "Started Maloja Service"

# Bounded web-UI probe: Type=simple reports active long before the
# server answers, so require the upstream home page (title Maloja)
# on port 42010 before claiming success. The probe is scheme-less:
# curl defaults to http for a bare host:port, and Maloja serves
# plain HTTP only (no TLS listener in the default config).
msg_info "Checking Maloja Web UI"
maloja_ready=0
for attempt in $(seq 1 30); do
  if curl -fsSL --max-time 3 "127.0.0.1:42010/" 2>/dev/null | grep -q "<title>Maloja</title>"; then
    maloja_ready=1
    break
  fi
  sleep 2
done
if [[ "${maloja_ready}" -ne 1 ]]; then
  msg_error "Maloja web UI did not answer on port 42010; check: journalctl -u maloja -f"
  exit 1
fi
msg_ok "Maloja Web UI responding on port 42010"

motd_ssh
customize
cleanup_lxc

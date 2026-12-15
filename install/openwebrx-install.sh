#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://luarvique.github.io/ppa/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# OpenWebRX+ is installed from the upstream luarvique PPA as the Debian
# package "openwebrx" (verified live against the PPA Packages index):
# add the PPA signing key and the flat apt source for this Debian
# release, then apt-get install openwebrx. Debian 12 (bookworm) and
# Debian 13 (trixie) each have their own PPA line; on both, the
# original OpenWebRX repository must NOT be added (upstream PPA docs).
# The package provides the openwebrx systemd service serving the web
# interface on port 8073 by default.
OWRX_KEYRING="/etc/apt/trusted.gpg.d/openwebrx-plus.gpg"
OWRX_SOURCES="/etc/apt/sources.list.d/openwebrx-plus.list"
OWRX_KEY_URL="https://luarvique.github.io/ppa/openwebrx-plus.gpg"

OWRX_CODENAME="$(awk -F= '/^VERSION_CODENAME=/{print $2; exit}' /etc/os-release)"
case "$OWRX_CODENAME" in
bookworm | trixie) ;;
*)
  msg_error "Unsupported Debian codename '${OWRX_CODENAME}'; the OpenWebRX+ PPA supports Debian 12 (bookworm) and Debian 13 (trixie)."
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg
msg_ok "Installed Dependencies"

# Temp cleanup chained with core's on_exit instead of replacing its
# trap: on_exit must run last, with $? primed to the captured code
# (cf. install/jumpserver-install.sh).
OWRX_TMP="$(mktemp -d)"
owrx_install_cleanup() {
  local ec=$?
  set +e
  rm -rf "$OWRX_TMP"
  (exit "$ec")
  on_exit
}
trap owrx_install_cleanup EXIT

msg_info "Adding OpenWebRX+ Package Repository"
if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --max-time 60 --retry 3 \
  -o "${OWRX_TMP}/openwebrx-plus.gpg" "$OWRX_KEY_URL"; then
  msg_error "Failed to download the OpenWebRX+ repository key!"
  exit 1
fi
if ! gpg --batch --yes --dearmor -o "${OWRX_TMP}/openwebrx-plus.gpg.asc" "${OWRX_TMP}/openwebrx-plus.gpg"; then
  msg_error "Failed to dearmor the OpenWebRX+ repository key!"
  exit 1
fi
if [[ ! -s "${OWRX_TMP}/openwebrx-plus.gpg.asc" ]]; then
  msg_error "Downloaded OpenWebRX+ repository key is empty!"
  exit 1
fi
install -D -m 0644 "${OWRX_TMP}/openwebrx-plus.gpg.asc" "$OWRX_KEYRING"
printf 'deb [signed-by=%s] https://luarvique.github.io/ppa/%s ./\n' "$OWRX_KEYRING" "$OWRX_CODENAME" >"$OWRX_SOURCES"
chmod 0644 "$OWRX_SOURCES"
msg_ok "Added OpenWebRX+ Package Repository"

msg_info "Installing OpenWebRX+"
if ! $STD apt-get update; then
  msg_error "Failed to refresh package indexes (repository signature check failed?)!"
  exit 1
fi
# DEBIAN_FRONTEND=noninteractive: the package's debconf admin-password
# prompt stays empty, so no admin user is preset; create one on first
# visit to the web interface (or with: openwebrx admin adduser).
if ! DEBIAN_FRONTEND=noninteractive $STD apt-get install -y openwebrx; then
  msg_error "Failed to install the openwebrx package!"
  exit 1
fi
if [[ ! -x /usr/bin/openwebrx ]]; then
  msg_error "The openwebrx package did not provide /usr/bin/openwebrx!"
  exit 1
fi
msg_ok "Installed OpenWebRX+"

msg_info "Enabling OpenWebRX+ Service"
$STD systemctl enable -q openwebrx
if ! systemctl is-active --quiet openwebrx; then
  if ! $STD systemctl start openwebrx; then
    msg_error "Failed to start the OpenWebRX+ service!"
    exit 1
  fi
fi
msg_ok "Enabled OpenWebRX+ Service"

# Bounded readiness probe: service active AND port 8073 accepting
# connections, within a fixed 120s deadline. The version marker is
# written only after this verified start, so a failed first start
# never records the new version as running.
msg_info "Waiting for OpenWebRX+ Web Interface (port 8073)"
owrx_ready=0
owrx_deadline=$((SECONDS + 120))
while ((SECONDS < owrx_deadline)); do
  if systemctl is-active --quiet openwebrx; then
    if (exec 3<>"/dev/tcp/127.0.0.1/8073") 2>/dev/null; then
      owrx_ready=1
      break
    fi
  fi
  sleep 2
done
if [[ "$owrx_ready" -ne 1 ]]; then
  msg_error "OpenWebRX+ did not become ready on port 8073 within 120s; check: journalctl -u openwebrx -n 100"
  exit 1
fi
msg_ok "OpenWebRX+ Web Interface is reachable"

OWRX_VERSION="$(dpkg-query -W -f='${Version}' openwebrx 2>/dev/null || echo '')"
if [[ -z "$OWRX_VERSION" ]]; then
  msg_error "Installed openwebrx version could not be determined!"
  exit 1
fi
printf '%s\n' "${OWRX_VERSION}" >"$HOME/.openwebrx"
msg_ok "Installed OpenWebRX+ ${OWRX_VERSION}"

motd_ssh
customize
cleanup_lxc

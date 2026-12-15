#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/badaix/snapcast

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

msg_info "Installing Snapcast Server"
SNAPCAST_ARCH="$(dpkg --print-architecture)"
SNAPCAST_CODENAME="$(
  . /etc/os-release
  echo "${VERSION_CODENAME}"
)"
case "${SNAPCAST_ARCH}" in
amd64 | arm64 | armhf) ;;
*)
  msg_error "Unsupported architecture: ${SNAPCAST_ARCH}"
  exit 1
  ;;
esac
case "${SNAPCAST_CODENAME}" in
trixie | bookworm | bullseye) ;;
*)
  msg_error "Unsupported Debian codename: ${SNAPCAST_CODENAME}"
  exit 1
  ;;
esac
SNAPCAST_RELEASE="$(curl_with_retry "https://api.github.com/repos/snapcast/snapcast/releases/latest" "-" | jq -r '.tag_name')"
if [[ ! "${SNAPCAST_RELEASE}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Could not determine the latest Snapcast release."
  exit 1
fi
SNAPCAST_VERSION="${SNAPCAST_RELEASE#v}"
SNAPCAST_DEB="/tmp/snapserver_${SNAPCAST_VERSION}-1_${SNAPCAST_ARCH}_${SNAPCAST_CODENAME}.deb"
curl_download "${SNAPCAST_DEB}" "https://github.com/snapcast/snapcast/releases/download/${SNAPCAST_RELEASE}/snapserver_${SNAPCAST_VERSION}-1_${SNAPCAST_ARCH}_${SNAPCAST_CODENAME}.deb"
$STD apt-get install -y "${SNAPCAST_DEB}"
rm -f "${SNAPCAST_DEB}"
msg_ok "Installed Snapcast Server"

msg_info "Enabling Snapcast Service"
$STD systemctl enable --now snapserver
msg_ok "Started Snapcast Server"

motd_ssh
customize
cleanup_lxc

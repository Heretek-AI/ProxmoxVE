#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://i2pd.website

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

# Upstream publishes no plain Linux binary tarball for i2pd; the official
# install artifacts are distro packages (.deb/.rpm). Debian ships an i2pd
# package (2.56.0 on trixie), but PurpleI2P's own Debian builds track the
# current upstream release — so install the official release .deb matching
# this container's Debian codename and architecture, whose Depends:
# (boost, libminiupnpc, libssl, ...) apt resolves. The generic
# i2pd_<ver>-1_<arch>.deb is NOT used: it needs boost 1.92, unavailable on
# trixie/bookworm.
msg_info "Installing i2pd"
I2PD_ARCH="$(dpkg --print-architecture)"
I2PD_CODENAME="$(
  . /etc/os-release
  echo "${VERSION_CODENAME}"
)"
case "${I2PD_ARCH}" in
amd64 | arm64 | armhf) ;;
*)
  msg_error "Unsupported architecture: ${I2PD_ARCH}"
  exit 1
  ;;
esac
case "${I2PD_CODENAME}" in
trixie | bookworm | forky) ;;
*)
  msg_error "Unsupported Debian codename: ${I2PD_CODENAME}"
  exit 1
  ;;
esac
I2PD_RELEASE_JSON="$(curl_with_retry "https://api.github.com/repos/PurpleI2P/i2pd/releases/latest" "-" | jq -c .)"
I2PD_RELEASE="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r '.tag_name // empty')"
if [[ ! "${I2PD_RELEASE}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Could not determine the latest i2pd release."
  exit 1
fi
I2PD_ASSET="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r --arg codename "${I2PD_CODENAME}" --arg arch "${I2PD_ARCH}" '.assets[].browser_download_url | select(test("^https://github\\.com/PurpleI2P/i2pd/releases/download/[^/]+/i2pd_[0-9]+\\.[0-9]+\\.[0-9]+-1" + $codename + "1_" + $arch + "\\.deb$"))' | head -n 1)"
I2PD_SUMS_URL="$(printf '%s' "${I2PD_RELEASE_JSON}" | jq -r '.assets[].browser_download_url | select(test("/SHA512SUMS$"))' | head -n 1)"
if [[ -z "${I2PD_ASSET}" || -z "${I2PD_SUMS_URL}" ]]; then
  msg_error "No suitable i2pd .deb asset for ${I2PD_CODENAME}/${I2PD_ARCH} in release ${I2PD_RELEASE}."
  exit 1
fi
I2PD_REPO="https://github.com/PurpleI2P/i2pd/releases/download/${I2PD_RELEASE}"
case "${I2PD_ASSET}" in
"${I2PD_REPO}/"*) ;;
*)
  msg_error "Asset URL outside the expected release repository: ${I2PD_ASSET}"
  exit 1
  ;;
esac
case "${I2PD_SUMS_URL}" in
"${I2PD_REPO}/"*) ;;
*)
  msg_error "Checksum URL outside the expected release repository: ${I2PD_SUMS_URL}"
  exit 1
  ;;
esac
I2PD_DEB_NAME="i2pd_${I2PD_RELEASE}-1${I2PD_CODENAME}1_${I2PD_ARCH}.deb"
I2PD_DEB="/tmp/${I2PD_DEB_NAME}"
I2PD_SUMS="/tmp/i2pd_SHA512SUMS"
curl_download "${I2PD_DEB}" "${I2PD_ASSET}"
curl_download "${I2PD_SUMS}" "${I2PD_SUMS_URL}"
if ! grep -E "[[:space:]]\*?${I2PD_DEB_NAME}$" "${I2PD_SUMS}" | (cd /tmp && sha512sum -c -); then
  msg_error "Checksum verification failed for ${I2PD_DEB_NAME}."
  rm -f "${I2PD_DEB}" "${I2PD_SUMS}"
  exit 1
fi
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "${I2PD_DEB}"
rm -f "${I2PD_DEB}" "${I2PD_SUMS}"
msg_ok "Installed i2pd ${I2PD_RELEASE}"

msg_info "Configuring Web Console"
# Upstream default binds the web console to 127.0.0.1:7070, unreachable from
# the LAN. Bind it to all interfaces so the console is reachable at the
# container IP; the HTTP/SOCKS proxies stay on loopback (chains are
# LAN-exposed open proxies if rebound — see frontend JSON notes). i2pd also
# enforces Host-header validation (http.strictheaders, default true): any
# Host other than "localhost" or http.hostname is rejected with 403, so
# permitting the container IP as http.hostname keeps validation enabled
# while making the advertised <ip>:7070 URL usable.
I2PD_CONSOLE_HOST="$(hostname -I | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print $i; exit } }')"
sed -i '/^\[http\]/,/^\[httpproxy\]/ s/^# address = 127\.0\.0\.1/address = 0.0.0.0/' /etc/i2pd/i2pd.conf
if [[ "${I2PD_CONSOLE_HOST}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  if grep -qE '^[#[:space:]]*hostname[[:space:]]*=' /etc/i2pd/i2pd.conf; then
    sed -i "s|^[#[:space:]]*hostname[[:space:]]*=.*|hostname = ${I2PD_CONSOLE_HOST}|" /etc/i2pd/i2pd.conf
  else
    sed -i "/^address = 0\.0\.0\.0/a hostname = ${I2PD_CONSOLE_HOST}" /etc/i2pd/i2pd.conf
  fi
  # Track the installer-managed hostname separately: the update path
  # refreshes only this exact value (within [http]) when DHCP changes
  # the container address, and preserves any later operator override.
  printf '%s\n' "${I2PD_CONSOLE_HOST}" >/etc/i2pd/.managed-console-hostname
else
  msg_warn "No IPv4 address detected; Web Console Host validation left at the upstream default (localhost)."
fi
msg_ok "Configured Web Console"

msg_info "Enabling i2pd Service"
$STD systemctl enable i2pd
# The package postinst may already have started i2pd with the upstream
# loopback console bind; enable --now would not restart it or apply the
# configuration above, so restart explicitly.
$STD systemctl restart i2pd
msg_ok "Started i2pd"

motd_ssh
customize
cleanup_lxc

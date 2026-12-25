#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://weewx.com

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
  gnupg \
  debconf \
  debconf-utils
msg_ok "Installed Dependencies"

msg_info "Adding WeeWX Package Repository"
# Official WeeWX apt repository, per upstream (https://weewx.com/apt/ and
# the Debian quickstart): keys are published at weewx.com/keys.html as
# tkeffer-3072.gpg.key and mwall-2024.gpg.key, and the python3 repo is
# "deb [arch=all] https://weewx.com/apt/python3 buster main". Written
# here as a deb822 source pinned via Signed-By so apt verifies every
# package against /etc/apt/keyrings/weewx.gpg instead of the legacy
# trusted.gpg.d drop-in. Both published keys are fetched over HTTPS and
# their primary fingerprints are verified before use; refuse on mismatch.
WEEWX_KEYRING="/etc/apt/keyrings/weewx.gpg"
WEEWX_KEY_TMP="$(mktemp -d)"
chmod 700 "${WEEWX_KEY_TMP}"

weewx_fetch_key() {
  local key_name="$1"
  local expected_fpr="$2"
  local key_file="${WEEWX_KEY_TMP}/${key_name}.asc"
  local actual_fpr=""

  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 120 \
    -o "${key_file}" "https://weewx.com/keys/${key_name}.gpg.key"
  if [[ ! -s "${key_file}" ]]; then
    msg_error "WeeWX signing key ${key_name} download failed; aborting"
    rm -rf "${WEEWX_KEY_TMP}"
    exit 1
  fi
  actual_fpr="$(gpg --batch --show-keys --with-colons "${key_file}" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
  if [[ "${actual_fpr}" != "${expected_fpr}" ]]; then
    msg_error "WeeWX signing key ${key_name} fingerprint mismatch (got ${actual_fpr:-none}, expected ${expected_fpr}); aborting"
    rm -rf "${WEEWX_KEY_TMP}"
    exit 1
  fi
  gpg --batch --yes --dearmor --output "${WEEWX_KEY_TMP}/${key_name}.gpg" "${key_file}"
}

weewx_fetch_key "tkeffer-3072" "3EF8C49F6B923DDCF4B993D0B7D370EC17FC079E"
weewx_fetch_key "mwall-2024" "AFFEE2C2C6D2BF8490B059FFE788768B9CB16E10"

$STD install -d -m 755 /etc/apt/keyrings
cat "${WEEWX_KEY_TMP}/tkeffer-3072.gpg" "${WEEWX_KEY_TMP}/mwall-2024.gpg" >"${WEEWX_KEYRING}"
chmod 644 "${WEEWX_KEYRING}"
rm -rf "${WEEWX_KEY_TMP}"
if [[ ! -s "${WEEWX_KEYRING}" ]]; then
  msg_error "WeeWX keyring missing at ${WEEWX_KEYRING}; aborting"
  exit 1
fi
cat >/etc/apt/sources.list.d/weewx.sources <<EOF
Types: deb
URIs: https://weewx.com/apt/python3
Suites: buster
Components: main
Architectures: all
Signed-By: /etc/apt/keyrings/weewx.gpg
Enabled: yes
EOF
$STD apt-get update
msg_ok "Added WeeWX Package Repository"

msg_info "Seeding WeeWX Configuration"
# Honest first-run seed: with no station attached yet, run the upstream
# simulator driver (synthetic data, no hardware needed) so the service
# and its report engine prove out immediately. The simulation is NOT
# real weather data — before real readings can flow, the operator edits
# the [Station] stanza in /etc/weewx/weewx.conf (station_type + the
# matching hardware stanza's driver/options) or runs
# "weectl station reconfigure". These debconf answers are exactly the
# questions the package postinst asks on a virgin install; seeding them
# keeps the install unattended and makes the postinst generate
# /etc/weewx/weewx.conf with the simulator driver.
printf '%s\n' \
  "weewx weewx/station_type select Simulator" \
  "weewx weewx/location string WeeWX station" \
  "weewx weewx/latlon string 0.0, 0.0" \
  "weewx weewx/altitude string 0, foot" \
  "weewx weewx/units select us" \
  "weewx weewx/register boolean false" |
  debconf-set-selections
msg_ok "Seeded WeeWX Configuration"

msg_info "Installing WeeWX"
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y weewx
msg_ok "Installed WeeWX"

msg_info "Configuring WeeWX"
# The package postinst enables and starts weewx.service; verify the
# seeded configuration actually landed before trusting it.
WEEWX_CONF="/etc/weewx/weewx.conf"
if ! dpkg-query -W -f='${Status}' weewx 2>/dev/null | grep -q "install ok installed"; then
  msg_error "weewx package is not installed; aborting"
  exit 1
fi
if [[ ! -f "${WEEWX_CONF}" ]]; then
  msg_error "${WEEWX_CONF} missing after install; aborting"
  exit 1
fi
if ! grep -Eq '^[[:space:]]*station_type[[:space:]]*=[[:space:]]*Simulator[[:space:]]*$' "${WEEWX_CONF}"; then
  msg_error "Seeded station_type = Simulator not found in ${WEEWX_CONF}; check: grep -A2 '^\\[Station\\]' ${WEEWX_CONF}"
  exit 1
fi
if ! grep -Eq '^[[:space:]]*driver[[:space:]]*=[[:space:]]*weewx\.drivers\.simulator[[:space:]]*$' "${WEEWX_CONF}"; then
  msg_error "Seeded driver = weewx.drivers.simulator not found in ${WEEWX_CONF}; check: grep -A8 '^\\[Simulator\\]' ${WEEWX_CONF}"
  exit 1
fi
$STD systemctl enable weewx
$STD systemctl restart weewx
msg_ok "Configured WeeWX"

msg_info "Starting WeeWX Service"
# Bounded probe: the daemon archives its first LOOP data on the archive
# interval (~5 minutes by default) and only then regenerates reports,
# so readiness is the active service + seeded config, not an HTML file.
for _ in $(seq 1 15); do
  if systemctl is-active --quiet weewx; then
    break
  fi
  sleep 1
done
if ! systemctl is-active --quiet weewx; then
  msg_error "weewx.service failed to start; check: journalctl -u weewx"
  exit 1
fi
msg_ok "Started WeeWX Service"

motd_ssh
customize
cleanup_lxc

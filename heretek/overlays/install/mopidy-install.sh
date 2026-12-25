#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://mopidy.com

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
  debconf \
  debconf-utils \
  gnupg
msg_ok "Installed Dependencies"

msg_info "Adding Mopidy Package Repository"
# Official Mopidy apt repository, per upstream docs (Installation >
# System packages): the archive key is published at
# apt.mopidy.com/mopidy-archive-keyring.gpg and the Debian 13 source is
# apt.mopidy.com/trixie.sources (Types: deb deb-src, Suites: trixie,
# Components: main contrib non-free, URIs: https://apt.mopidy.com,
# Signed-By: /etc/apt/keyrings/mopidy-archive-keyring.gpg). The key is
# fetched over HTTPS and its primary fingerprint is verified before
# use; refuse on mismatch. As published, the keyring is already binary
# OpenPGP (no dearmor step needed); dearmor output is used only when
# gpg reports the fetched file is ASCII-armored, so either form works.
MOPIDY_KEYRING="/etc/apt/keyrings/mopidy-archive-keyring.gpg"
# Public OpenPGP fingerprint (not a secret): the Mopidy Archive
# Automatic Signing Key, archive@mopidy.com.
MOPIDY_KEY_FPR="9E36464A7C030945EEB7632878FD980E271D2943" # gitleaks:allow
MOPIDY_KEY_TMP="$(mktemp -d)"
chmod 700 "${MOPIDY_KEY_TMP}"

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 120 \
  -o "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.asc" \
  "https://apt.mopidy.com/mopidy-archive-keyring.gpg"
if [[ ! -s "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.asc" ]]; then
  msg_error "Mopidy signing key download failed; aborting"
  rm -rf "${MOPIDY_KEY_TMP}"
  exit 1
fi
actual_fpr="$(gpg --batch --show-keys --with-colons "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.asc" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
if [[ "${actual_fpr}" != "${MOPIDY_KEY_FPR}" ]]; then
  msg_error "Mopidy signing key fingerprint mismatch (got ${actual_fpr:-none}, expected ${MOPIDY_KEY_FPR}); aborting"
  rm -rf "${MOPIDY_KEY_TMP}"
  exit 1
fi
if head -c 16 "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.asc" | grep -q "BEGIN PGP"; then
  gpg --batch --yes --dearmor --output "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.gpg" "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.asc"
else
  cp "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.asc" "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.gpg"
fi
$STD install -d -m 755 /etc/apt/keyrings
install -m 0644 "${MOPIDY_KEY_TMP}/mopidy-archive-keyring.gpg" "${MOPIDY_KEYRING}"
rm -rf "${MOPIDY_KEY_TMP}"
if [[ ! -s "${MOPIDY_KEYRING}" ]]; then
  msg_error "Mopidy keyring missing at ${MOPIDY_KEYRING}; aborting"
  exit 1
fi
cat >/etc/apt/sources.list.d/mopidy.sources <<EOF
Types: deb deb-src
URIs: https://apt.mopidy.com
Suites: trixie
Components: main contrib non-free
Signed-By: /etc/apt/keyrings/mopidy-archive-keyring.gpg
Enabled: yes
EOF
$STD apt-get update
msg_ok "Added Mopidy Package Repository"

msg_info "Seeding Mopidy Configuration"
# The mopidy package asks one debconf question (mopidy/daemon: start
# the server at boot?). Default is false, which would leave the
# service stopped after install; seed true so the postinst enables
# and starts it (mirrors the Debian quickstart flow, and the unit
# reads /usr/share/mopidy/conf.d plus /etc/mopidy/mopidy.conf).
printf '%s\n' "mopidy mopidy/daemon boolean true" | debconf-set-selections
msg_ok "Seeded Mopidy Configuration"

msg_info "Installing Mopidy"
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y mopidy mopidy-mpd
msg_ok "Installed Mopidy"

msg_info "Configuring Mopidy"
# The package ships /etc/mopidy/mopidy.conf as comments only and
# /usr/share/mopidy/conf.d/mopidy.conf with the service paths
# (cache /var/cache/mopidy, config /etc/mopidy, data /var/lib/mopidy).
# Seed a minimal operator config only when the shipped file has no
# active keys yet, so a re-run never clobbers edits:
# - [http] hostname = :: so the web UI answers on the LAN (upstream
#   default is 127.0.0.1, container-unreachable); port stays 6680.
# - [mpd] hostname = :: so MPD clients answer on 6600 the same way
#   (mopidy-mpd default is 127.0.0.1); password stays empty.
# - [file] media_dirs = /srv/music|Music so local files are browsable
#   without exposing the whole home directory (upstream default also
#   maps ~/|Home). No [spotify] stanza: credentials are the operator's
#   to add, and seed-without-creds would only log errors.
# - [audio] output stays the upstream default (autoaudiosink); in an
#   LXC with no sound device it falls back silently, playback itself
#   is operator hardware (see catalogue notes).
MOPIDY_CONF="/etc/mopidy/mopidy.conf"
if ! dpkg-query -W -f='${Status}' mopidy 2>/dev/null | grep -q "install ok installed"; then
  msg_error "mopidy package is not installed; aborting"
  exit 1
fi
if ! dpkg-query -W -f='${Status}' mopidy-mpd 2>/dev/null | grep -q "install ok installed"; then
  msg_error "mopidy-mpd package is not installed; aborting"
  exit 1
fi
if [[ ! -f "${MOPIDY_CONF}" ]]; then
  msg_error "${MOPIDY_CONF} missing after install; aborting"
  exit 1
fi
if ! grep -Eq '^[[:space:]]*#[[:space:]]*Run `sudo mopidyctl config`' "${MOPIDY_CONF}"; then
  msg_error "Shipped ${MOPIDY_CONF} header not found; refusing to overwrite an unexpected file, check: head -5 ${MOPIDY_CONF}"
  exit 1
fi
install -d -m 0755 /srv/music
if ! id mopidy >/dev/null 2>&1; then
  msg_error "mopidy service user missing after install; aborting"
  exit 1
fi
chown mopidy:audio /srv/music
chmod 0755 /srv/music
cat >"${MOPIDY_CONF}" <<'EOF'
# Mopidy configuration — seeded by the Heretek installer.
# Effective config: sudo mopidyctl config  (passwords masked)
# Docs: https://docs.mopidy.com/stable/usage/config/
# Service: systemctl status|restart mopidy ; logs: journalctl -u mopidy

[http]
enabled = true
hostname = ::
port = 6680
zeroconf =
csrf_protection = true

[mpd]
enabled = true
hostname = ::
port = 6600
password =
zeroconf =

[file]
enabled = true
media_dirs =
    /srv/music|Music
follow_symlinks = false

[m3u]
enabled = true
playlists_dir =
base_dir = $XDG_DATA_DIR/mopidy/m3u
default_encoding = latin-1
default_extension = .m3u8
EOF
chown mopidy:root "${MOPIDY_CONF}"
chmod 0640 "${MOPIDY_CONF}"
if ! grep -Eq '^[[:space:]]*port[[:space:]]*=[[:space:]]*6680[[:space:]]*$' "${MOPIDY_CONF}"; then
  msg_error "Seeded http port 6680 not found in ${MOPIDY_CONF}; aborting"
  exit 1
fi
if ! grep -Eq '^[[:space:]]*port[[:space:]]*=[[:space:]]*6600[[:space:]]*$' "${MOPIDY_CONF}"; then
  msg_error "Seeded mpd port 6600 not found in ${MOPIDY_CONF}; aborting"
  exit 1
fi
msg_ok "Configured Mopidy"
# mopidyctl config only prints the effective config; run it when
# present so a malformed seed fails here, not at first boot.
if [[ -x /usr/sbin/mopidyctl ]]; then
  if ! mopidyctl config >/dev/null 2>&1; then
    msg_error "mopidyctl config rejects the seeded ${MOPIDY_CONF}; check: sudo mopidyctl config"
    exit 1
  fi
fi

# The package postinst (debconf true) enables and starts the service;
# restart onto the seeded config, then verify before finishing.
$STD systemctl enable mopidy
$STD systemctl restart mopidy

msg_info "Checking Mopidy Web Interface"
# Bounded probe: mopidy-http serves its client-list page at / with
# <title>Mopidy</title>; require it on loopback before declaring
# done. MPD on 6600 is checked by a bounded TCP connect probe.
mp_ready=0
for attempt in $(seq 1 30); do
  if curl -fsSL --max-time 3 http://127.0.0.1:6680/ 2>/dev/null | grep -q "<title>Mopidy</title>"; then
    mp_ready=1
    break
  fi
  sleep 2
done
if [[ "${mp_ready}" -ne 1 ]]; then
  msg_error "Mopidy web interface did not answer on port 6680; check: journalctl -u mopidy -f"
  exit 1
fi
mpd_ready=0
for attempt in $(seq 1 15); do
  if timeout 3 bash -c 'exec 3<>/dev/tcp/127.0.0.1/6600' 2>/dev/null; then
    mpd_ready=1
    break
  fi
  sleep 2
done
if [[ "${mpd_ready}" -ne 1 ]]; then
  msg_error "Mopidy MPD listener did not answer on port 6600; check: journalctl -u mopidy -f"
  exit 1
fi
if ! systemctl is-active --quiet mopidy; then
  msg_error "mopidy.service is not active; check: journalctl -u mopidy"
  exit 1
fi
msg_ok "Mopidy Web Interface and MPD responding"

motd_ssh
customize
cleanup_lxc

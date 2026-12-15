#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://znc.in

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating ZNC Updater"
cat <<'EOF' >/usr/local/bin/znc-update
#!/usr/bin/env bash
# Downloads and verifies the official Debian znc package, and installs it
# only after the download and its Debian repository SHA-256 hash check both
# succeed. The previous package is preserved before installation; on a
# failed install it is restored before the service is restarted, leaving
# the previous binary serving. Failures before the install step (download,
# checksum, preservation) leave the running service untouched.
# Usage: znc-update [latest | <version>]
# <version> is a Debian package version (e.g. 1.9.1-2+deb13u1), optionally
# prefixed with "znc-".
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" != "latest" ]]; then
  requested="${requested#znc-}"
fi
[[ "${requested}" == "latest" || "${requested}" =~ ^[0-9A-Za-z.+:~-]+$ ]] || {
  echo "ERROR: invalid znc version: ${requested}" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

# Retained rollback archive: ONE verified .deb of the currently
# installed version, kept OUTSIDE tmpdir so the EXIT-trap cleanup
# cannot delete it. Debian's indexes only offer current versions:
# once the installed version is superseded, re-downloading it for
# rollback fails and every update would refuse — even though the
# newer package verified fine. The retained slot is refreshed after
# every successful install (and whenever a downloaded previous
# package is preserved), and is only trusted when its recorded
# SHA-256 matches and its Version equals the installed version.
RETAINED_DIR="/var/lib/znc/rollback"
retained_deb="${RETAINED_DIR}/previous.deb"
retained_sha="${RETAINED_DIR}/previous.deb.sha256"

retained_matches_installed() {
  [[ -f "${retained_deb}" && -f "${retained_sha}" ]] || return 1
  [[ "$(dpkg-deb -f "${retained_deb}" Version 2>/dev/null || true)" == "${installed_version:-}" ]] || return 1
  local recorded actual
  recorded="$(awk '{print $1}' "${retained_sha}" 2>/dev/null || true)"
  actual="$(sha256sum "${retained_deb}" 2>/dev/null | awk '{print $1}')"
  [[ -n "${recorded}" && "${recorded}" == "${actual}" ]]
}

retain_archive() {
  # $1: verified .deb to keep as the retained rollback archive.
  mkdir -p "${RETAINED_DIR}" || return 1
  install -m 0644 "$1" "${retained_deb}.tmp" || return 1
  sha256sum "${retained_deb}.tmp" | awk '{print $1}' >"${retained_sha}.tmp" || {
    rm -f "${retained_deb}.tmp" "${retained_sha}.tmp"
    return 1
  }
  mv "${retained_deb}.tmp" "${retained_deb}" || return 1
  mv "${retained_sha}.tmp" "${retained_sha}" || return 1
}

# Download the package archive first. An unpinned update resolves the
# newest package in the Debian archive; a pinned update fetches exactly
# that version (apt-get download accepts a full <name>=<version> spec).
apt-get update -qq
# apt-get download writes into the current working directory (Dir::Cache
# does not change that destination), so run each download in a subshell
# inside tmpdir where the archive is looked up below.
if [[ "${requested}" == "latest" ]]; then
  (cd "${tmpdir}" && apt-get download -qq znc)
else
  (cd "${tmpdir}" && apt-get download -qq "znc=${requested}")
fi

deb="$(find "${tmpdir}" -maxdepth 1 -type f -name 'znc_*.deb' -print -quit)"
[[ -n "${deb}" && -f "${deb}" ]] || {
  echo "ERROR: znc package download failed" >&2
  exit 1
}

# Verify the .deb against the SHA-256 hash published in the Debian archive
# index before anything is installed. apt-get download already checks this,
# but verify explicitly so a corrupted or tampered package cannot slip in.
# apt-cache show znc returns records for every available version, so select
# the SHA-256 from the exact stanza matching the downloaded version.
deb_version="$(dpkg-deb -f "${deb}" Version)"
expected_hash="$(apt-cache show znc 2>/dev/null | awk -v ver="${deb_version}" 'BEGIN { RS = ""; FS = "\n" } { v = ""; h = ""; for (i = 1; i <= NF; i++) { split($i, a, ": "); if (a[1] == "Version") v = a[2]; else if (a[1] == "SHA256") h = a[2]; } if (v == ver && h != "") { print h; exit } }')"
actual_hash="$(sha256sum "${deb}" | awk '{print $1}')"
if [[ -z "${expected_hash}" || "${expected_hash}" != "${actual_hash}" ]]; then
  echo "ERROR: SHA-256 verification failed for ${deb}" >&2
  exit 1
fi

# Preserve a recoverable previous package before installation, while the
# running service is still untouched. Restarting the service alone does
# not roll back a half-unpacked new binary, so on failure below the
# previous package is restored first and only then restarted (EXIT trap).
# Prefer the retained verified archive of the installed version; only
# when neither it nor a fresh download of that version is available,
# refuse to update rather than swap without a rollback path.
installed_version="$(dpkg-query -W -f='${Version}' znc 2>/dev/null || true)"
previous_deb=""
if [[ -n "${installed_version}" && "${installed_version}" != "${deb_version}" ]]; then
  if retained_matches_installed; then
    previous_deb="${retained_deb}"
  else
    previous_dir="${tmpdir}/previous"
    mkdir -p "${previous_dir}"
    (cd "${previous_dir}" && apt-get download -qq "znc=${installed_version}") || {
      echo "ERROR: could not preserve previous znc ${installed_version} package; refusing to update" >&2
      exit 1
    }
    previous_deb="$(find "${previous_dir}" -maxdepth 1 -type f -name 'znc_*.deb' -print -quit)"
    [[ -n "${previous_deb}" && -f "${previous_deb}" ]] || {
      echo "ERROR: could not preserve previous znc ${installed_version} package; refusing to update" >&2
      exit 1
    }
    if [[ "$(dpkg-deb -f "${previous_deb}" Version 2>/dev/null || true)" != "${installed_version}" ]]; then
      echo "ERROR: downloaded previous package is not znc ${installed_version}; refusing to update" >&2
      exit 1
    fi
    # Keep this preserved archive for future updates too: once
    # Debian supersedes ${installed_version} it can no longer be
    # re-downloaded. A retention failure does not block THIS update
    # (the tmpdir copy above still serves as this run's rollback).
    retain_archive "${previous_deb}" ||
      echo "WARNING: could not retain previous znc ${installed_version} archive for future rollbacks" >&2
  fi
elif [[ -n "${installed_version}" ]]; then
  previous_deb="${deb}"
fi

# Download, verification and preservation are complete and the running
# service is untouched until here. Stop it only for the swap, and restart
# it on any failure after the stop (EXIT trap); a failed install first
# restores the preserved previous package (below), so the restart serves
# the previous binary instead of a stopped or half-updated service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start znc 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

was_active=0
if systemctl is-active --quiet znc 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop znc
fi
install_cmd=(apt-get install -y --no-install-recommends)
if [[ "${requested}" != "latest" ]]; then
  # Explicit version pin: the operator asked for exactly this version,
  # even if it is a downgrade. Unpinned updates keep APT's restriction.
  install_cmd+=(--allow-downgrades)
fi
if ! "${install_cmd[@]}" "${deb}"; then
  echo "ERROR: failed to install znc ${deb_version}" >&2
  if [[ -n "${previous_deb}" && "${previous_deb}" != "${deb}" ]]; then
    echo "Restoring previous znc ${installed_version} package" >&2
    apt-get install -y --allow-downgrades --no-install-recommends "${previous_deb}" ||
      echo "ERROR: rollback to znc ${installed_version} failed" >&2
  fi
  exit 1
fi
if [[ "${was_active}" -eq 1 ]]; then
  systemctl start znc
  service_stopped=0
fi
# The new version is installed and serving: retain its verified
# archive as the rollback package for the NEXT update (replacing
# the previous version's slot), so a later update never depends on
# Debian still offering this version. Failure here cannot un-install
# a working update, so it only warns.
retain_archive "${deb}" ||
  echo "WARNING: installed znc ${deb_version} but could not retain its archive; a future update may refuse if ${deb_version} is no longer downloadable" >&2
echo "Installed znc $(dpkg-query -W -f='${Version}' znc)"
EOF
chmod +x /usr/local/bin/znc-update
msg_ok "Created ZNC Updater"

msg_info "Installing ZNC"
$STD /usr/local/bin/znc-update "${var_znc_version:-latest}"
msg_ok "Installed ZNC"

msg_info "Creating ZNC User"
if ! id znc >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/znc --shell /usr/sbin/nologin znc
fi
msg_ok "Created ZNC User"

msg_info "Creating ZNC Config"
# ZNC refuses to start as root with a relative --datadir, so the data dir is
# absolute. The admin password is generated here, hashed with salted SHA-256
# (the format `znc --makepass` emits), and written only to the mode-600
# credentials file below; the hash never appears in a log line or unit.
ZNC_ADMIN_USER="admin"
ZNC_ADMIN_PASSWORD="$(openssl rand -hex 24)"
ZNC_SALT="$(openssl rand -hex 10)"
ZNC_PASS_HASH="$(printf '%s' "${ZNC_ADMIN_PASSWORD}${ZNC_SALT}" | openssl dgst -sha256 -r | awk '{print $1}')"
if [[ -z "${ZNC_PASS_HASH}" || "${#ZNC_PASS_HASH}" -ne 64 ]]; then
  msg_error "Failed to hash the generated ZNC admin password; refusing to continue."
  exit 1
fi

mkdir -p /var/lib/znc/configs /var/lib/znc/modules
# Create the config mode-0600 before writing it: the heredoc below would
# otherwise create it world-readable under the inherited umask until the
# later chmod, exposing the salted password hash to other local accounts.
install -m 0600 /dev/null /var/lib/znc/configs/znc.conf
cat >/var/lib/znc/configs/znc.conf <<EOF
// Written by the ZNC LXC installer. Keep this file private: it contains
// the salted password hash for user "${ZNC_ADMIN_USER}".
Version = $(dpkg-query -W -f='${Version}' znc)
<Listener 6697>
	Port = 6697
	IPv4 = true
	IPv6 = false
	SSL = true
</Listener>
LoadModule = webadmin
LoadModule = chansaver

<User ${ZNC_ADMIN_USER}>
	Pass = sha256#${ZNC_PASS_HASH}#${ZNC_SALT}#
	Admin = true
	Nick = ${ZNC_ADMIN_USER}
	Ident = ${ZNC_ADMIN_USER}
	realname = ZNC admin
	LoadModule = savebuff
</User>
EOF
chmod 0600 /var/lib/znc/configs/znc.conf
chown -R znc:znc /var/lib/znc
msg_ok "Created ZNC Config"

msg_info "Generating TLS Certificate"
$STD runuser -u znc -- /usr/bin/znc --makepem --datadir /var/lib/znc >/dev/null 2>&1
if [[ ! -f /var/lib/znc/znc.pem ]]; then
  msg_error "ZNC failed to generate its TLS certificate (/var/lib/znc/znc.pem); refusing to continue."
  exit 1
fi
chmod 0600 /var/lib/znc/znc.pem
chown znc:znc /var/lib/znc/znc.pem
msg_ok "Generated TLS Certificate"

msg_info "Writing Admin Credentials"
cat <<EOF >/root/znc.creds
ZNC IRC Bouncer Credentials
URL: https://<container-ip>:6697 (self-signed certificate; expect a browser warning)
Username: ${ZNC_ADMIN_USER}
Password: ${ZNC_ADMIN_PASSWORD}
Config: /var/lib/znc/configs/znc.conf
EOF
chmod 600 /root/znc.creds
msg_ok "Wrote Admin Credentials"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/znc.service
[Unit]
Description=ZNC IRC bouncer
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=znc
Group=znc
ExecStart=/usr/bin/znc --foreground --datadir /var/lib/znc
Restart=on-failure
RestartSec=5
ReadWritePaths=/var/lib/znc
CapabilityBoundingSet=
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
PrivateTmp=true
PrivateDevices=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now znc
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

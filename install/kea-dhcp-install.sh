#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.isc.org/kea/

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
  gnupg
msg_ok "Installed Dependencies"

# Kea is installed from ISC's official Cloudsmith apt repository
# (the kea-3-0 LTS branch). Debian's own isc-dhcp-server package is
# the legacy ISC DHCP server, not Kea, and distro Kea packages lag
# upstream releases, so ISC's repository is the documented source.
# The signing key is fetched over HTTPS into a scratch directory,
# its fingerprint is verified against the pinned value below, and
# only then is it dearmored into the system keyring. Nothing is
# piped into a shell.
#
# The seeded /etc/kea/kea-dhcp4.conf is only written on a fresh
# install (no operator config existed before apt ran), so a
# reinstall never clobbers local edits. Record that state BEFORE
# apt: the package's first install seeds its own stock file, so a
# check after apt cannot distinguish a fresh install from a
# carried-over operator configuration.
KEA_CONFIG_PREEXISTED="0"
if [[ -f /etc/kea/kea-dhcp4.conf ]]; then
  KEA_CONFIG_PREEXISTED="1"
fi

msg_info "Adding ISC Kea Apt Repository"
# Public ISC signing-key fingerprint (published by ISC for this
# repository; an identifier, not a secret). Pinning it lets the
# installer verify the downloaded key before trusting it.
KEA_REPO_FINGERPRINT="9DA570BB192211885E4EB280B16C44CD45514C3C"
KEA_TMPDIR="$(mktemp -d)"
KEA_GNUPGHOME="${KEA_TMPDIR}/gnupg"
mkdir -p "${KEA_GNUPGHOME}"
chmod 700 "${KEA_GNUPGHOME}"
KEA_KEY_FILE="${KEA_TMPDIR}/isc-kea-3-0.gpg"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 30 -o "${KEA_KEY_FILE}" "https://dl.cloudsmith.io/public/isc/kea-3-0/gpg.B16C44CD45514C3C.key"; then
  msg_error "Failed to download the ISC Kea repository key; refusing to continue."
  rm -rf "${KEA_TMPDIR}"
  exit 1
fi
KEA_FINGERPRINT_SEEN="$(gpg --batch --homedir "${KEA_GNUPGHOME}" --show-keys --with-colons "${KEA_KEY_FILE}" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
if [[ "${KEA_FINGERPRINT_SEEN}" != "${KEA_REPO_FINGERPRINT}" ]]; then
  msg_error "ISC Kea repository key fingerprint mismatch (got '${KEA_FINGERPRINT_SEEN:-none}', expected '${KEA_REPO_FINGERPRINT}'); refusing to continue."
  rm -rf "${KEA_TMPDIR}"
  exit 1
fi
KEA_KEYRING="/usr/share/keyrings/isc-kea-3-0-archive-keyring.gpg"
install -d -m 0755 /usr/share/keyrings
if ! gpg --batch --yes --homedir "${KEA_GNUPGHOME}" --dearmor -o "${KEA_KEYRING}" "${KEA_KEY_FILE}" 2>/dev/null; then
  msg_error "Failed to install the ISC Kea repository keyring; refusing to continue."
  rm -rf "${KEA_TMPDIR}"
  exit 1
fi
chmod 0644 "${KEA_KEYRING}"
rm -rf "${KEA_TMPDIR}"

KEA_CODENAME="$(awk -F= '/^VERSION_CODENAME=/{print $2; exit}' /etc/os-release 2>/dev/null || true)"
if [[ ! "${KEA_CODENAME}" =~ ^[a-z][a-z0-9-]*$ ]]; then
  msg_error "Could not determine the Debian codename from /etc/os-release; refusing to continue."
  exit 1
fi
printf '%s\n' "deb [signed-by=${KEA_KEYRING}] https://dl.cloudsmith.io/public/isc/kea-3-0/deb/debian ${KEA_CODENAME} main" >/etc/apt/sources.list.d/isc-kea-3-0.list
chmod 0644 /etc/apt/sources.list.d/isc-kea-3-0.list
$STD apt-get update
msg_ok "Added ISC Kea Apt Repository"

msg_info "Installing Kea DHCP"
# Pin via apt: resolve the repository candidate and install that
# exact version string, so the installed build is reproducible
# from the repository state at install time.
kea_candidate="$(apt-cache policy isc-kea-dhcp4 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
if [[ -z "${kea_candidate}" || "${kea_candidate}" == "(none)" ]]; then
  msg_error "No isc-kea-dhcp4 candidate offered by the configured apt sources; refusing to continue."
  exit 1
fi
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y "isc-kea-dhcp4=${kea_candidate}"
msg_ok "Installed Kea DHCP"

msg_info "Configuring Kea DHCP"
if ! dpkg-query -W -f='${Status}' isc-kea-dhcp4 2>/dev/null | grep -q "install ok installed"; then
  msg_error "isc-kea-dhcp4 package is not installed; aborting"
  exit 1
fi

# The Debian package ships the service as isc-kea-dhcp4-server.service
# (the short kea-dhcp4 name is only an alias on some releases);
# resolve the unit that actually exists on this system.
KEA_SERVICE="isc-kea-dhcp4-server"
if ! systemctl cat isc-kea-dhcp4-server.service >/dev/null 2>&1; then
  KEA_SERVICE="kea-dhcp4"
fi

# Seed the minimal configuration only when no operator config
# existed before apt ran (KEA_CONFIG_PREEXISTED above). The seed
# deliberately defines NO subnet: the server starts and answers
# its loopback API, but leases nothing until the operator adds a
# subnet4 block for their LAN (a commented example is included).
# The stock Debian file listens on no interface and defines no
# control-sockets entries; this seed listens on all interfaces
# and exposes the per-daemon direct API (the kea-ctrl-agent was
# deprecated in Kea 3.0 and removed in Kea 3.2) on loopback only.
if [[ "${KEA_CONFIG_PREEXISTED}" != "1" ]]; then
  msg_info "Writing default Kea DHCP configuration"
  mkdir -p /etc/kea
  cat <<'EOF' >/etc/kea/kea-dhcp4.conf
{
    // Kea DHCPv4 configuration seeded by the Heretek-AI ProxmoxVE installer.
    // Validate after edits with: kea-dhcp4 -t /etc/kea/kea-dhcp4.conf
    // Then restart the service: systemctl restart isc-kea-dhcp4-server
    //
    // This seed defines NO subnet yet, so the server starts but
    // leases nothing. DHCP also needs layer-2 broadcast reach to
    // your LAN: attach this container to a vmbr bridge on the LAN
    // segment you serve, and run exactly one DHCP server per segment.
    "Dhcp4": {
        "interfaces-config": {
            "interfaces": [ "*" ]
        },

        // Management API (direct API, Kea 3.x): a Unix socket for
        // local tools plus an HTTP socket bound to loopback only,
        // for the installer's readiness probe and local tooling.
        // Do not bind this to a LAN interface without securing it:
        // anyone who can reach the API can reconfigure the server.
        // (The old kea-ctrl-agent on port 8000 is gone in Kea 3.x;
        // each daemon serves its own direct API now.)
        "control-sockets": [
            {
                "socket-type": "unix",
                "socket-name": "/var/run/kea/kea4-ctrl-socket"
            },
            {
                "socket-type": "http",
                "socket-address": "127.0.0.1",
                "socket-port": 8004
            }
        ],

        // Lease storage: the memfile backend persists leases to a
        // CSV file under the Kea state directory (/var/lib/kea/).
        "lease-database": {
            "type": "memfile",
            "persist": true,
            "name": "kea-leases4.csv"
        },

        "valid-lifetime": 86400,
        "renew-timer": 43200,
        "rebind-timer": 75600

        // Example subnet (disabled). Uncomment, adapt the subnet,
        // pool, routers and DNS values to your LAN, then validate
        // and restart. The interface the packets arrive on must
        // match one of the interfaces-config entries above.
        // "subnet4": [
        //     {
        //         "id": 1,
        //         "subnet": "192.168.10.0/24",
        //         "pools": [ { "pool": "192.168.10.100 - 192.168.10.200" } ],
        //         "option-data": [
        //             { "name": "routers", "data": "192.168.10.1" },
        //             { "name": "domain-name-servers", "data": "192.168.10.1" }
        //         ]
        //     }
        // ]
    }
}
EOF
  # The package runs the daemon as the _kea user (0640 via
  # dpkg-statoverride on reinstall); keep the seed readable by it.
  # If the group/user is absent, fall back to world-readable like
  # the stock file so Kea can still read it.
  if id _kea >/dev/null 2>&1; then
    chown _kea:_kea /etc/kea/kea-dhcp4.conf
    chmod 640 /etc/kea/kea-dhcp4.conf
  else
    chmod 644 /etc/kea/kea-dhcp4.conf
  fi
  msg_ok "Wrote default Kea DHCP configuration to /etc/kea/kea-dhcp4.conf"
fi

mkdir -p /var/lib/kea /var/log/kea /var/run/kea

# Validate the effective configuration (seeded, or a preserved
# operator file on reinstall) before (re)starting anything, so
# an invalid edit surfaces here instead of as a dead service.
if ! kea-dhcp4 -t /etc/kea/kea-dhcp4.conf >/dev/null 2>&1; then
  msg_error "Kea DHCP configuration is invalid. Details with: kea-dhcp4 -t /etc/kea/kea-dhcp4.conf"
  exit 1
fi
msg_ok "Kea DHCP configuration is valid"

msg_info "Starting Kea DHCP Service"
$STD systemctl enable -q "${KEA_SERVICE}"
if ! $STD systemctl restart "${KEA_SERVICE}"; then
  msg_error "Failed to restart ${KEA_SERVICE}. Check: journalctl -u ${KEA_SERVICE}"
  exit 1
fi

# Bounded direct-API readiness probe: the daemon must answer
# version-get on its loopback HTTP control socket (seeded at
# 127.0.0.1:8004) before success is reported. This is a loopback
# probe only; it proves the daemon is up, not that it can serve
# DHCP clients (that needs a subnet4 and LAN broadcast reach).
kea_probe_out=""
kea_deadline=$((SECONDS + 30))
while ((SECONDS < kea_deadline)); do
  kea_probe_out="$(curl -sS --max-time 3 -X POST -H 'Content-Type: application/json' -d '{"command":"version-get"}' http://127.0.0.1:8004/ 2>/dev/null || true)"
  if printf '%s' "${kea_probe_out}" | grep -Eq '"result"[[:space:]]*:[[:space:]]*0[,}]'; then
    break
  fi
  sleep 1
done
if ! printf '%s' "${kea_probe_out}" | grep -Eq '"result"[[:space:]]*:[[:space:]]*0[,}]'; then
  msg_error "Kea DHCP did not answer the loopback API (127.0.0.1:8004) within 30 seconds. Check: journalctl -u ${KEA_SERVICE}"
  exit 1
fi
msg_ok "Kea DHCP is healthy (loopback API 127.0.0.1:8004)"

# Version marker is written only after the verified start above,
# so a failed first boot is retried on reinstall instead of
# being recorded as a successful install.
kea_version="$(dpkg-query -W -f='${Version}' isc-kea-dhcp4 2>/dev/null || true)"
if [[ -z "${kea_version}" ]]; then
  msg_error "Could not read the installed isc-kea-dhcp4 version; not writing the version marker."
  exit 1
fi
printf '%s\n' "${kea_version}" >"$HOME/.kea-dhcp"

motd_ssh
customize
cleanup_lxc

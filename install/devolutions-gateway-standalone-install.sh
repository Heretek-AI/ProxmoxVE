#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Devolutions/devolutions-gateway
# Devolutions Gateway standalone (clientless webapp edition).
# The upstream .deb ships the gateway service with the standalone
# web application built in; this variant configures it for
# standalone/Custom authentication use by default.

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

msg_info "Installing Dependencies"
$STD apt-get install -y \
  argon2 \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# Standalone web application user (Custom authentication). Prefer an
# exported var_dgw_password or answer the prompt; never guess one
# silently. Unattended runs generate a random password into a 0600
# file next to the config so the operator can still sign in.
var_dgw_user="${var_dgw_user:-admin}"
if [[ ! "$var_dgw_user" =~ ^[A-Za-z0-9._-]+$ ]]; then
  msg_error "Invalid var_dgw_user: ${var_dgw_user}"
  exit 1
fi
dgw_generated_password=""
if [[ -z "${var_dgw_password:-}" ]]; then
  if (: </dev/tty >/dev/tty) 2>/dev/null; then
    echo "${TAB3}Devolutions Gateway standalone webapp needs a password for user ${var_dgw_user}." >/dev/tty
    read -r -s -p "${TAB3}Password for ${var_dgw_user} (leave empty to generate one): " var_dgw_password </dev/tty
    echo >/dev/tty
  fi
  if [[ -z "${var_dgw_password:-}" ]]; then
    var_dgw_password="$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | cut -c1-20)"
    dgw_generated_password="yes"
  fi
fi
if [[ "${#var_dgw_password}" -lt 8 ]]; then
  msg_error "Webapp password must be at least 8 characters"
  exit 1
fi

# Hostname used for the generated TLS certificate SAN and Hostname in
# gateway.json. Unset means hostname(1) + the container IP.
var_dgw_hostname="${var_dgw_hostname:-}"
if [[ -n "${var_dgw_hostname}" ]] && [[ ! "${var_dgw_hostname}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
  msg_error "Invalid var_dgw_hostname: ${var_dgw_hostname}"
  exit 1
fi

# Downloads the official Devolutions Gateway .deb for a release version
# (without the leading "v") and installs it. Every file is checked
# against the SHA256 digests published in the release "checksums"
# asset; a mismatch or a missing digest refuses the install.
# Args: <version>
devolutions_gateway_install_deb() {
  local version="$1"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid Devolutions Gateway version: $version"
    return 1
  }
  local arch asset base_url workdir expected actual
  case "$(dpkg --print-architecture)" in
  amd64) arch="x64" ;;
  arm64) arch="arm64" ;;
  *)
    msg_error "Unsupported architecture: $(dpkg --print-architecture) (only amd64 and arm64 have .deb packages)"
    return 1
    ;;
  esac
  asset="devolutions-gateway-${version}-${arch}.deb"
  base_url="https://github.com/Devolutions/devolutions-gateway/releases/download/v${version}"
  workdir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '${workdir}'" RETURN

  msg_info "Downloading ${asset}"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 \
    -o "${workdir}/${asset}" "${base_url}/${asset}" || return 1
  msg_ok "Downloaded ${asset}"

  msg_info "Verifying ${asset} against release checksums"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    -o "${workdir}/checksums" "${base_url}/checksums" || return 1
  expected="$(grep -i "  ${asset}\$" "${workdir}/checksums" | awk '{print tolower($1)}' | head -n 1 || true)"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "No SHA256 entry for ${asset} in release checksums; refusing to install"
    return 1
  }
  actual="$(sha256sum "${workdir}/${asset}" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    msg_error "SHA256 mismatch for ${asset} - refusing to install"
    return 1
  fi
  msg_ok "Verified ${asset}"

  # The updater sets this so the service is stopped only after the
  # package downloads and verifies, immediately before installation,
  # instead of being down for the whole download/retry window.
  if [[ "${DEVOLUTIONS_GATEWAY_STOP_BEFORE_INSTALL:-}" == "1" ]]; then
    systemctl stop devolutions-gateway 2>/dev/null || true
  fi

  msg_info "Installing Devolutions Gateway ${version}"
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${workdir}/${asset}" || return 1
  msg_ok "Installed Devolutions Gateway ${version}"
}

# /usr/bin/update calls this: resolves e.g. 2027.1.0, downloads and
# verifies the .deb, stops the service immediately before installing,
# and reinstalls. The .deb postinst preserves
# /etc/devolutions-gateway and restarts the service only when it was
# running, so the helper starts it explicitly and health-checks it
# (Type=simple start can return 0 before the gateway reads its config).
{
  cat <<'HDR'
#!/usr/bin/env bash
set -euo pipefail
msg_info() { echo "==> $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
HDR
  declare -f devolutions_gateway_install_deb
  cat <<'MAIN'
version="${1:?usage: devolutions-gateway-update <version>}"
case "$version" in
v*) version="${version#v}" ;;
*) ;;
esac
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { msg_error "Invalid Devolutions Gateway version: $version"; exit 1; }
msg_info "Updating Devolutions Gateway -> ${version}"
export DEVOLUTIONS_GATEWAY_STOP_BEFORE_INSTALL=1
devolutions_gateway_install_deb "$version"
systemctl start devolutions-gateway
dgw_ready=0
for _ in $(seq 1 30); do
  if curl -fsSL --proto '=https' --proto-redir '=https' --cacert /etc/devolutions-gateway/server.crt \
    --connect-timeout 5 --max-time 10 \
    https://127.0.0.1:7171/jet/health >/dev/null 2>&1; then
    dgw_ready=1
    break
  fi
  sleep 2
done
if [[ "${dgw_ready}" != "1" ]]; then
  msg_error "Devolutions Gateway health endpoint did not become ready after update"
  exit 1
fi
echo "Devolutions Gateway ${version} installed"
MAIN
} >/usr/local/bin/devolutions-gateway-update
chmod +x /usr/local/bin/devolutions-gateway-update

msg_info "Installing Devolutions Gateway"
# Pinned first release with Linux .deb packages and the standalone
# webapp (v2027.1.0, published 2026-12-09). Updates resolve newer
# releases through the ct update_script check_for_gh_release path.
devolutions_gateway_install_deb "2027.1.0"
echo "2027.1.0" >"${HOME:-/root}/.devolutions-gateway"
msg_ok "Installed Devolutions Gateway 2027.1.0"

msg_info "Generating Provisioner Keys"
DGW_CONFIG_DIR="/etc/devolutions-gateway"
if [[ ! -f "${DGW_CONFIG_DIR}/provisioner.key" ]]; then
  openssl genrsa -out "${DGW_CONFIG_DIR}/provisioner.key" 2048
fi
if [[ ! -f "${DGW_CONFIG_DIR}/provisioner.pem" ]]; then
  openssl rsa -in "${DGW_CONFIG_DIR}/provisioner.key" -pubout -out "${DGW_CONFIG_DIR}/provisioner.pem"
fi
chmod 600 "${DGW_CONFIG_DIR}/provisioner.key"
chmod 644 "${DGW_CONFIG_DIR}/provisioner.pem"
msg_ok "Generated Provisioner Keys"

msg_info "Generating TLS Certificate"
dgw_san="DNS:localhost, IP:127.0.0.1"
dgw_host_for_cert="$(hostname -f 2>/dev/null || hostname)"
if [[ -n "${var_dgw_hostname}" ]]; then
  dgw_host_for_cert="${var_dgw_hostname}"
fi
if [[ "${dgw_host_for_cert}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
  dgw_san="DNS:${dgw_host_for_cert}, ${dgw_san}"
fi
if [[ "${dgw_host_for_cert}" == *.* ]]; then
  dgw_short="${dgw_host_for_cert%%.*}"
  if [[ "${dgw_short}" != "${dgw_host_for_cert}" ]]; then
    dgw_san="${dgw_san}, DNS:${dgw_short}"
  fi
else
  dgw_san="${dgw_san}, DNS:${dgw_host_for_cert}.local"
fi
dgw_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
if [[ "${dgw_ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  dgw_san="${dgw_san}, IP:${dgw_ip}"
fi
if [[ ! -f "${DGW_CONFIG_DIR}/server.crt" || ! -f "${DGW_CONFIG_DIR}/server.key" ]]; then
  openssl req -x509 -nodes -days 825 -newkey rsa:2048 \
    -subj "/CN=${dgw_host_for_cert}" \
    -addext "subjectAltName = ${dgw_san}" \
    -addext "extendedKeyUsage = serverAuth" \
    -keyout "${DGW_CONFIG_DIR}/server.key" \
    -out "${DGW_CONFIG_DIR}/server.crt"
fi
chmod 600 "${DGW_CONFIG_DIR}/server.key"
chmod 644 "${DGW_CONFIG_DIR}/server.crt"
msg_ok "Generated TLS Certificate"

msg_info "Configuring Devolutions Gateway"
if [[ ! -f "${DGW_CONFIG_DIR}/gateway.json" ]]; then
  /usr/bin/devolutions-gateway --config-init-only >/dev/null
fi
dgw_tmp="$(mktemp)"
jq \
  --arg hostname "${dgw_host_for_cert}" \
  '.Hostname = $hostname
   | .ProvisionerPublicKeyFile = "provisioner.pem"
   | .ProvisionerPrivateKeyFile = "provisioner.key"
   | .TlsCertificateFile = "server.crt"
   | .TlsPrivateKeyFile = "server.key"
   | .TlsVerifyStrict = true
   | .Listeners = [
       {"InternalUrl": "tcp://*:8181", "ExternalUrl": "tcp://*:8181"},
       {"InternalUrl": "https://*:7171", "ExternalUrl": "https://*:7171"}
     ]
   | .WebApp = {"Enabled": true, "Authentication": "Custom", "UsersFile": "users.txt"}' \
  "${DGW_CONFIG_DIR}/gateway.json" >"${dgw_tmp}"
mv "${dgw_tmp}" "${DGW_CONFIG_DIR}/gateway.json"
chmod 600 "${DGW_CONFIG_DIR}/gateway.json"

# Argon2id PHC hash for the standalone webapp user. The salt must be
# at least 8 bytes; reuse a fixed-width random salt per install.
if [[ ! -f "${DGW_CONFIG_DIR}/users.txt" ]]; then
  dgw_salt="$(openssl rand -hex 8)"
  dgw_hash="$(printf '%s' "${var_dgw_password}" | argon2 "${dgw_salt:0:16}" -e -id -t 2 -m 16 -p 1)"
  printf '%s:%s\n' "${var_dgw_user}" "${dgw_hash}" >"${DGW_CONFIG_DIR}/users.txt"
  chmod 600 "${DGW_CONFIG_DIR}/users.txt"
  if [[ -n "${dgw_generated_password}" ]]; then
    printf '%s\n' "${var_dgw_password}" >"${DGW_CONFIG_DIR}/.webapp-initial-password"
    chmod 600 "${DGW_CONFIG_DIR}/.webapp-initial-password"
    msg_info "Generated initial webapp password stored in ${DGW_CONFIG_DIR}/.webapp-initial-password (delete after first login)"
  fi
fi
chmod 600 "${DGW_CONFIG_DIR}/users.txt"
unset var_dgw_password
chmod 750 "${DGW_CONFIG_DIR}"
msg_ok "Configured Devolutions Gateway"

msg_info "Starting Devolutions Gateway Service"
systemctl enable devolutions-gateway 2>/dev/null || true
systemctl restart devolutions-gateway || systemctl start devolutions-gateway
msg_info "Waiting for Devolutions Gateway Health Endpoint"
# Wait for the 7171 listener to accept TCP first, then for the
# HTTPS health endpoint to return success. A bare `systemctl start`
# can return before the service has read its config and bound the
# port, so poll both the socket and the endpoint for up to ~3 minutes.
dgw_ready=0
dgw_listening=0
for _ in $(seq 1 90); do
  if [[ "${dgw_listening}" != "1" ]] && (ss -lnt 2>/dev/null | grep -q ':7171' || netstat -lnt 2>/dev/null | grep -q ':7171' || timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/7171' 2>/dev/null); then
    dgw_listening=1
  fi
  if curl -fsSL --proto '=https' --proto-redir '=https' --cacert "${DGW_CONFIG_DIR}/server.crt" \
    --connect-timeout 5 --max-time 10 \
    https://127.0.0.1:7171/jet/health >/dev/null 2>&1; then
    dgw_ready=1
    break
  fi
  sleep 2
done
if [[ "${dgw_ready}" != "1" ]]; then
  msg_error "Devolutions Gateway health endpoint did not become ready on https://127.0.0.1:7171/jet/health within ~3 minutes (listening=${dgw_listening})"
  echo "--- systemctl status devolutions-gateway ---" >&2
  systemctl status devolutions-gateway --no-pager >&2 || true
  echo "--- journalctl -u devolutions-gateway ---" >&2
  journalctl -u devolutions-gateway --no-pager -n 50 >&2 || true
  echo "--- listening sockets ---" >&2
  ss -lntp 2>/dev/null | grep -E '7171|devolutions' >&2 || ss -lnt >&2 || true
  exit 1
fi
msg_ok "Started Devolutions Gateway Service"

motd_ssh
customize
cleanup_lxc

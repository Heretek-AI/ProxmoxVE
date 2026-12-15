#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/owncloud/ocis

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
# Installer exception to the ct bootstrap rule (AGENTS.md): this script
# runs inside the guest, fed FUNCTIONS_FILE_PATH by the host launcher, so
# the host-side community-scripts/core build functions must not be sourced
# here; the guest contract below is the initialization instead.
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
  jq \
  openssl
msg_ok "Installed Dependencies"

msg_info "Creating ownCloud Infinite Scale User"
if ! id ocis >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir /var/lib/ocis --shell /usr/sbin/nologin ocis
fi
mkdir -p /etc/ocis /var/lib/ocis /opt/ocis
chown ocis:ocis /var/lib/ocis
chmod 0750 /var/lib/ocis /etc/ocis
msg_ok "Created ownCloud Infinite Scale User"

# ownCloud Infinite Scale (oCIS) is a single upstream Go binary
# (ocis-<version>-linux-<arch>). Pinned to v8.2.4; the SHA-256 values below
# are the digests published with the GitHub release and are verified before
# the binary is installed (initial install and every update).
#
# Runtime model (upstream docs, /admin/deployment/general):
#   ocis init           generates /etc/ocis/ocis.yaml with per-install
#                       secrets (jwt, machine auth, LDAP bind passwords, ...)
#                       and creates the admin user; ADMIN_PASSWORD /
#                       --admin-password sets the initial admin password,
#                       otherwise a random one is printed.
#   ocis server         starts the fullstack runtime (embedded supervisor);
#                       the proxy serves the web UI on port 9200.
#   OCIS_URL            public URL incl. scheme/host/port (issuer for OIDC);
#                       there is no OCIS_DOMAIN variable in current oCIS.
#   OCIS_INSECURE=true  embedded self-signed certificates (this installer's
#                       default; point OCIS_URL at a real domain behind a
#                       TLS-terminating reverse proxy for production).
#   PROXY_HTTP_ADDR     proxy bind address (default port 9200). This
#                       installer binds loopback 127.0.0.1:9200 first, so a
#                       fresh container is not LAN-exposed with the
#                       self-signed certificate; widen it in
#                       /etc/ocis/ocis.env (with OCIS_URL matching) and
#                       restart the service to serve the LAN directly.
#   OCIS_CONFIG_DIR     /etc/ocis, OCIS_BASE_DATA_PATH /var/lib/ocis.
#
# The initial admin password is generated per install (never committed):
# it is passed to `ocis init` via the ADMIN_PASSWORD environment variable
# (not argv) and kept only in the mode-0600 config file ocis.yaml creates;
# the value itself is recorded in the mode-0600
# /etc/ocis/admin-password.txt for the operator. `ocis init` without
# OCIS_INSECURE would prompt interactively, so it is always set here.
OCIS_VERSION="8.2.4"
OCIS_SHA256_AMD64="7e2e53f2eef22d0ae4591535dcdb03d08f7b996d70b11aec0b8349e32d0e3ed5"
OCIS_SHA256_ARM64="f5330a994239b7164386251c34b791a68c89444ff0b14f31619b0485c5c04a0c"
export var_ocis_version="${var_ocis_version:-}"

msg_info "Creating ownCloud Infinite Scale Updater"
cat <<'EOF' >/usr/local/bin/ocis-update
#!/usr/bin/env bash
# Downloads the official ownCloud Infinite Scale (oCIS) linux binary for a
# release version, verifies its SHA-256 digest and installs it as
# /opt/ocis/ocis. Download and verification happen BEFORE the service is
# stopped; the previous binary is preserved until startup succeeds, so a
# failure before the swap leaves the running binary untouched, and a
# startup failure after the swap restores the previous binary and restarts
# it (EXIT trap) instead of leaving a stopped service. Version markers are
# written only after a successful start, so failures are retried.
# Usage: ocis-update [latest | [v]X.Y.Z]
# Pinned digests are valid for v8.2.4; other releases must publish a
# digest in the GitHub release asset metadata or the install fails closed.
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../download/<tag>/...) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/owncloud/ocis/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/owncloud/ocis/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid ownCloud Infinite Scale release tag: ${tag}" >&2
  exit 1
}
version="${tag#v}"

case "$(uname -m)" in
x86_64 | amd64) arch="amd64" ;;
aarch64 | arm64) arch="arm64" ;;
*)
  echo "ERROR: unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="ocis-${version}-linux-${arch}"
base_url="https://github.com/owncloud/ocis/releases/download/${tag}"

# Pinned digests for v8.2.4 (the release this installer shipped with);
# any other release must carry a digest in its asset metadata.
expected=""
if [[ "${version}" == "8.2.4" && "${arch}" == "amd64" ]]; then
  expected="7e2e53f2eef22d0ae4591535dcdb03d08f7b996d70b11aec0b8349e32d0e3ed5"
elif [[ "${version}" == "8.2.4" && "${arch}" == "arm64" ]]; then
  expected="f5330a994239b7164386251c34b791a68c89444ff0b14f31619b0485c5c04a0c"
fi
if [[ -z "${expected}" ]]; then
  expected="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "https://api.github.com/repos/owncloud/ocis/releases/tags/${tag}" 2>/dev/null |
    jq -r --arg asset "${asset}" \
    '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
  expected="${expected#sha256:}"
fi
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no published SHA-256 digest for ${asset} in release ${tag}; refusing to install unverified" >&2
  exit 1
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${base_url}/${asset}" -o "${tmpdir}/${asset}"
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}
chmod 755 "${tmpdir}/${asset}"
# `ocis version` prints the version but exits non-zero without a running
# runtime (no NATS), so check its output instead of its exit code.
version_output="$("${tmpdir}/${asset}" version 2>/dev/null || true)"
[[ "${version_output}" == *"${version}"* ]] || {
  echo "ERROR: downloaded ${asset} does not run on this host" >&2
  exit 1
}

# Download, verification and smoke test are complete and the running
# service is untouched until here. Preserve the previously installed
# binary (and its version markers) until the new binary has passed a
# readiness check: any failure after the stop restores the previous
# binary and restarts it (EXIT trap), and the version markers are
# written only after readiness passes, so a failed update is retried
# next run instead of being reported as already up to date.
service_stopped=0
was_active=0
swapped=0
had_previous=0
previous_dir=""
restore_on_failure() {
  local rc=$?
  trap - EXIT
  local restore_failed=0
  local staged_restore=""
  if [[ "${rc}" -ne 0 && "${swapped}" -eq 1 && "${had_previous}" -eq 1 ]]; then
    echo "ERROR: update failed after the binary swap; restoring previous ownCloud Infinite Scale binary" >&2
    # Stop the candidate before restoring: copying over a running
    # executable fails with ETXTBSY (and the failure was suppressed,
    # leaving the candidate running beside restored old markers,
    # after which cleanup deleted the backup). Restore via a staged
    # rename on the same filesystem instead of overwriting the live
    # path, and restart the restored service only if it was active
    # before the update (was_active).
    systemctl stop ocis 2>/dev/null || true
    if [[ -f "${previous_dir}/ocis" ]]; then
      staged_restore="/opt/ocis/.ocis.restore.$$"
      if cp -a "${previous_dir}/ocis" "${staged_restore}" 2>/dev/null && chmod 0755 "${staged_restore}" 2>/dev/null && mv -f "${staged_restore}" /opt/ocis/ocis 2>/dev/null; then
        :
      else
        restore_failed=1
        rm -f "${staged_restore}" 2>/dev/null || true
        echo "ERROR: failed to restore previous ownCloud Infinite Scale binary; backup retained at ${previous_dir}" >&2
      fi
    else
      restore_failed=1
    fi
    if [[ -f "${previous_dir}/VERSION" ]]; then
      cp -a "${previous_dir}/VERSION" /opt/ocis/VERSION 2>/dev/null || true
    else
      rm -f /opt/ocis/VERSION 2>/dev/null || true
    fi
    if [[ -f "${previous_dir}/.ocis" ]]; then
      cp -a "${previous_dir}/.ocis" "${HOME:-/root}/.ocis" 2>/dev/null || true
    else
      rm -f "${HOME:-/root}/.ocis" 2>/dev/null || true
    fi
    if [[ -f "${previous_dir}/.ocis.release" ]]; then
      cp -a "${previous_dir}/.ocis.release" "${HOME:-/root}/.ocis.release" 2>/dev/null || true
    else
      rm -f "${HOME:-/root}/.ocis.release" 2>/dev/null || true
    fi
    if [[ "${restore_failed}" -eq 0 ]]; then
      service_stopped="${was_active}"
    else
      # Restoration failed: leave the service stopped and retain the
      # backup below instead of deleting the only copy of the
      # previous release.
      service_stopped=0
    fi
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start ocis 2>/dev/null || true
  fi
  rm -rf "${tmpdir}" 2>/dev/null || true
  if [[ "${restore_failed}" -eq 0 && -n "${previous_dir}" ]]; then
    rm -rf "${previous_dir}" 2>/dev/null || true
  elif [[ -n "${previous_dir}" ]]; then
    echo "ERROR: previous ownCloud Infinite Scale backup retained at ${previous_dir}; restore manually with: cp -a ${previous_dir}/ocis /opt/ocis/ocis && systemctl start ocis" >&2
  fi
  exit "${rc}"
}
trap restore_on_failure EXIT

mkdir -p /opt/ocis
if systemctl is-active --quiet ocis 2>/dev/null; then
  was_active=1
  service_stopped=1
  systemctl stop ocis
fi
# Preserve the currently installed binary and version markers before the
# swap, so a failed startup can restore them (see restore_on_failure).
previous_dir="$(mktemp -d)"
if [[ -e /opt/ocis/ocis || -L /opt/ocis/ocis ]]; then
  had_previous=1
  cp -a /opt/ocis/ocis "${previous_dir}/ocis" || {
    echo "ERROR: failed to preserve installed ownCloud Infinite Scale binary for rollback" >&2
    exit 1
  }
fi
# Marker backups must succeed before the swap: a suppressed failure
# (e.g. temporary storage full) leaves no backup, and rollback would
# then treat the missing backup as proof the marker did not exist
# and delete the installed marker. Only genuinely absent markers
# skip the copy.
if [[ -f /opt/ocis/VERSION ]]; then
  cp -a /opt/ocis/VERSION "${previous_dir}/VERSION" || {
    echo "ERROR: failed to preserve VERSION marker for rollback" >&2
    exit 1
  }
fi
if [[ -f "${HOME:-/root}/.ocis" ]]; then
  cp -a "${HOME:-/root}/.ocis" "${previous_dir}/.ocis" || {
    echo "ERROR: failed to preserve .ocis marker for rollback" >&2
    exit 1
  }
fi
if [[ -f "${HOME:-/root}/.ocis.release" ]]; then
  cp -a "${HOME:-/root}/.ocis.release" "${previous_dir}/.ocis.release" || {
    echo "ERROR: failed to preserve .ocis.release marker for rollback" >&2
    exit 1
  }
fi
install -m 0755 "${tmpdir}/${asset}" /opt/ocis/ocis.new
mv -f /opt/ocis/ocis.new /opt/ocis/ocis
swapped=1
if [[ "${service_stopped}" -eq 1 ]]; then
  if ! systemctl start ocis; then
    echo "ERROR: ownCloud Infinite Scale ${tag} failed to start; restoring previous binary" >&2
    exit 1
  fi
  service_stopped=0
  # The unit is Type=simple: `systemctl start` can succeed before the
  # executable finishes initializing, so it does not prove `ocis
  # server` is serving. Require a bounded readiness probe of the
  # configured bind before committing the version markers or
  # discarding the backup; on failure the EXIT trap stops the
  # candidate and restores (and restarts) the previous release.
  # The initial-install path never reaches here (no unit exists yet,
  # so the service was not active and this block is skipped).
  probe_bind="127.0.0.1:9200"
  if [[ -r /etc/ocis/ocis.env ]]; then
    env_bind="$(awk -F= '/^PROXY_HTTP_ADDR=/{print substr($0, index($0, "=") + 1); exit}' /etc/ocis/ocis.env)"
    # systemd strips surrounding quotes from EnvironmentFile values when
    # loading ocis.env; mirror that here or the probe URL below keeps
    # the literal quote characters and curl rejects it.
    case "${env_bind}" in
      \"*\" | \'*\') env_bind="${env_bind:1:${#env_bind}-2}" ;;
    esac
    if [[ -n "${env_bind}" ]]; then
      probe_bind="${env_bind}"
    fi
  fi
  probe_host="${probe_bind%:*}"
  probe_port="${probe_bind##*:}"
  case "${probe_host}" in
  "" | 0.0.0.0 | "[::]" | "::") probe_host="127.0.0.1" ;;
  "["*"]")
    probe_host="${probe_host#[}"
    probe_host="${probe_host%]}"
    ;;
  esac
  if [[ "${probe_host}" == *:* ]]; then
    probe_url="https://[${probe_host}]:${probe_port}/"
  else
    probe_url="https://${probe_host}:${probe_port}/"
  fi
  ready=0
  for _ in $(seq 1 30); do
    if curl -kfsS --max-time 5 "${probe_url}" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 2
  done
  if [[ "${ready}" != "1" ]]; then
    echo "ERROR: ownCloud Infinite Scale ${tag} did not become ready at ${probe_url}; restoring previous binary" >&2
    exit 1
  fi
fi
# Startup succeeded and readiness passed: only now record the new
# version, so a failed update is retried instead of being mistaken
# for an already-current install.
echo "${version}" >/opt/ocis/VERSION
echo "${version}" >"${HOME:-/root}/.ocis"
printf 'v%s' "${version}" >"${HOME:-/root}/.ocis.release"
echo "Installed ownCloud Infinite Scale ${tag} (${arch})"
EOF
chmod +x /usr/local/bin/ocis-update
msg_ok "Created ownCloud Infinite Scale Updater"

msg_info "Installing ownCloud Infinite Scale Server (${OCIS_VERSION})"
$STD /usr/local/bin/ocis-update "${var_ocis_version:-${OCIS_VERSION}}"
msg_ok "Installed ownCloud Infinite Scale Server"

msg_info "Creating ownCloud Infinite Scale Config"
# Loopback-first by default: the proxy binds 127.0.0.1:9200 with the
# embedded self-signed certificate, so a fresh container is not
# LAN-exposed. Set var_ocis_bind (e.g. 0.0.0.0:9200) and/or var_ocis_url
# (e.g. https://<ip-or-domain>:9200) at install time to serve the LAN or a
# domain directly; for a public domain, put a TLS-terminating reverse
# proxy in front and keep the loopback bind. OCIS_URL is the OIDC issuer:
# changing it after first start invalidates existing sessions/tokens.
ocis_url="${var_ocis_url:-https://localhost:9200}"
ocis_bind="${var_ocis_bind:-127.0.0.1:9200}"
cat <<EOF >/etc/ocis/ocis.env
# ownCloud Infinite Scale runtime environment (loaded by ocis.service).
# Loopback-first bind: widen PROXY_HTTP_ADDR (and OCIS_URL to match) to
# serve the LAN directly, or terminate TLS at a reverse proxy.
# Changing OCIS_URL after first start changes the OIDC issuer: existing
# sessions/tokens are invalidated and clients must re-authenticate.
OCIS_CONFIG_DIR=/etc/ocis
OCIS_BASE_DATA_PATH=/var/lib/ocis
OCIS_INSECURE=true
OCIS_URL=${ocis_url}
PROXY_HTTP_ADDR=${ocis_bind}
EOF
chmod 0644 /etc/ocis/ocis.env

if [[ ! -f /etc/ocis/ocis.yaml ]]; then
  msg_info "Initialising ownCloud Infinite Scale"
  # Per-install admin password, generated here and never committed. It is
  # passed via the ADMIN_PASSWORD environment variable (ocis init maps it
  # to --admin-password), never as argv, and only the generated ocis.yaml
  # (mode 0600 below) plus the mode-0600 admin-password.txt keep a copy.
  OCIS_ADMIN_PASSWORD="$(openssl rand -base64 24)"
  if [[ -z "${OCIS_ADMIN_PASSWORD}" ]]; then
    msg_error "Failed to generate an initial admin password; refusing to start with a random printed one."
    exit 1
  fi
  # shellcheck source=/dev/null
  (
    umask 077
    set -a
    . /etc/ocis/ocis.env
    set +a
    ADMIN_PASSWORD="${OCIS_ADMIN_PASSWORD}" HOME=/var/lib/ocis \
      /opt/ocis/ocis init --config-path /etc/ocis --insecure true
  )
  if [[ ! -f /etc/ocis/ocis.yaml ]]; then
    msg_error "ocis init did not produce /etc/ocis/ocis.yaml"
    exit 1
  fi
  printf '%s\n' "${OCIS_ADMIN_PASSWORD}" >/etc/ocis/admin-password.txt
  unset OCIS_ADMIN_PASSWORD
  chmod 0600 /etc/ocis/admin-password.txt /etc/ocis/ocis.yaml
  chown -R ocis:ocis /etc/ocis /var/lib/ocis
  msg_ok "Initialised ownCloud Infinite Scale"
else
  chmod 0600 /etc/ocis/ocis.yaml
  chown -R ocis:ocis /etc/ocis /var/lib/ocis
  msg_ok "ownCloud Infinite Scale config already present; kept existing secrets"
fi
msg_ok "Configured ownCloud Infinite Scale"

msg_info "Creating ownCloud Infinite Scale Service"
cat <<'EOF' >/etc/systemd/system/ocis.service
[Unit]
Description=ownCloud Infinite Scale (oCIS) fullstack server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ocis
Group=ocis
EnvironmentFile=-/etc/ocis/ocis.env
Environment=HOME=/var/lib/ocis
WorkingDirectory=/var/lib/ocis
ExecStart=/opt/ocis/ocis server
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/etc/ocis /var/lib/ocis /opt/ocis

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable --now ocis
msg_ok "Created ownCloud Infinite Scale Service"

msg_info "Waiting for ownCloud Infinite Scale"
# Probe the configured listener, not a fixed loopback endpoint: the bind
# may name a specific LAN address or a non-default port, in which case
# oCIS never answers on 127.0.0.1:9200 even though it is running.
ocis_probe_host="${ocis_bind%:*}"
ocis_probe_port="${ocis_bind##*:}"
case "${ocis_probe_host}" in
"" | 0.0.0.0 | "[::]" | "::") ocis_probe_host="127.0.0.1" ;;
"["*"]")
  ocis_probe_host="${ocis_probe_host#[}"
  ocis_probe_host="${ocis_probe_host%]}"
  ;;
esac
if [[ "${ocis_probe_host}" == *:* ]]; then
  ocis_probe_url="https://[${ocis_probe_host}]:${ocis_probe_port}/"
else
  ocis_probe_url="https://${ocis_probe_host}:${ocis_probe_port}/"
fi
ocis_ready=0
for _ in $(seq 1 30); do
  if curl -kfsS --max-time 5 "${ocis_probe_url}" >/dev/null 2>&1; then
    ocis_ready=1
    break
  fi
  sleep 2
done
if [[ "${ocis_ready}" != "1" ]]; then
  msg_error "ownCloud Infinite Scale did not become ready at ${ocis_probe_url} (see: journalctl -u ocis)"
  exit 1
fi
msg_ok "Started ownCloud Infinite Scale"

motd_ssh
customize
cleanup_lxc

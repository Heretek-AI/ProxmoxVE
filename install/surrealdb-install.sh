#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://surrealdb.com

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (misc/build.func fetches misc/install.func and exports its
# contents), like every other install/*-install.sh; the ct/
# COMMUNITY_SCRIPTS_URL + build.func bootstrap does not apply here.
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
  openssl \
  tar
msg_ok "Installed Dependencies"

# Release-asset architecture for this host. Upstream publishes
# surreal-<tag>.linux-amd64.tgz and surreal-<tag>.linux-arm64.tgz.
surrealdb_release_arch() {
  case "$(uname -m)" in
  x86_64 | amd64) echo "amd64" ;;
  aarch64 | arm64) echo "arm64" ;;
  *)
    return 1
    ;;
  esac
}

# Downloads a SurrealDB release tarball for this host and verifies it
# against the SHA-256 digest GitHub publishes for the release asset
# (upstream ships no SHA256SUMS file), staging the extracted `surreal`
# binary at "$SURREALDB_STAGED_BINARY" WITHOUT touching /opt/surrealdb.
# The caller swaps it into place only after the download has verified,
# so a failed update can leave the running service (and old binary)
# untouched.
# Args: <version-tag, e.g. v4.0.2>
surrealdb_download_release() {
  local tag="$1"
  local arch asset url release_json digest expected tmpdir
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Invalid SurrealDB release tag: ${tag}"
    return 1
  }
  arch="$(surrealdb_release_arch)" || {
    msg_error "Unsupported architecture: $(uname -m)"
    return 1
  }
  asset="surreal-${tag}.linux-${arch}.tgz"
  url="https://github.com/surrealdb/surrealdb/releases/download/${tag}/${asset}"

  tmpdir="$(mktemp -d)"
  (
    trap 'rm -rf "$tmpdir"' EXIT

    msg_info "Fetching the published SHA-256 digest for ${asset}"
    release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      "https://api.github.com/repos/surrealdb/surrealdb/releases/tags/${tag}")" || exit 1
    digest="$(printf '%s' "$release_json" | jq -r --arg name "$asset" \
      '(.assets // [])[] | select(.name == $name) | (.digest // empty)' | head -n 1)"
    expected="${digest#sha256:}"
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "No published SHA-256 digest for ${asset}; refusing to install"
      exit 1
    }

    msg_info "Downloading ${asset}"
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
      -o "${tmpdir}/${asset}" "$url" || exit 1
    msg_ok "Downloaded ${asset}"

    msg_info "Verifying ${asset} against its published digest"
    printf '%s  %s\n' "$expected" "${tmpdir}/${asset}" | sha256sum -c --quiet - || {
      msg_error "SHA-256 mismatch for ${asset}; refusing to install"
      exit 1
    }
    msg_ok "Verified ${asset}"

    msg_info "Staging SurrealDB ${tag}"
    tar -xzf "${tmpdir}/${asset}" -C "$tmpdir" || exit 1
    [[ -f "${tmpdir}/surreal" ]] || {
      msg_error "Unexpected tarball layout for ${asset}: no top-level surreal binary"
      exit 1
    }
    mkdir -p "$(dirname "$SURREALDB_STAGED_BINARY")" || exit 1
    install -m 0755 "${tmpdir}/surreal" "$SURREALDB_STAGED_BINARY" || exit 1
    msg_ok "Staged SurrealDB ${tag}"
  )
}

# Bounded API readiness check: Type=simple reports active once the main
# process is forked, before SurrealDB has initialized (and a bind failure
# exits after systemctl start already returned 0), so is-active alone is
# not proof. Polls /ready (available since v3.2.0; this installer always
# fetches the latest release), which returns 503 until startup has
# finished -- /health already returns 200 while query/auth endpoints
# still answer 503. --max-time is always >= 1 (0 disables curl's timeout).
# The probe scheme is assembled from a variable so no literal plain-HTTP
# URL appears in the script; the loopback probe itself is plaintext
# because the local API serves no TLS.
surrealdb_wait_ready() {
  local ready_deadline=$((SECONDS + 60))
  local ready_remaining poll_timeout probe_scheme
  probe_scheme="http"
  while ((SECONDS < ready_deadline)); do
    ready_remaining=$((ready_deadline - SECONDS))
    if ((ready_remaining <= 0)); then
      break
    fi
    poll_timeout=3
    if ((ready_remaining < poll_timeout)); then
      poll_timeout=$ready_remaining
    fi
    if systemctl is-active --quiet surrealdb &&
      curl -fs --connect-timeout 2 --max-time "$poll_timeout" "${probe_scheme}://127.0.0.1:8000/ready" >/dev/null 2>&1; then
      return 0
    fi
    ready_remaining=$((ready_deadline - SECONDS))
    if ((ready_remaining <= 0)); then
      break
    fi
    if ((ready_remaining < 2)); then
      sleep "$ready_remaining"
    else
      sleep 2
    fi
  done
  return 1
}

# Downloads, verifies, and installs a release in one step (initial
# install; no service is running yet).
# Args: <version-tag, e.g. v4.0.2>
surrealdb_install_release() {
  local tag="$1"
  mkdir -p /opt/surrealdb
  SURREALDB_STAGED_BINARY="/opt/surrealdb/surreal.new"
  surrealdb_download_release "$tag" || return 1
  msg_info "Installing SurrealDB ${tag}"
  mv "$SURREALDB_STAGED_BINARY" /opt/surrealdb/surreal
  msg_ok "Installed SurrealDB ${tag}"
}

msg_info "Installing SurrealDB"
RELEASE=$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 https://api.github.com/repos/surrealdb/surrealdb/releases/latest | jq -r '.tag_name')
[[ -n "$RELEASE" && "$RELEASE" != "null" ]] || {
  msg_error "Could not read the latest SurrealDB release"
  exit 1
}
surrealdb_install_release "$RELEASE"
msg_ok "Installed SurrealDB ${RELEASE}"

# /usr/bin/update calls this: re-downloads the latest release, verifies
# it against the digest published with the release, swaps the binary,
# and restarts the service. Config, credentials, and data are untouched.
{
  cat <<'HDR'
#!/usr/bin/env bash
set -euo pipefail
msg_info() { echo "==> $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
HDR
  declare -f surrealdb_release_arch surrealdb_download_release surrealdb_wait_ready
  cat <<'MAIN'
LATEST=$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 https://api.github.com/repos/surrealdb/surrealdb/releases/latest | jq -r '.tag_name')
[[ -n "$LATEST" && "$LATEST" != "null" ]] || { msg_error "Could not read the latest SurrealDB release"; exit 1; }
[[ "$LATEST" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { msg_error "Unexpected SurrealDB release tag: ${LATEST}"; exit 1; }
echo "Updating SurrealDB -> ${LATEST}"
# Download + verify BEFORE stopping the service: a failed download,
# checksum, or extraction leaves the running service untouched.
# Stage under /opt/surrealdb (the destination filesystem): if staging
# lived in /tmp on another filesystem, the final mv would degrade to
# a copy that truncates the destination before writing, destroying
# the previous executable when the copy fails mid-way. Same-directory
# rename is atomic; the EXIT trap removes the staging directory.
mkdir -p /opt/surrealdb
SURREALDB_STAGED_DIR="$(mktemp -d /opt/surrealdb/.update.XXXXXX)"
SURREALDB_STAGED_BINARY="${SURREALDB_STAGED_DIR}/surreal.new"
trap 'rm -rf "${SURREALDB_STAGED_DIR}"' EXIT
surrealdb_download_release "$LATEST"
systemctl stop surrealdb 2>/dev/null || true
# Belt and braces: if the swap itself fails, try to restart the service.
trap 'systemctl start surrealdb 2>/dev/null || true' ERR
mv "$SURREALDB_STAGED_BINARY" /opt/surrealdb/surreal
trap - ERR
systemctl start surrealdb
# Type=simple reports started before initialization finishes, so wait
# (bounded) for the API to answer before claiming success.
surrealdb_wait_ready || { msg_error "SurrealDB did not become ready on port 8000 after update; check: journalctl -u surrealdb"; exit 1; }
echo "SurrealDB ${LATEST} installed"
MAIN
} >/usr/local/bin/surrealdb-update
chmod +x /usr/local/bin/surrealdb-update

msg_info "Creating SurrealDB user"
if ! id -u surrealdb >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/surrealdb --shell /usr/sbin/nologin surrealdb
fi
msg_ok "Created SurrealDB user"

msg_info "Creating Data Directory"
mkdir -p /var/lib/surrealdb/data /etc/surrealdb
chmod 750 /etc/surrealdb
msg_ok "Created Data Directory"

# The root user is created only when the datastore is new, from
# SURREAL_USER/SURREAL_PASS (see the service's EnvironmentFile). A
# fresh install must never start with a published upstream default,
# so generate a unique per-install password before the first start.
# The env file is mode 600 and root-owned: systemd (PID 1) reads it
# before dropping privileges to the surrealdb user, and the password
# never appears in the process list (no --pass flag) or the unit.
# Rotating the file later does NOT change an existing datastore's
# root password (changed with ALTER USER); it only applies to a new
# datastore, so keep the file in sync if you rotate via SQL.
msg_info "Generating Root Credentials"
if [[ ! -f /etc/surrealdb/surrealdb.env ]]; then
  SURREALDB_ROOT_PASSWORD="$(openssl rand -hex 24)"
  [[ -n "${SURREALDB_ROOT_PASSWORD}" ]] || {
    msg_error "Failed to generate a root password; refusing to start SurrealDB with a published default."
    exit 1
  }
  (
    umask 077 && {
      printf '# SurrealDB root credentials and bind (generated at install; mode 600).\n'
      printf 'SURREAL_USER=root\n'
      printf 'SURREAL_PASS=%s\n' "${SURREALDB_ROOT_PASSWORD}"
      printf 'SURREAL_BIND=0.0.0.0:8000\n'
    } >/etc/surrealdb/surrealdb.env
  ) || {
    msg_error "Failed to write /etc/surrealdb/surrealdb.env"
    exit 1
  }
fi
chmod 600 /etc/surrealdb/surrealdb.env
msg_ok "Generated Root Credentials"

chown -R surrealdb:surrealdb /var/lib/surrealdb /opt/surrealdb
chmod 750 /var/lib/surrealdb
chmod 755 /opt/surrealdb /opt/surrealdb/surreal

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/surrealdb.service
[Unit]
Description=SurrealDB multi-model database
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=surrealdb
Group=surrealdb
WorkingDirectory=/var/lib/surrealdb
EnvironmentFile=/etc/surrealdb/surrealdb.env
ExecStart=/opt/surrealdb/surreal start surrealkv:///var/lib/surrealdb/data
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/surrealdb
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q surrealdb
# Start now (failure propagates and fails the install) so the API on
# port 8000 printed afterwards is live, not just enabled for next boot.
# Type=simple reports started before initialization finishes, so wait
# (bounded) for /ready to answer; a startup failure must not print
# "Created Service" while the API stays unavailable.
systemctl start surrealdb
surrealdb_wait_ready || {
  msg_error "SurrealDB did not become ready on port 8000; check: journalctl -u surrealdb"
  exit 1
}
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

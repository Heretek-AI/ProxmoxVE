#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ferronweb.org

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
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating Ferron User"
id ferron >/dev/null 2>&1 || $STD useradd --create-home --home-dir /var/lib/ferron --shell /usr/sbin/nologin ferron
msg_ok "Created Ferron User"

# ferron-deploy downloads a Ferron release ZIP, verifies its SHA-256, and
# installs the binaries to /usr/sbin (the layout of upstream's GNU/Linux
# installer). With no checksum argument it verifies against the digest
# published in the GitHub release metadata instead, and refuses to deploy
# when no digest is available. Updates run it with the new release tag.
cat <<'EOF' >/usr/local/bin/ferron-deploy
#!/usr/bin/env bash
# Usage: ferron-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: ferron-deploy <version> [sha256]}"
version="${version#v}"
expected_sha="${2:-}"

case "$(uname -m)" in
  x86_64 | amd64) arch="x86_64" ;;
  aarch64 | arm64) arch="aarch64" ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

asset="ferron-${version}-${arch}-unknown-linux-gnu.zip"
url="https://github.com/ferronweb/ferron/releases/download/${version}/${asset}"

tmp="$(mktemp -d)"

# Preserve availability on any failure path: a failed download,
# checksum mismatch, corrupt archive, or half-finished install must
# leave the old binaries in place and the service running, never
# exited with the service stopped. Binaries are only replaced after
# the download is verified and the archive checked (below); once the
# replacement phase starts, the previous binaries are backed up first
# and restored here if any later step fails.
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    local bin
    for bin in ferron ferron-passwd ferron-precompress ferron-yaml2kdl; do
      if [[ -f "$tmp/backup/$bin" ]]; then
        cp -a "$tmp/backup/$bin" "/usr/sbin/$bin" 2>/dev/null || true
      elif [[ -f "$tmp/backup/.absent-$bin" ]]; then
        rm -f "/usr/sbin/$bin" 2>/dev/null || true
      fi
      # Remove this invocation's /usr/sbin staging files (created just
      # above; a failed rename leaves them outside $tmp, where the
      # rm -rf below would not reach them).
      rm -f "/usr/sbin/$bin.tmp.$$" 2>/dev/null || true
    done
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start ferron 2>/dev/null || true
    fi
  fi
  rm -rf "$tmp" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

echo "Downloading ${asset}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$url" -o "$tmp/$asset"

if [[ -z "$expected_sha" ]]; then
  expected_sha=$(curl -fsSL --proto '=https' --tlsv1.2 \
    "https://api.github.com/repos/ferronweb/ferron/releases/tags/${version}" |
    jq -r --arg asset "$asset" '.assets[] | select(.name == $asset) | .digest // empty' |
    sed 's/^sha256://')
fi
[[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] || {
  echo "No published SHA-256 for ${asset}; refusing to deploy" >&2
  exit 1
}
echo "${expected_sha}  $tmp/$asset" | sha256sum -c --quiet - || {
  echo "SHA-256 mismatch for ${asset}; refusing to deploy" >&2
  exit 1
}

mkdir -p "$tmp/extracted"
unzip -qo "$tmp/$asset" -d "$tmp/extracted"
[[ -x "$tmp/extracted/ferron" ]] || {
  echo "ferron binary missing in ${asset}" >&2
  exit 1
}
# Back up every binary about to be replaced before touching any of
# them, then install via a temporary file + rename in /usr/sbin so a
# failure mid-loop cannot leave a mixed old/new set behind (the EXIT
# trap above restores these backups and restarts the service).
mkdir -p "$tmp/backup"
for bin in ferron ferron-passwd ferron-precompress ferron-yaml2kdl; do
  if [[ -x "$tmp/extracted/$bin" ]]; then
    if [[ -e "/usr/sbin/$bin" ]]; then
      # Copy via a staging name and rename only on success: a copy that
      # fails mid-write (e.g. /tmp full) must not leave a partial backup
      # behind for the EXIT trap to restore over the intact binary.
      cp -a "/usr/sbin/$bin" "$tmp/backup/.$bin staging"
      mv -f "$tmp/backup/.$bin staging" "$tmp/backup/$bin"
    else
      : >"$tmp/backup/.absent-$bin"
    fi
  fi
done
for bin in ferron ferron-passwd ferron-precompress ferron-yaml2kdl; do
  if [[ -x "$tmp/extracted/$bin" ]]; then
    install -m 0755 "$tmp/extracted/$bin" "/usr/sbin/$bin.tmp.$$"
    mv -f "/usr/sbin/$bin.tmp.$$" "/usr/sbin/$bin"
  fi
done

# Populate the web root with the bundled default site without overwriting
# files that are already there (an update must not clobber a served site).
if [[ ! -f /var/www/ferron/index.html ]]; then
  mkdir -p /var/www/ferron
  cp -rn "$tmp/extracted/wwwroot/." /var/www/ferron/
fi
if id ferron >/dev/null 2>&1; then
  chown -R ferron:ferron /var/www/ferron
fi

echo "$version" >"${HOME:-/root}/.ferron"

# Success path: no staging files remain (every rename consumed its
# staging file), but remove any stragglers defensively.
for bin in ferron ferron-passwd ferron-precompress ferron-yaml2kdl; do
  rm -f "/usr/sbin/$bin.tmp.$$"
done
EOF
chmod +x /usr/local/bin/ferron-deploy

# Ferron 2.8.1 release ZIPs (github.com/ferronweb/ferron tag 2.8.1).
FERRON_VERSION="2.8.1"
case "$(uname -m)" in
x86_64 | amd64) FERRON_SHA256="3cf41cb1758c9fc653354a7fa5be2ca88a10a03a764cd82df67545216a3c5302" ;;
aarch64 | arm64) FERRON_SHA256="d4b5174146cbbd57a83f61b52dc2f969c5afbcaeb212531416ae7d5aa9769d07" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Ferron ${FERRON_VERSION}"
$STD /usr/local/bin/ferron-deploy "$FERRON_VERSION" "$FERRON_SHA256"
msg_ok "Installed Ferron ${FERRON_VERSION}"

msg_info "Configuring Ferron"
mkdir -p /var/log/ferron
if [[ ! -f /etc/ferron.kdl ]]; then
  cat <<'EOF' >/etc/ferron.kdl
// Ferron configuration. Documentation: https://ferron.sh/docs/v2/configuration/fundamentals
// Reload after changes with: systemctl reload ferron

globals {
  // Log requests and errors into log files
  log "/var/log/ferron/access.log"
  error_log "/var/log/ferron/error.log"
}

// Catch-all HTTP host on port 80.
// Replace ":80" with your domain name (pointing to this server) to use HTTPS:
// Ferron then obtains a TLS certificate automatically (Let's Encrypt by default).
:80 {
  root "/var/www/ferron"
}
EOF
fi
chown -R ferron:ferron /var/log/ferron /var/www/ferron /var/lib/ferron
find /var/log/ferron /var/www/ferron -type d -exec chmod 755 {} +
find /var/log/ferron /var/www/ferron -type f -exec chmod 644 {} +
msg_ok "Configured Ferron"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/ferron.service
[Unit]
Description=Ferron web server
After=network.target

[Service]
Type=simple
User=ferron
ExecStart=/usr/sbin/ferron -c /etc/ferron.kdl
ExecReload=kill -HUP $MAINPID
Restart=on-failure
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl enable --now ferron
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

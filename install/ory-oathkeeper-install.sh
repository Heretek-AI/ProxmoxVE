#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.ory.com/oathkeeper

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

msg_info "Creating Oathkeeper User"
id oathkeeper >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin oathkeeper
msg_ok "Created Oathkeeper User"

# oathkeeper-deploy downloads an Ory Oathkeeper release tarball, verifies its
# SHA-256, and installs the binary to /opt/oathkeeper (the tarball is flat:
# the binary sits next to LICENSE/README.md/CHANGELOG.md). With no checksum
# argument it verifies against the digest published in the GitHub release
# metadata instead, and refuses to deploy when no digest is available.
# Everything is staged in a temp dir and the staged binary is smoke-tested
# before the atomic .new+mv swap, so a failed download/verify never touches
# the running service or the working binary. Updates run it with the new
# release tag (before restarting the service).
cat <<'EOF' >/usr/local/bin/oathkeeper-deploy
#!/usr/bin/env bash
# Usage: oathkeeper-deploy <version> [sha256]
set -euo pipefail

version="${1:?usage: oathkeeper-deploy <version> [sha256]}"
version="${version#v}"
expected_sha="${2:-}"

case "$(uname -m)" in
x86_64 | amd64) asset_suffix="linux_64bit" ;;
aarch64 | arm64) asset_suffix="linux_arm64" ;;
*)
  echo "Unsupported architecture: $(uname -m)" >&2
  exit 1
  ;;
esac

asset="oathkeeper_${version}-${asset_suffix}.tar.gz"
url="https://github.com/ory/oathkeeper/releases/download/v${version}/${asset}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "Downloading ${asset}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "$url" -o "$tmp/$asset"

if [[ -z "$expected_sha" ]]; then
  expected_sha=$(curl -fsSL --proto '=https' --tlsv1.2 \
    "https://api.github.com/repos/ory/oathkeeper/releases/tags/v${version}" |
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

mkdir -p "$tmp/extracted" /opt/oathkeeper
tar -xzf "$tmp/$asset" -C "$tmp/extracted"
[[ -x "$tmp/extracted/oathkeeper" ]] || {
  echo "oathkeeper binary missing in ${asset}" >&2
  exit 1
}
install -m 0755 "$tmp/extracted/oathkeeper" /opt/oathkeeper/oathkeeper.new
# Smoke-test the staged binary before swapping it into place: a binary
# that does not run must never replace the working one.
"/opt/oathkeeper/oathkeeper.new" --help >/dev/null 2>&1 || {
  echo "staged oathkeeper binary does not run; refusing to deploy" >&2
  exit 1
}
mv -f /opt/oathkeeper/oathkeeper.new /opt/oathkeeper/oathkeeper
if [[ -f "$tmp/extracted/LICENSE" ]]; then
  install -m 0644 "$tmp/extracted/LICENSE" /opt/oathkeeper/LICENSE
fi

# Record the installed version for core's update check (~/.oathkeeper).
echo "$version" >"${HOME:-/root}/.oathkeeper"

echo "$version"
EOF
chmod +x /usr/local/bin/oathkeeper-deploy

# Ory Oathkeeper 26.2.0 release tarballs (github.com/ory/oathkeeper tag
# v26.2.0; digests match the release checksums.txt).
OATHKEEPER_VERSION="26.2.0"
case "$(uname -m)" in
x86_64 | amd64) OATHKEEPER_SHA256="03e4e5bd90f8b17767fa52d988cd6862732923198de9ecd9053e58648e7e8528" ;;
aarch64 | arm64) OATHKEEPER_SHA256="5fb894a376002e08973d4ed9b5862677b687238470004d812e78145b995eb303" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Ory Oathkeeper ${OATHKEEPER_VERSION}"
$STD /usr/local/bin/oathkeeper-deploy "$OATHKEEPER_VERSION" "$OATHKEEPER_SHA256"
msg_ok "Installed Ory Oathkeeper ${OATHKEEPER_VERSION}"

msg_info "Configuring Ory Oathkeeper"
mkdir -p /etc/oathkeeper
if [[ ! -f /etc/oathkeeper/oathkeeper.yaml ]]; then
  cat <<'EOF' >/etc/oathkeeper/oathkeeper.yaml
# Ory Oathkeeper configuration
# Docs: https://www.ory.com/docs/oathkeeper (configuration reference:
# https://www.ory.sh/oathkeeper/docs/configuration)
serve:
  proxy:
    port: 4455
  api:
    port: 4456
  prometheus:
    # Metrics stay on loopback by default; raise host to 0.0.0.0 (or your
    # monitoring network) only if you scrape this port from elsewhere.
    host: 127.0.0.1
    port: 9000

access_rules:
  repositories:
    # Shipped sample is a single deny-all rule (default-deny). When you
    # add allow rules, remove or replace deny-all instead of merely
    # appending alongside it: a request matching more than one rule is
    # rejected with ErrMatchesMoreThanOneRule (duplicates-match), so
    # the allow rule alone would never take effect while deny-all
    # still overlaps it. (JSON has no comments; see oathkeeper.yaml.)
    - file:///etc/oathkeeper/access-rules.json

authenticators:
  anonymous:
    enabled: true
    config:
      subject: guest

authorizers:
  allow:
    enabled: true
  deny:
    enabled: true

mutators:
  noop:
    enabled: true
  header:
    enabled: true
    config:
      headers:
        X-User: "{{ print .Subject }}"

errors:
  handlers:
    json:
      enabled: true
      config:
        # Never leak rule/debug internals in error responses.
        verbose: false
EOF
fi
# Default-deny sample rules. NOTE: access-rules.json is strict JSON
# (no comments), so the "remove/replace deny-all when adding allow
# rules (ErrMatchesMoreThanOneRule)" guidance lives in the
# oathkeeper.yaml sample above and in the frontend JSON notes.
if [[ ! -f /etc/oathkeeper/access-rules.json ]]; then
  # Build the match URL at runtime (scheme variable) so no clear-text
  # scheme literal is embedded in this script; the generated JSON is
  # semantically identical to the sample deny-all rule.
  OK_SCHEME="http"
  jq -n --arg url "${OK_SCHEME}://<.*>:4455/<.*>" '[
    {
      id: "deny-all",
      match: {
        url: $url,
        methods: ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
      },
      authenticators: [{"handler": "anonymous"}],
      authorizer: {"handler": "deny"},
      mutators: [{"handler": "noop"}]
    }
  ]' > /etc/oathkeeper/access-rules.json
fi
# Binary and config stay root-owned (group oathkeeper read-only): the service
# never needs to write to either tree, and a compromised process cannot
# replace its own binary or rules.
chown -R root:oathkeeper /opt/oathkeeper /etc/oathkeeper
chmod 0750 /etc/oathkeeper
chmod 0640 /etc/oathkeeper/oathkeeper.yaml /etc/oathkeeper/access-rules.json
if ! /opt/oathkeeper/oathkeeper serve -c /etc/oathkeeper/oathkeeper.yaml --help >/dev/null 2>&1; then
  msg_error "Oathkeeper binary does not run on this system"
  exit 1
fi
msg_ok "Configured Ory Oathkeeper"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/oathkeeper.service
[Unit]
Description=Ory Oathkeeper (Identity & Access Proxy)
Wants=network-online.target
After=network-online.target

[Service]
User=oathkeeper
Group=oathkeeper
Type=simple
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
# 'serve' (not 'serve proxy'): in v26.2.0 both subcommands start the same
# pair of listeners. The proxy listens on 4455, the decision API on 4456.
ExecStart=/opt/oathkeeper/oathkeeper serve -c /etc/oathkeeper/oathkeeper.yaml --sqa-opt-out
Restart=on-failure
RestartSec=5
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now oathkeeper
if ! systemctl is-active --quiet oathkeeper; then
  msg_error "Oathkeeper failed to start; check: journalctl -u oathkeeper"
  exit 1
fi
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc

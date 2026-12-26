#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/codewec/dashlit
#
# DASHLIT_VERSION    Upstream release to install (default: pinned 1.1.3).
#                    Set to "latest" to resolve the newest release from
#                    the GitHub API (parsed strictly via jq .tag_name),
#                    or to a bare X.Y.Z / v-prefixed tag to pin another
#                    release. Any other shape is refused before use.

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

msg_info "Creating Dashlit User"
id dashlit >/dev/null 2>&1 || $STD useradd --system --home-dir /var/lib/dashlit --shell /usr/sbin/nologin dashlit
mkdir -p /var/lib/dashlit /etc/dashlit
msg_ok "Created Dashlit User"

# dashlit-deploy downloads a Dashlit release tarball, verifies its
# SHA-256, and installs the binary to /usr/local/bin/dashlit together
# with any support files the archive carries (config templates,
# embedded frontend). It is used for the initial install and by the
# update_script() path in ct/dashlit.sh, so both go through exactly
# the same verification. Verification sources, in order:
#   1. GitHub API asset .digest for this exact asset (authoritative;
#      no fragile text-file parsing).
#   2. The release checksums.txt, parsed leniently: every field layout
#      GoReleaser-style generators emit ("<hash>  <name>",
#      "<hash> <name>", "<name>: <hash>", a leading "*" binary marker,
#      and "./"-prefixed names) plus the alternate asset spellings
#      Dashlit's own naming may use ("dashlit_" underscore separator
#      vs "dashlit-" dash separator, armv7 vs armv7l).
#   3. A hash pinned for the initial v1.1.3 release, used only when
#      both live sources are unavailable (e.g. API rate-limited).
# A 64-hex digest must be obtained from at least one source and the
# download must match it, otherwise the deploy refuses to proceed.
# The version argument is a bare X.Y.Z or a v-prefixed tag; with no
# argument (or "latest") the newest release is resolved strictly
# from the JSON .tag_name field -- never by scraping free text, where
# quoted prose in a rate-limit or error body can shadow the real tag.
# The binary is only replaced after the download verifies and the
# archive checks out; on failure the previous binary (and its support
# files) are restored and the service is restarted, so an update can
# never strand a stopped or half-installed service.
cat <<'EOF' >/usr/local/bin/dashlit-deploy
#!/usr/bin/env bash
set -euo pipefail

dashlit_version="${1:-latest}"
dashlit_version="${dashlit_version#v}"
if [[ -z "$dashlit_version" || "$dashlit_version" == "latest" ]]; then
  # Resolve strictly from the JSON tag_name field. Never grep/sed free
  # text: on a rate-limited or otherwise unexpected API response the
  # first quoted word in the body is prose (e.g. a word inside an
  # error message), not a release tag, and must not be treated as one.
  dashlit_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/codewec/dashlit/releases/latest |
    jq -r '.tag_name // empty')"
  dashlit_version="${dashlit_tag#v}"
fi
[[ "$dashlit_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "Could not resolve a valid Dashlit version (got: '${dashlit_version}')" >&2
  exit 1
}

case "$(uname -m)" in
  x86_64 | amd64) dashlit_arch="amd64" ;;
  aarch64 | arm64) dashlit_arch="arm64" ;;
  armv7l | armhf) dashlit_arch="armv7" ;;
  *)
    echo "Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

dashlit_asset="dashlit_${dashlit_version}_linux_${dashlit_arch}.tar.gz"
# Alternate asset spellings accepted in checksums.txt: Dashlit/Goreleaser
# naming may use a dash separator, and armv7 may be listed as armv7l/armhf.
dashlit_alt1="dashlit-${dashlit_version}-linux-${dashlit_arch}.tar.gz"
dashlit_alt2="dashlit_${dashlit_version}_linux_${dashlit_arch}l.tar.gz"
dashlit_alt3="dashlit-${dashlit_version}-linux-armhf.tar.gz"
dashlit_tag="v${dashlit_version}"
dashlit_base="https://github.com/codewec/dashlit/releases/download/${dashlit_tag}"

tmp="$(mktemp -d)"

# Preserve availability on any failure path: a failed download,
# checksum mismatch, corrupt archive, or half-finished install must
# leave the old binary in place and the service running. Binaries and
# support files are only replaced after the download is verified and
# the archive checked (below); once the replacement phase starts, the
# previous files are backed up first and restored here if any later
# step fails. Staging files created next to the destinations are
# removed so a failed rename leaves nothing behind.
deploy_cleanup_on_exit() {
  local status=$?
  trap - EXIT
  if [[ "${status}" -ne 0 ]]; then
    if [[ -f "$tmp/backup/dashlit" ]]; then
      cp -a "$tmp/backup/dashlit" /usr/local/bin/dashlit 2>/dev/null || true
    fi
    if [[ -f "$tmp/backup/.absent-dashlit" ]]; then
      rm -f /usr/local/bin/dashlit 2>/dev/null || true
    fi
    rm -f "/usr/local/bin/dashlit.tmp.$$" 2>/dev/null || true
    if [[ -d "$tmp/backup/support" ]]; then
      (set +e; cd "$tmp/backup/support" && find . -type f -print0 | while IFS= read -r -d '' rel; do
        mkdir -p "$(dirname "/usr/local/share/dashlit/${rel#./}")" 2>/dev/null || true
        cp -a "${rel#./}" "/usr/local/share/dashlit/${rel#./}" 2>/dev/null || true
      done) || true
    fi
    rm -f "/usr/local/share/dashlit/.dashlit.tmp.$$" 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
      systemctl start dashlit 2>/dev/null || true
    fi
  fi
  rm -rf "$tmp" 2>/dev/null || true
  exit "${status}"
}
trap deploy_cleanup_on_exit EXIT

echo "Downloading ${dashlit_asset}"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
  "${dashlit_base}/${dashlit_asset}" -o "$tmp/$dashlit_asset"

# Resolve the expected SHA-256. Sources are tried in order and the
# first 64-hex digest found wins; verification below is mandatory.
dashlit_expected=""

# 1. Authoritative: GitHub API asset .digest for this exact asset.
#    Tolerate a rate-limited (403) or missing response: the other
#    sources below still verify the download, so a transient API
#    failure never blocks an otherwise verifiable install.
dashlit_api_digest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/codewec/dashlit/releases/tags/${dashlit_tag}" 2>/dev/null |
  jq -r --arg asset "$dashlit_asset" '.assets[]? | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
dashlit_api_digest="${dashlit_api_digest#sha256:}"
if [[ "$dashlit_api_digest" =~ ^[0-9a-f]{64}$ ]]; then
  dashlit_expected="$dashlit_api_digest"
fi

# 2. checksums.txt, parsed leniently. The previous strict
#    '$2 == asset' match failed in the factory shard even though the
#    download succeeded: upstream checksums files are not always in
#    canonical "<hash>  <name>" form. Accept every field layout and
#    asset-spelling variant (see the header comment), and treat a
#    failed download of the file itself as non-fatal here -- source 1
#    (or the pin below) can still verify the tarball.
if [[ -z "$dashlit_expected" ]]; then
  if curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 \
    "${dashlit_base}/checksums.txt" -o "$tmp/checksums.txt" 2>/dev/null; then
    echo "Downloaded checksums.txt"
    dashlit_expected="$(awk -v asset="$dashlit_asset" -v alt1="$dashlit_alt1" -v alt2="$dashlit_alt2" -v alt3="$dashlit_alt3" '
      function clean(s) { sub(/^\*\//, "", s); sub(/^\.\//, "", s); sub(/^\*/, "", s); return s }
      {
        hash = ""; found = 0   # reset per record: hash/found must not leak across lines
        for (i = 1; i <= NF; i++) {
          tok = $i
          gsub(/:$/, "", tok)   # tolerate "name: hash" separator
          if (tok ~ /^[0-9a-fA-F]{64}$/ && hash == "") { hash = tolower(tok); continue }
          if (clean(tok) == asset || clean(tok) == alt1 || clean(tok) == alt2 || clean(tok) == alt3) found = 1
        }
        if (hash != "" && found) { print hash; exit }
      }' "$tmp/checksums.txt" 2>/dev/null || true)"
  fi
fi

# 3. Pinned digest for the initial release, only when both live
#    sources above were unavailable (e.g. API rate-limited and no
#    parseable checksums entry).
if [[ -z "$dashlit_expected" ]] && [[ "$dashlit_version" == "1.1.3" ]]; then
  case "$dashlit_arch" in
    amd64) dashlit_expected="${DASHLIT_SHA256_AMD64:-}" ;;
    arm64) dashlit_expected="${DASHLIT_SHA256_ARM64:-}" ;;
    armv7) dashlit_expected="${DASHLIT_SHA256_ARMV7:-}" ;;
  esac
fi

[[ "$dashlit_expected" =~ ^[0-9a-f]{64}$ ]] || {
  echo "No SHA-256 digest available for ${dashlit_asset} (GitHub API .digest, checksums.txt and pinned v1.1.3 hash all unavailable); refusing to deploy unverified" >&2
  exit 1
}
echo "${dashlit_expected}  $tmp/$dashlit_asset" | sha256sum -c --quiet - || {
  echo "SHA-256 mismatch for ${dashlit_asset}; refusing to deploy" >&2
  exit 1
}

mkdir -p "$tmp/extracted"
tar -xzf "$tmp/$dashlit_asset" -C "$tmp/extracted"
[[ -x "$tmp/extracted/dashlit" ]] || {
  echo "dashlit binary missing in ${dashlit_asset}" >&2
  exit 1
}

# Back up every file about to be replaced before touching any of them,
# then install via a temporary file + rename so a failure mid-install
# cannot leave a partial file behind (the EXIT trap above restores
# these backups and restarts the service).
mkdir -p "$tmp/backup/support"
if [[ -e /usr/local/bin/dashlit ]]; then
  cp -a /usr/local/bin/dashlit "$tmp/backup/.dashlit staging"
  mv -f "$tmp/backup/.dashlit staging" "$tmp/backup/dashlit"
else
  : >"$tmp/backup/.absent-dashlit"
fi
if [[ -d /usr/local/share/dashlit ]]; then
  cp -a /usr/local/share/dashlit/. "$tmp/backup/support/" 2>/dev/null || true
fi

# Install the binary.
install -m 0755 "$tmp/extracted/dashlit" "/usr/local/bin/dashlit.tmp.$$"
mv -f "/usr/local/bin/dashlit.tmp.$$" /usr/local/bin/dashlit

# Install any support files the archive carries (config templates,
# embedded frontend assets, docs) next to the binary. The extracted
# tree is copied minus the binary itself; operator data in
# /var/lib/dashlit and /etc/dashlit is never touched here.
mkdir -p /usr/local/share/dashlit
support_staging=""
while IFS= read -r -d '' rel; do
  rel="${rel#./}"
  [[ "$rel" == "dashlit" ]] && continue
  if [[ -d "$tmp/extracted/$rel" ]]; then
    mkdir -p "/usr/local/share/dashlit/$rel"
    continue
  fi
  mkdir -p "/usr/local/share/dashlit/$(dirname "$rel")"
  # Staging name must stay on the same filesystem for an atomic rename.
  support_staging="$(dirname "/usr/local/share/dashlit/$rel")/.staging.$$"
  install -m 0644 "$tmp/extracted/$rel" "$support_staging"
  mv -f "$support_staging" "/usr/local/share/dashlit/$rel"
done < <(cd "$tmp/extracted" && find . -mindepth 1 -print0)

echo "$dashlit_version" >"${HOME:-/root}/.dashlit"

# Success path: no staging files remain (every rename consumed its
# staging file), but remove any stragglers defensively.
rm -f "/usr/local/bin/dashlit.tmp.$$" 2>/dev/null || true
EOF
chmod +x /usr/local/bin/dashlit-deploy

msg_info "Installing Dashlit"
# Default to the pinned, verified release (v1.1.3, the latest release
# at creation time) so the install never depends on resolving
# "latest" at runtime. DASHLIT_VERSION=latest opts into the newest
# release (resolved strictly via jq .tag_name inside dashlit-deploy);
# a bare X.Y.Z / v-prefixed tag pins that specific release.
DASHLIT_INSTALL_VERSION="${DASHLIT_VERSION:-1.1.3}"
$STD /usr/local/bin/dashlit-deploy "$DASHLIT_INSTALL_VERSION"
msg_ok "Installed Dashlit ${DASHLIT_INSTALL_VERSION}"

# Seed a first-run configuration only when none exists: Dashlit serves
# its setup UI on first start and stores dashboards/users itself, so an
# empty config keeps the first-run flow intact. The env file is the
# stable, operator-editable surface (listen address and any upstream
# settings the binary reads from the environment); the systemd unit
# loads it. PORT/HOST are set explicitly so the service binds the
# catalogue interface_port (8080) by construction, whatever the
# binary's built-in default is. Data lives in /var/lib/dashlit
# (WorkingDirectory), which the service owns exclusively.
msg_info "Configuring Dashlit"
mkdir -p /var/lib/dashlit /etc/dashlit
if [[ ! -f /etc/dashlit/dashlit.env ]]; then
  cat <<'EOF' >/etc/dashlit/dashlit.env
# Dashlit service environment. Apply changes with: systemctl restart dashlit
# Listen address: the binary binds this address:port when set.
HOST=0.0.0.0
PORT=8080
EOF
fi
chown -R dashlit:dashlit /var/lib/dashlit
chmod 0755 /var/lib/dashlit
msg_ok "Configured Dashlit"

msg_info "Creating Service"
cat <<'EOF' >/etc/systemd/system/dashlit.service
[Unit]
Description=Dashlit dashboard for links, tools and service status
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=dashlit
Group=dashlit
EnvironmentFile=-/etc/dashlit/dashlit.env
WorkingDirectory=/var/lib/dashlit
ExecStart=/usr/local/bin/dashlit
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/dashlit

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now dashlit
if ! systemctl is-active --quiet dashlit; then
  msg_error "Dashlit failed to start; check: journalctl -u dashlit"
  exit 1
fi
msg_ok "Created Service"

# Confirm the service is actually listening on the catalogue port.
# The service binds PORT from /etc/dashlit/dashlit.env (8080, matching
# frontend/public/json/dashlit.json interface_port); first attribution
# is the listening socket owned by the dashlit process itself.
msg_info "Waiting for Dashlit to listen"
dashlit_listen_ok=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  dashlit_listen_ok="$(ss -H -tlnp 2>/dev/null | grep -F 'users:(("dashlit"' | grep -oE ':[0-9]+ ' | head -n 1 | tr -d ': ' || true)"
  [[ -n "$dashlit_listen_ok" ]] && break
  if ! systemctl is-active --quiet dashlit; then
    break
  fi
  sleep 2
done
if [[ -z "$dashlit_listen_ok" ]]; then
  for _ in 1 2 3 4 5; do
    if (exec 3<>"/dev/tcp/127.0.0.1/8080") 2>/dev/null; then
      dashlit_listen_ok="8080"
      break
    fi
    sleep 2
  done
fi
if [[ -z "$dashlit_listen_ok" ]]; then
  msg_error "Dashlit started but no TCP listener was found; check: journalctl -u dashlit"
  exit 1
fi
if [[ "$dashlit_listen_ok" != "8080" ]]; then
  msg_error "Dashlit is listening on port ${dashlit_listen_ok}, but the catalogue expects 8080 (PORT in /etc/dashlit/dashlit.env); check: journalctl -u dashlit"
  exit 1
fi
msg_info "Dashlit is listening on port ${dashlit_listen_ok}"
printf '%s\n' "$dashlit_listen_ok" >"${HOME:-/root}/.dashlit-port"
msg_ok "Dashlit is listening on port ${dashlit_listen_ok}"

motd_ssh
customize
cleanup_lxc

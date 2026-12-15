#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/element-hq/element-web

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
  nginx
msg_ok "Installed Dependencies"

msg_info "Creating Element Web Updater"
cat <<'EOF' >/usr/local/bin/element-web-update
#!/usr/bin/env bash
# Downloads the official Element Web release tarball, verifies its SHA-256
# digest (from the GitHub release asset metadata), and installs it as the
# nginx webroot under /opt/element-web. An existing /opt/element-web/
# config.json survives the swap untouched.
# Usage: element-web-update [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../download/<tag>/...) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/element-hq/element-web/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/element-hq/element-web/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Element Web release tag: ${tag}" >&2
  exit 1
}

asset="element-${tag}.tar.gz"
base_url="https://github.com/element-hq/element-web/releases/download/${tag}"

# Upstream publishes no checksum file; the release asset metadata carries a
# sha256 digest (element-vX.tar.gz, verified live for v1.12.36:
# 505a513b5d7957ddec9d6a443b683ec0bf2cf550b9297f4efffb32bde770be48). Resolve
# and require it before downloading anything else. When the unauthenticated
# API is rate-limited (HTTP 403), fall back to the canonical digest recorded
# for this release in the installer that shipped with it; for any other
# release the API digest is mandatory and a 403 there fails closed instead
# of installing unverified.
expected="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/element-hq/element-web/releases/tags/${tag}" 2>/dev/null |
  jq -r --arg asset "${asset}" \
  '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
expected="${expected#sha256:}"
if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ && "${tag}" == "v1.12.36" ]]; then
  expected="505a513b5d7957ddec9d6a443b683ec0bf2cf550b9297f4efffb32bde770be48"
fi
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for ${asset} in release ${tag}; refusing to install unverified" >&2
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

# The tarball ships a single top-level element-<version>/ tree. Verify the
# layout before touching the live webroot, so a malformed archive can never
# leave nginx serving a half-written tree.
tar tzf "${tmpdir}/${asset}" >"${tmpdir}/listing.txt" || {
  echo "ERROR: cannot list ${asset} contents; refusing to deploy" >&2
  exit 1
}
grep -qx "${asset%.tar.gz}/index.html" "${tmpdir}/listing.txt" || {
  echo "ERROR: ${asset} does not contain ${asset%.tar.gz}/index.html; refusing to deploy" >&2
  exit 1
}
mkdir -p "${tmpdir}/extract"
tar xzf "${tmpdir}/${asset}" -C "${tmpdir}/extract"
[[ -f "${tmpdir}/extract/${asset%.tar.gz}/index.html" ]] || {
  echo "ERROR: extracted ${asset} is missing index.html; refusing to deploy" >&2
  exit 1
}

# Download, verification and extraction are complete and the running service
# is untouched until here. Stop nginx only for the webroot swap, and restart
# it on any failure after the stop (EXIT trap) so a failed update leaves the
# previous release serving instead of a stopped service.
service_stopped=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start nginx 2>/dev/null || true
  fi
}
trap 'restart_stopped_service; rm -rf "${tmpdir}"' EXIT

parent="$(dirname /opt/element-web)"
mkdir -p "${parent}"
rm -rf "${parent}/.element-web.new"
mkdir -p "${parent}/.element-web.new"
cp -a "${tmpdir}/extract/${asset%.tar.gz}/." "${parent}/.element-web.new/"

# Preserve the operator config across the swap: the tarball ships only
# config.sample.json, never a live config.json.
if [[ -f /opt/element-web/config.json ]]; then
  cp -a /opt/element-web/config.json "${parent}/.element-web.new/config.json"
fi

if systemctl is-active --quiet nginx 2>/dev/null; then
  service_stopped=1
  systemctl stop nginx
fi
rm -rf "${parent}/.element-web.old"
if [[ -d /opt/element-web ]]; then
  mv /opt/element-web "${parent}/.element-web.old"
fi
mv "${parent}/.element-web.new" /opt/element-web
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start nginx
  service_stopped=0
fi
rm -rf "${parent}/.element-web.old"
echo "Installed Element Web ${tag}"
EOF
chmod +x /usr/local/bin/element-web-update
msg_ok "Created Element Web Updater"

msg_info "Installing Element Web"
$STD /usr/local/bin/element-web-update "${var_element_web_version:-latest}"
msg_ok "Installed Element Web"

msg_info "Creating Element Web Config"
# Default homeserver: https://matrix-client.matrix.org (matrix.org), the
# upstream default written into config.sample.json. Override with
# var_element_web_homeserver_url (e.g. https://matrix.example.org) to pin
# this client to your own homeserver; users can still switch servers at
# the login screen unless you set disable_custom_urls below.
homeserver_url="${var_element_web_homeserver_url:-https://matrix-client.matrix.org}"
if [[ ! "${homeserver_url}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] ||
  [[ "${homeserver_url}" == *".." ]]; then
  msg_error "Invalid var_element_web_homeserver_url: ${homeserver_url} (expected an https:// URL)"
  exit 1
fi
if [[ "${homeserver_url}" != "https://matrix-client.matrix.org" ]]; then
  msg_warn "Pinning Element Web to custom homeserver ${homeserver_url}"
fi
# default_hs_url is deprecated upstream; default_server_config is the
# supported key (docs/config.md) and carries the same base_url. Start from
# the shipped sample so future upstream defaults ride along, then set only
# the homeserver identity server entries.
config_tmp="$(mktemp)"
if ! jq --arg hs "${homeserver_url}" \
  '.default_server_config."m.homeserver".base_url = $hs
   | .default_server_config."m.identity_server" //= {"base_url": "https://vector.im"}' \
  /opt/element-web/config.sample.json >"${config_tmp}"; then
  rm -f "${config_tmp}"
  msg_error "Failed to build /opt/element-web/config.json from config.sample.json"
  exit 1
fi
mv "${config_tmp}" /opt/element-web/config.json
chmod 0644 /opt/element-web/config.json
msg_ok "Created Element Web Config"

msg_info "Configuring Nginx"
# Mirrors upstream's own nginx template (apps/web/docker/nginx-templates/
# default.conf.template at v1.12.36) plus the hardening headers from
# apps/web/README.md: no-cache on index.html/version/i18n/usercontent and
# config requests, X-Frame-Options SAMEORIGIN, frame-ancestors 'self',
# nosniff, and legacy XSS protection. Element ships its own CSP in
# index.html; this server-level CSP only restricts framing ancestors.
cat <<'EOF' >/etc/nginx/conf.d/element-web.conf
server {
    listen 80;
    listen [::]:80;
    server_name _;

    root /opt/element-web;
    index index.html;

    add_header X-Frame-Options SAMEORIGIN;
    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection "1; mode=block";
    add_header Content-Security-Policy "frame-ancestors 'self'";

    location = /index.html {
        add_header Cache-Control "no-cache";
        add_header X-Frame-Options SAMEORIGIN;
        add_header X-Content-Type-Options nosniff;
        add_header X-XSS-Protection "1; mode=block";
        add_header Content-Security-Policy "frame-ancestors 'self'";
    }

    location = /version {
        add_header Cache-Control "no-cache";
        add_header X-Frame-Options SAMEORIGIN;
        add_header X-Content-Type-Options nosniff;
        add_header X-XSS-Protection "1; mode=block";
        add_header Content-Security-Policy "frame-ancestors 'self'";
    }

    location /i18n/ {
        add_header Cache-Control "no-cache";
        add_header X-Frame-Options SAMEORIGIN;
        add_header X-Content-Type-Options nosniff;
        add_header X-XSS-Protection "1; mode=block";
        add_header Content-Security-Policy "frame-ancestors 'self'";
    }

    location /usercontent/ {
        add_header Cache-Control "no-cache";
        add_header X-Frame-Options SAMEORIGIN;
        add_header X-Content-Type-Options nosniff;
        add_header X-XSS-Protection "1; mode=block";
        add_header Content-Security-Policy "frame-ancestors 'self'";
    }

    # Covers config.json and config.<hostname>.json requests.
    location /config {
        add_header Cache-Control "no-cache";
        add_header X-Frame-Options SAMEORIGIN;
        add_header X-Content-Type-Options nosniff;
        add_header X-XSS-Protection "1; mode=block";
        add_header Content-Security-Policy "frame-ancestors 'self'";
    }

    location / {
        try_files $uri $uri/ =404;
    }
}
EOF
rm -f /etc/nginx/sites-enabled/default
$STD nginx -t
$STD systemctl enable --now nginx
if systemctl is-active --quiet nginx; then
  $STD systemctl reload nginx
fi
msg_ok "Configured Nginx"

motd_ssh
customize
cleanup_lxc

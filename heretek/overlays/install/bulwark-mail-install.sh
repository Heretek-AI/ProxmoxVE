#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://bulwarkmail.org/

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
  nginx \
  unzip
msg_ok "Installed Dependencies"

msg_info "Creating Bulwark Mail Updater"
cat <<'EOF' >/usr/local/bin/bulwark-mail-update
#!/usr/bin/env bash
# Downloads the official Bulwark Lite release zip, verifies its SHA-256
# digest (from the GitHub release asset metadata), and installs it as the
# nginx webroot under /opt/bulwark-mail. An existing
# /opt/bulwark-mail/config.json (and policy.json, if present) survives the
# swap untouched, so the configured JMAP server URL is never reset by an
# update.
# Usage: bulwark-mail-update [latest | X.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  # Bulwark tags are bare versions (1.22.2, no leading v); the download
  # redirect (releases/latest -> .../download/<tag>/...) is the reliable
  # resolver when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/bulwarkmail/webmail/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/bulwarkmail/webmail/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="${requested#v}"
fi
[[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Bulwark Mail release tag: ${tag}" >&2
  exit 1
}

asset="bulwark-lite-${tag}.zip"
base_url="https://github.com/bulwarkmail/webmail/releases/download/${tag}"

# Upstream publishes a .sha256 sidecar next to every release file; the
# release asset metadata carries the same sha256 digest. Resolve and
# require it before downloading anything else. When the unauthenticated
# API is rate-limited (HTTP 403), fall back to the canonical digest
# recorded for this release in the installer that shipped with it; for
# any other release the API digest is mandatory and a 403 there fails
# closed instead of installing unverified.
expected="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
  "https://api.github.com/repos/bulwarkmail/webmail/releases/tags/${tag}" 2>/dev/null |
  jq -r --arg asset "${asset}" \
  '.assets[] | select(.name == $asset) | .digest // empty' 2>/dev/null | head -n 1 || true)"
expected="${expected#sha256:}"
if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ && "${tag}" == "1.22.2" ]]; then
  expected="5c2a21845f44949d591b4e4b21aa3531872ef050f10c3d02e05d6dff7b1b501c"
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

# The zip ships the static site at its root (index.html, config.json,
# per-locale shells such as en/mail/index.html). Verify the layout --
# and that no entry escapes the webroot -- before touching the live
# tree, so a malformed archive can never leave nginx serving a
# half-written or escaping tree.
# List entry names directly with unzip -Z1 instead of parsing dates from
# `unzip -l`: Debian builds set DATE_FORMAT=DF_YMD, whose year-first dates
# (2026-12-01) do not match a month-first pattern and would yield an empty
# listing for a valid archive.
unzip -Z1 "${tmpdir}/${asset}" >"${tmpdir}/names.txt" || {
  echo "ERROR: cannot list ${asset} contents; refusing to deploy" >&2
  exit 1
}
grep -qx 'index.html' "${tmpdir}/names.txt" || {
  echo "ERROR: ${asset} does not contain a root index.html; refusing to deploy" >&2
  exit 1
}
# Absolute entries or parent traversal would escape the webroot; a
# release zip ships neither (verified for 1.22.2: no leading /, no ..).
if grep -Eq '^/|(^|/)\.\.(/|$)' "${tmpdir}/names.txt"; then
  echo "ERROR: ${asset} contains an absolute or parent-traversing path; refusing to deploy" >&2
  exit 1
fi
mkdir -p "${tmpdir}/extract"
unzip -q "${tmpdir}/${asset}" -d "${tmpdir}/extract"
[[ -f "${tmpdir}/extract/index.html" && -f "${tmpdir}/extract/config.json" ]] || {
  echo "ERROR: extracted ${asset} is missing index.html/config.json; refusing to deploy" >&2
  exit 1
}

# Download, verification and extraction are complete and the running
# service is untouched until here. Stop nginx only for the webroot swap,
# and restart it on any failure after the stop (EXIT trap) so a failed
# update leaves the previous release serving instead of a stopped
# service. If the swap itself was interrupted (e.g. SIGTERM between
# moving the live webroot aside and moving the new tree in), the EXIT
# trap first restores .bulwark-mail.old -- the backup is removed only
# after the new webroot is in place -- so nginx never restarts with no
# webroot and a retry never loses the preserved operator config.
parent="$(dirname /opt/bulwark-mail)"
mkdir -p "${parent}"

# Serialize concurrent updaters: .new/.old are shared paths, and without
# a lock a second run could delete the staging tree (including the
# operator config preserved into it) while the first is mid-swap. Hold
# an exclusive flock from before staging through swap cleanup; the lock
# is released automatically when this process exits.
exec 9>"/run/bulwark-mail-update.lock"
flock 9

service_stopped=0
swap_completed=0
cleanup_update() {
  if [[ "${swap_completed}" -ne 1 && -d "${parent}/.bulwark-mail.old" &&
    ! -d /opt/bulwark-mail ]]; then
    mv "${parent}/.bulwark-mail.old" /opt/bulwark-mail 2>/dev/null || true
  fi
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start nginx 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_update EXIT

# Recover a webroot left aside by a run that died without running its
# EXIT trap (e.g. SIGKILL): restore .bulwark-mail.old before anything
# below can delete it, so the preserved operator config survives.
if [[ ! -d /opt/bulwark-mail && -d "${parent}/.bulwark-mail.old" ]]; then
  mv "${parent}/.bulwark-mail.old" /opt/bulwark-mail
fi

rm -rf "${parent}/.bulwark-mail.new"
mkdir -p "${parent}/.bulwark-mail.new"
cp -a "${tmpdir}/extract/." "${parent}/.bulwark-mail.new/"

# Preserve the operator config across the swap: the zip ships a default
# config.json (empty jmapServerUrl) and policy.json; an existing
# config.json/policy.json in the live webroot wins.
for keep in config.json policy.json; do
  if [[ -f "/opt/bulwark-mail/${keep}" ]]; then
    cp -a "/opt/bulwark-mail/${keep}" "${parent}/.bulwark-mail.new/${keep}"
  fi
done

if systemctl is-active --quiet nginx 2>/dev/null; then
  service_stopped=1
  systemctl stop nginx
fi
rm -rf "${parent}/.bulwark-mail.old"
if [[ -d /opt/bulwark-mail ]]; then
  mv /opt/bulwark-mail "${parent}/.bulwark-mail.old"
fi
mv "${parent}/.bulwark-mail.new" /opt/bulwark-mail
swap_completed=1
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start nginx
  service_stopped=0
fi
rm -rf "${parent}/.bulwark-mail.old"
# Record the deployed release so check_for_gh_release sees the install as
# current instead of re-downloading and redeploying the same release on
# every update. Written only after the swap succeeded, so a failed run
# retries on the next invocation; this also covers fresh installs, which
# run this same updater.
printf '%s\n' "${tag}" >"${HOME}/.bulwark-mail"
echo "Installed Bulwark Mail ${tag}"
EOF
chmod +x /usr/local/bin/bulwark-mail-update
msg_ok "Created Bulwark Mail Updater"

msg_info "Installing Bulwark Mail"
$STD /usr/local/bin/bulwark-mail-update "${var_bulwark_mail_version:-latest}"
msg_ok "Installed Bulwark Mail"

msg_info "Creating Bulwark Mail Config"
# Default JMAP server: empty (the shipped upstream default). The login
# page then shows a server field so users can point the client at their
# Stalwart (or demo) backend. Override with
# var_bulwark_mail_jmap_server_url (e.g. https://mail.example.com) to pin
# the client to one server; the field then hides unless a user clears
# the value, which is exactly upstream's allowCustomJmapEndpoint default
# behaviour for a configured server. allowCustomJmapEndpoint is left
# unset either way so that default applies.
jmap_server_url="${var_bulwark_mail_jmap_server_url:-}"
if [[ -n "${jmap_server_url}" ]]; then
  if [[ ! "${jmap_server_url}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] ||
    [[ "${jmap_server_url}" == *".." ]]; then
    msg_error "Invalid var_bulwark_mail_jmap_server_url: ${jmap_server_url} (expected an https:// URL)"
    exit 1
  fi
  msg_warn "Pinning Bulwark Mail to JMAP server ${jmap_server_url}"
fi
config_tmp="$(mktemp)"
if [[ -n "${jmap_server_url}" ]]; then
  jq --arg url "${jmap_server_url}" \
    '.jmapServerUrl = $url
     | if has("appName") then . else .appName = "Bulwark Webmail" end' \
    /opt/bulwark-mail/config.json >"${config_tmp}" || {
      rm -f "${config_tmp}"
      msg_error "Failed to update /opt/bulwark-mail/config.json"
      exit 1
    }
else
  jq 'if has("appName") then . else .appName = "Bulwark Webmail" end' \
    /opt/bulwark-mail/config.json >"${config_tmp}" || {
      rm -f "${config_tmp}"
      msg_error "Failed to update /opt/bulwark-mail/config.json"
      exit 1
    }
fi
mv "${config_tmp}" /opt/bulwark-mail/config.json
chmod 0644 /opt/bulwark-mail/config.json
msg_ok "Created Bulwark Mail Config"

msg_info "Configuring Nginx"
# Mirrors upstream's shipped nginx.conf.example (Bulwark Lite 1.22.2)
# plus the _headers hardening: nosniff, SAMEORIGIN framing, strict
# referrer policy, immutable caching for hashed /_next/static/ assets,
# and the webmanifest MIME type. connect-src stays 'self' * because the
# release zip has no JMAP server baked in -- the browser talks JMAP to
# the server named in config.json, which is only known at runtime;
# tighten it to that origin once a server is pinned. The per-page meta
# CSP in each shell still restricts inline scripts by hash.
cat <<'EOF' >/etc/nginx/conf.d/bulwark-mail.conf
server {
    listen 80;
    listen [::]:80;
    server_name _;

    root /opt/bulwark-mail;
    index index.html;

    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    add_header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: https:; font-src 'self' https: data:; connect-src 'self' *; frame-src 'self' blob:; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'self'; media-src 'self' blob:" always;

    # Hashed assets never change. (add_header inside a location replaces
    # the inherited set, so the security headers are repeated here.)
    location /_next/static/ {
        add_header Cache-Control "public, max-age=31536000, immutable" always;
        add_header X-Content-Type-Options nosniff always;
        add_header X-Frame-Options SAMEORIGIN always;
        add_header Referrer-Policy strict-origin-when-cross-origin always;
        add_header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: https:; font-src 'self' https: data:; connect-src 'self' *; frame-src 'self' blob:; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'self'; media-src 'self' blob:" always;
    }

    # Older mime.types files do not know the PWA manifest extension.
    location = /manifest.webmanifest {
        types { }
        default_type application/manifest+json;
    }

    # Deep links below a surface (e.g. /en/mail/thread/abc) have no file
    # behind them; serve that surface's shell, which reads the path and
    # opens the thread. Mirrors upstream's nginx.conf.example rewrite,
    # extended to the login/tasks/apps shells the zip also ships.
    location ~ ^/(?<locale>[a-zA-Z-]+)/(?<surface>mail|calendar|contacts|files|settings|login|tasks|apps)(/.*)?$ {
        try_files $uri $uri/ $uri/index.html /$locale/$surface/index.html;
    }

    location / {
        try_files $uri $uri/ $uri/index.html =404;
        error_page 404 /404.html;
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

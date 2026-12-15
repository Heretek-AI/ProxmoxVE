#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/sethcottle/littlelink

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

msg_info "Creating LittleLink Updater"
cat <<'EOF' >/usr/local/bin/littlelink-update
#!/usr/bin/env bash
# Downloads the official LittleLink release tarball, verifies its SHA-256
# digest (where one is recorded for the tag), and installs it as the nginx
# webroot under /opt/littlelink. An existing /opt/littlelink/index.html
# and images/avatar.png / images/avatar@2x.png survive the swap untouched,
# so a customised link page is never silently reset by an update.
# Usage: littlelink-update [latest | vX.Y.Z]
set -euo pipefail

# Serialize concurrent invocations before modifying the shared staging
# tree: two overlapping runs would otherwise delete/recreate each
# other's staging directory, so one could publish an empty tree and
# delete the only copy of the operator's page. The lock (FD 9) is held
# through staging, preservation, deployment, backup cleanup and
# version recording until process exit; a second run fails fast.
exec 9>/run/lock/littlelink-update.lock
if ! flock -n 9; then
  echo "ERROR: another littlelink-update is already running" >&2
  exit 1
fi

# Bare invocation defaults to the digest-pinned release, never an
# unverified `latest`.
requested="${1:-v3.11.0}"
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../download/<tag>/...) when the unauthenticated API rate limit is hit.
  tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/sethcottle/littlelink/releases/latest 2>/dev/null |
    jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    tag="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
      https://github.com/sethcottle/littlelink/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
  fi
else
  tag="v${requested#v}"
fi
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid LittleLink release tag: ${tag}" >&2
  exit 1
}

asset="littlelink-${tag}.tar.gz"
url="https://github.com/sethcottle/littlelink/archive/refs/tags/${tag}.tar.gz"

# Upstream publishes no release assets and no checksum file (verified live
# for v3.11.0: `assets: []` on the release object), so there is no
# published digest to resolve for a new tag. The v3.11.0 archive digest
# recorded below (verified live: the download from the URL above hashes
# to d88756f8…1b91) is required where present and fails closed on
# mismatch; a future tag with no recorded digest is still fetched over
# authenticated HTTPS and layout-checked below. The actual default
# (no version argument / empty var_littlelink_version) is this verified
# v3.11.0, never an unverified `latest`; `latest` is only used when
# explicitly requested (or by /usr/bin/update after a new release).
expected=""
case "${tag}" in
  v3.11.0) expected="d88756f8e43240ede66041edff39ef268c8a47118b4297ee08363c9421201b91" ;;
esac

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${url}" -o "${tmpdir}/${asset}"
if [[ -n "${expected}" ]]; then
  echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
    echo "ERROR: SHA-256 verification failed for ${asset}" >&2
    exit 1
  }
else
  echo "WARN: no recorded SHA-256 for ${tag}; archive fetched over HTTPS without a digest check" >&2
fi

# The tarball ships a single top-level littlelink-<version>/ tree. Verify the
# layout before touching the live webroot, so a malformed archive can never
# leave nginx serving a half-written tree. The listing is written to a file
# first: piping `tar tzf` straight into `grep -q` dies on SIGPIPE under
# pipefail when grep exits on the early index.html match.
tar tzf "${tmpdir}/${asset}" >"${tmpdir}/listing.txt" || {
  echo "ERROR: cannot list ${asset} contents; refusing to deploy" >&2
  exit 1
}
grep -qx "littlelink-${tag#v}/index.html" "${tmpdir}/listing.txt" || {
  echo "ERROR: ${asset} does not contain littlelink-${tag#v}/index.html; refusing to deploy" >&2
  exit 1
}
grep -qx "littlelink-${tag#v}/css/style.css" "${tmpdir}/listing.txt" || {
  echo "ERROR: ${asset} does not contain littlelink-${tag#v}/css/style.css; refusing to deploy" >&2
  exit 1
}
mkdir -p "${tmpdir}/extract"
tar xzf "${tmpdir}/${asset}" -C "${tmpdir}/extract"
[[ -f "${tmpdir}/extract/littlelink-${tag#v}/index.html" ]] || {
  echo "ERROR: extracted ${asset} is missing index.html; refusing to deploy" >&2
  exit 1
}
# Refuse symlinks in the extracted tree: the webroot must be plain files,
# never a link out of /opt/littlelink into some other part of the system.
if [[ -n "$(find "${tmpdir}/extract/littlelink-${tag#v}" -type l -print -quit)" ]]; then
  echo "ERROR: extracted ${asset} contains symlinks; refusing to deploy" >&2
  exit 1
fi

# Download, verification and extraction are complete and the running service
# is untouched until here. Stop nginx only for the webroot swap, and restart
# it on any failure after the stop (EXIT trap) so a failed update leaves the
# previous release serving instead of a stopped service.
service_stopped=0
live_moved=0
restart_stopped_service() {
  if [[ "${service_stopped}" -eq 1 ]]; then
    systemctl start nginx 2>/dev/null || true
  fi
}
# On failure after the live tree was moved aside, restore it before
# restarting nginx — never leave /opt/littlelink absent (the next
# update's installation check would then fail too). The backup is
# kept until deployment succeeds.
restore_live_on_failure() {
  if [[ "${live_moved}" -eq 1 && -d "${parent}/.littlelink.old" ]]; then
    if [[ ! -e /opt/littlelink ]]; then
      mv "${parent}/.littlelink.old" /opt/littlelink 2>/dev/null || true
    elif [[ -f /opt/littlelink/index.html ]]; then
      # The new tree is already live: keep it (do not clobber a
      # completed deploy with the old page on a later failure).
      rm -rf "${parent}/.littlelink.old" 2>/dev/null || true
    else
      rm -rf /opt/littlelink.failed 2>/dev/null || true
      if mv /opt/littlelink /opt/littlelink.failed 2>/dev/null; then
        mv "${parent}/.littlelink.old" /opt/littlelink 2>/dev/null || true
        rm -rf /opt/littlelink.failed 2>/dev/null || true
      fi
    fi
  fi
}
trap 'rc=$?; if [[ $rc -ne 0 ]]; then restore_live_on_failure; fi; restart_stopped_service; rm -rf "${tmpdir}"' EXIT

parent="$(dirname /opt/littlelink)"
mkdir -p "${parent}"
rm -rf "${parent}/.littlelink.new"
mkdir -p "${parent}/.littlelink.new"
cp -a "${tmpdir}/extract/littlelink-${tag#v}/." "${parent}/.littlelink.new/"

# Preserve the operator's page across the swap: the tarball ships only the
# stock placeholder index.html and placeholder avatars, never the edited
# live files. Restoring them keeps a customised page customised.
if [[ -f /opt/littlelink/index.html ]]; then
  cp -a /opt/littlelink/index.html "${parent}/.littlelink.new/index.html"
fi
for avatar in avatar.png "avatar@2x.png"; do
  if [[ -f "/opt/littlelink/images/${avatar}" ]]; then
    cp -a "/opt/littlelink/images/${avatar}" "${parent}/.littlelink.new/images/${avatar}"
  fi
done

if systemctl is-active --quiet nginx 2>/dev/null; then
  service_stopped=1
  systemctl stop nginx
fi
rm -rf "${parent}/.littlelink.old"
if [[ -d /opt/littlelink ]]; then
  mv /opt/littlelink "${parent}/.littlelink.old"
  live_moved=1
fi
mv "${parent}/.littlelink.new" /opt/littlelink
if [[ "${service_stopped}" -eq 1 ]]; then
  systemctl start nginx
  service_stopped=0
fi
rm -rf "${parent}/.littlelink.old"

# Record the installed version outermost-refresh-proof: check_for_gh_release
# reads ~/.littlelink (app name lowercased, spaces stripped) to decide
# whether an update exists, so write the bare version there.
echo "${tag#v}" >"${HOME:-/root}/.littlelink"

echo "Installed LittleLink ${tag}"
EOF
chmod +x /usr/local/bin/littlelink-update
msg_ok "Created LittleLink Updater"

msg_info "Installing LittleLink"
$STD /usr/local/bin/littlelink-update "${var_littlelink_version:-v3.11.0}"
msg_ok "Installed LittleLink"

msg_info "Configuring Nginx"
# Mirrors upstream's own Docker nginx config (docker/Dockerfile at
# v3.11.0) adapted to the Debian nginx layout and this webroot: gzip on
# the text types the site actually serves, 7-day public caching on
# css/js/images/fonts, nosniff on every response. The site is a single
# static page; there is no server-side processing of any kind.
cat <<'EOF' >/etc/nginx/conf.d/littlelink.conf
server {
    listen 80;
    listen [::]:80;
    server_name _;

    root /opt/littlelink;
    index index.html;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_types text/plain text/css application/json application/javascript;

    add_header X-Content-Type-Options nosniff;

    location = /index.html {
        add_header Cache-Control "no-cache";
        add_header X-Content-Type-Options nosniff;
    }

    location ~* \.(?:css|js|jpg|jpeg|gif|png|ico|svg|woff2)$ {
        expires 7d;
        add_header Cache-Control "public";
        add_header X-Content-Type-Options nosniff;
        try_files $uri =404;
    }

    location / {
        add_header X-Content-Type-Options nosniff;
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

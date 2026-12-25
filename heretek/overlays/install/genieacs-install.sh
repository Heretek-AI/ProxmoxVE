#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/genieacs/genieacs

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

# GenieACS requires MongoDB 3.6+ and Node.js 12.13+ (upstream README/docs).
# The release tarball bundles no dependencies (mongodb node driver included),
# so both runtimes are installed with the core helpers before the app.
MONGO_VERSION="8.0" setup_mongodb
NODE_VERSION="22" setup_nodejs

msg_info "Creating GenieACS Updater"
cat <<'EOF' >/usr/local/bin/genieacs-update
#!/usr/bin/env bash
# Downloads the official GenieACS release tarball (genieacs-<version>.tgz
# from genieacs/genieacs GitHub releases), verifies its SHA-256 digest from
# the release asset metadata, runs npm install in a staging tree, and swaps
# it into /opt/genieacs. genieacs.env, ext/ and config/ survive the swap.
# Usage: genieacs-update [latest | vX.Y.Z]
set -euo pipefail

requested="${1:-latest}"
if [[ "${requested}" == "latest" ]]; then
  api_url="https://api.github.com/repos/genieacs/genieacs/releases/latest"
  tag=""
else
  tag="v${requested#v}"
  api_url="https://api.github.com/repos/genieacs/genieacs/releases/tags/${tag}"
fi

tmpdir="$(mktemp -d)"
staging=""
stopped_services=()

cleanup_updater() {
  local svc
  for svc in "${stopped_services[@]:-}"; do
    if [[ -n "${svc}" ]]; then
      systemctl start "genieacs-${svc}" 2>/dev/null || true
    fi
  done
  if [[ -n "${staging}" && -d "${staging}" ]]; then
    rm -rf "${staging}"
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_updater EXIT

# Upstream publishes no checksum file; the single release asset carries a
# sha256 digest in the API metadata (verified live for v1.2.16:
# genieacs-1.2.16+26032938e9.tgz =
# 9b404aa81b94bff39158ebfde0c3b5c795a8eb307cd8e334f301a151c0056352).
# Fail closed when no digest can be resolved, except for v1.2.16, which
# falls back to the digest recorded above (the asset name for that release
# is likewise recorded). For "latest" the tag is then recovered from the
# releases/latest redirect, so unauthenticated API rate limiting (HTTP
# 403, verified live) still resolves v1.2.16 without ever installing an
# unverified tarball; any other release requires the API digest.
release_json=""
if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 60 "${api_url}" 2>/dev/null)"; then
  release_json=""
fi
asset_line=""
if [[ -n "${release_json}" ]]; then
  asset_line="$(printf '%s' "${release_json}" | jq -r '
    .assets[]
    | select(.name | startswith("genieacs-") and endswith(".tgz"))
    | [.name, .browser_download_url, (.digest // "")] | @tsv' 2>/dev/null || true)"
  if [[ -z "${tag}" && -n "${release_json}" ]]; then
    tag="$(printf '%s' "${release_json}" | jq -r '.tag_name // empty' 2>/dev/null || true)"
  fi
fi
if [[ -z "${tag}" ]]; then
  tag="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 60 \
    https://github.com/genieacs/genieacs/releases/latest 2>/dev/null |
    grep -i '^location:' | head -n 1 | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
fi
case "${asset_line}" in
*$'\n'*)
  echo "ERROR: expected exactly one GenieACS release asset, found several; refusing to continue" >&2
  exit 1
  ;;
esac
if [[ "${asset_line}" != *$'\t'* && "${tag}" == "v1.2.16" ]]; then
  asset_line="$(printf 'genieacs-1.2.16+26032938e9.tgz\thttps://github.com/genieacs/genieacs/releases/download/v1.2.16/genieacs-1.2.16%%2B26032938e9.tgz\tsha256:9b404aa81b94bff39158ebfde0c3b5c795a8eb307cd8e334f301a151c0056352')"
fi
[[ "${asset_line}" == *$'\t'* ]] || {
  echo "ERROR: could not resolve a GenieACS release asset from ${api_url}; refusing to continue" >&2
  exit 1
}
IFS=$'\t' read -r asset asset_url asset_digest <<<"${asset_line}"
expected="${asset_digest#sha256:}"
[[ "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid GenieACS release tag: ${tag}" >&2
  exit 1
}
[[ "${asset}" =~ ^genieacs-[0-9]+\.[0-9]+\.[0-9]+\+[^[:space:]/]+\.tgz$ ||
  "${asset}" =~ ^genieacs-[0-9]+\.[0-9]+\.[0-9]+\.tgz$ ]] || {
  echo "ERROR: unexpected GenieACS asset name: ${asset}" >&2
  exit 1
}
[[ "${asset_url}" == https://github.com/genieacs/genieacs/releases/download/* ]] || {
  echo "ERROR: unexpected GenieACS download URL: ${asset_url}" >&2
  exit 1
}
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for ${asset}; refusing to install unverified" >&2
  exit 1
}
asset_version="${asset#genieacs-}"
asset_version="${asset_version%.tgz}"

if [[ -f /opt/genieacs/package.json ]]; then
  current_version="$(jq -r '.version // empty' /opt/genieacs/package.json 2>/dev/null || true)"
  if [[ "${current_version}" == "${asset_version}" ]]; then
    echo "GenieACS ${asset_version} is already installed; nothing to do"
    exit 0
  fi
fi

curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 300 "${asset_url}" -o "${tmpdir}/${asset}"
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}

# The tarball ships a single top-level package/ tree. Verify the layout
# before touching the live tree, so a malformed archive can never leave
# the services half-swapped.
tar tzf "${tmpdir}/${asset}" >"${tmpdir}/listing.txt" || {
  echo "ERROR: cannot list ${asset} contents; refusing to deploy" >&2
  exit 1
}
for required in package/package.json package/bin/genieacs-cwmp \
  package/bin/genieacs-ui package/bin/genieacs-fs package/bin/genieacs-nbi; do
  grep -qx "${required}" "${tmpdir}/listing.txt" || {
    echo "ERROR: ${asset} does not contain ${required}; refusing to deploy" >&2
    exit 1
  }
done
mkdir -p "${tmpdir}/extract"
tar xzf "${tmpdir}/${asset}" -C "${tmpdir}/extract"
[[ -f "${tmpdir}/extract/package/package.json" ]] || {
  echo "ERROR: extracted ${asset} is missing package/package.json; refusing to deploy" >&2
  exit 1
}

# Build the new tree (including node_modules) in staging first. The live
# tree and services stay untouched until staging is complete.
parent="$(dirname /opt/genieacs)"
mkdir -p "${parent}"
staging="${parent}/.genieacs.new"
rm -rf "${staging}"
mkdir -p "${staging}"
cp -a "${tmpdir}/extract/package/." "${staging}/"

# Preserve operator state across the swap: the environment file (holds the
# per-install UI JWT secret), extension scripts and any config directory.
if [[ -f /opt/genieacs/genieacs.env ]]; then
  cp -a /opt/genieacs/genieacs.env "${staging}/genieacs.env"
fi
if [[ -d /opt/genieacs/ext ]]; then
  mkdir -p "${staging}/ext"
  cp -a /opt/genieacs/ext/. "${staging}/ext/"
fi
if [[ -d /opt/genieacs/config ]]; then
  mkdir -p "${staging}/config"
  cp -a /opt/genieacs/config/. "${staging}/config/"
fi

npm install --prefix "${staging}" --omit=dev --no-audit --no-fund || {
  echo "ERROR: npm install failed for GenieACS ${asset_version}" >&2
  exit 1
}
if id genieacs >/dev/null 2>&1; then
  chown -R genieacs:genieacs "${staging}"
fi

for svc in cwmp ui fs nbi; do
  if systemctl is-active --quiet "genieacs-${svc}" 2>/dev/null; then
    stopped_services+=("${svc}")
    systemctl stop "genieacs-${svc}"
  fi
done

rm -rf "${parent}/.genieacs.old"
if [[ -d /opt/genieacs ]]; then
  mv /opt/genieacs "${parent}/.genieacs.old"
fi
mv "${staging}" /opt/genieacs
staging=""
systemctl daemon-reload
for svc in "${stopped_services[@]:-}"; do
  if [[ -n "${svc}" ]]; then
    systemctl start "genieacs-${svc}"
  fi
done
stopped_services=()
rm -rf "${parent}/.genieacs.old"
echo "Installed GenieACS ${asset_version}"
EOF
chmod +x /usr/local/bin/genieacs-update
msg_ok "Created GenieACS Updater"

msg_info "Setting Up GenieACS User and Directories"
id genieacs >/dev/null 2>&1 || $STD useradd --system --no-create-home --user-group genieacs
mkdir -p /opt/genieacs/ext /var/log/genieacs
chown genieacs:genieacs /opt/genieacs/ext /var/log/genieacs
msg_ok "Set Up GenieACS User and Directories"

msg_info "Creating GenieACS Environment"
# Mirrors the upstream installation guide (docs.genieacs.com): one shared
# env file for all four services, a generated UI JWT secret, log files
# under /var/log/genieacs. Worker processes are pinned to 1: the upstream
# default (0) spawns one worker per host CPU, which inside an LXC sees the
# host CPU count and can exhaust MongoDB connections (verified live).
# Raise the per-service *_WORKER_PROCESSES values in this file to scale.
if [[ ! -f /opt/genieacs/genieacs.env ]]; then
  GENIEACS_JWT_SECRET="$(node -e "console.log(require('crypto').randomBytes(128).toString('hex'))")"
  cat <<EOF >/opt/genieacs/genieacs.env
GENIEACS_MONGODB_CONNECTION_URL=mongodb://127.0.0.1/genieacs
GENIEACS_CWMP_ACCESS_LOG_FILE=/var/log/genieacs/genieacs-cwmp-access.log
GENIEACS_NBI_ACCESS_LOG_FILE=/var/log/genieacs/genieacs-nbi-access.log
GENIEACS_FS_ACCESS_LOG_FILE=/var/log/genieacs/genieacs-fs-access.log
GENIEACS_UI_ACCESS_LOG_FILE=/var/log/genieacs/genieacs-ui-access.log
GENIEACS_DEBUG_FILE=/var/log/genieacs/genieacs-debug.yaml
GENIEACS_CWMP_WORKER_PROCESSES=1
GENIEACS_UI_WORKER_PROCESSES=1
GENIEACS_FS_WORKER_PROCESSES=1
GENIEACS_NBI_WORKER_PROCESSES=1
NODE_OPTIONS=--enable-source-maps
GENIEACS_EXT_DIR=/opt/genieacs/ext
GENIEACS_UI_JWT_SECRET=${GENIEACS_JWT_SECRET}
EOF
  chown genieacs:genieacs /opt/genieacs/genieacs.env
  chmod 600 /opt/genieacs/genieacs.env
fi
msg_ok "Created GenieACS Environment"

msg_info "Creating GenieACS Services"
for genieacs_svc in cwmp ui fs nbi; do
  case "${genieacs_svc}" in
  cwmp) genieacs_desc="CWMP" ;;
  ui) genieacs_desc="UI" ;;
  fs) genieacs_desc="FS" ;;
  nbi) genieacs_desc="NBI" ;;
  esac
  cat <<EOF >/etc/systemd/system/genieacs-${genieacs_svc}.service
[Unit]
Description=GenieACS ${genieacs_desc}
After=network.target mongod.service
Wants=mongod.service

[Service]
Type=simple
User=genieacs
EnvironmentFile=/opt/genieacs/genieacs.env
ExecStart=/opt/genieacs/bin/genieacs-${genieacs_svc}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
done
cat <<'EOF' >/etc/logrotate.d/genieacs
/var/log/genieacs/*.log /var/log/genieacs/*.yaml {
daily
rotate 30
compress
delaycompress
dateext
}
EOF
msg_ok "Created GenieACS Services"

msg_info "Installing GenieACS"
$STD /usr/local/bin/genieacs-update latest
msg_ok "Installed GenieACS"

msg_info "Enabling GenieACS Services"
$STD systemctl daemon-reload
for genieacs_svc in cwmp ui fs nbi; do
  $STD systemctl enable -q --now "genieacs-${genieacs_svc}"
done
for genieacs_svc in cwmp ui fs nbi; do
  if ! systemctl is-active --quiet "genieacs-${genieacs_svc}"; then
    msg_error "GenieACS ${genieacs_svc} failed to start; check: journalctl -u genieacs-${genieacs_svc}"
    exit 1
  fi
done
msg_ok "Started GenieACS Services"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/fluxerapp/fluxer

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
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
  curl
msg_ok "Installed Dependencies"

# --- Fluxer domain -----------------------------------------------------------
# FLUXER_DOMAIN is the one setting upstream requires in fluxer.env: the name
# (or IP address) people open Fluxer at. Default to this container's first
# IP; override at create time with var_fluxer_domain=<hostname-you-own>.
# Upstream refuses its own example domain, so fail here instead of at first
# container start.
FLUXER_DOMAIN_VALUE="${var_fluxer_domain:-}"
if [[ -z "${FLUXER_DOMAIN_VALUE}" ]]; then
  FLUXER_DOMAIN_VALUE="$(hostname -I | awk '{print $1}')"
fi
if [[ -z "${FLUXER_DOMAIN_VALUE}" ]]; then
  msg_error "Could not determine this container's IP address; set var_fluxer_domain to a hostname or IP and re-create."
  exit 1
fi
domain_lower="${FLUXER_DOMAIN_VALUE,,}"
if [[ "${domain_lower}" == "example.com" || "${domain_lower}" == *.example.com ||
  "${domain_lower}" == "example.org" || "${domain_lower}" == *.example.org ||
  "${domain_lower}" == "example.net" || "${domain_lower}" == *.example.net ]]; then
  msg_error "Invalid var_fluxer_domain: ${FLUXER_DOMAIN_VALUE} (reserved example domain; upstream Fluxer refuses to start with it)"
  exit 1
fi
# Strict IPv6 check (bare or [bracketed]): at most one "::" compression,
# 1-4 hex digits per group, exactly 8 groups uncompressed (an embedded
# IPv4 tail counts as 2), and brackets only as a matched pair.
is_valid_ipv6() {
  local addr="$1" rest="" v4_groups=0 compressed=0
  if [[ "${addr}" == \[*\] ]]; then
    addr="${addr#\[}"
    addr="${addr%\]}"
  elif [[ "${addr}" == '['* || "${addr}" == *']' ]]; then
    return 1
  fi
  [[ -n "${addr}" ]] || return 1
  if [[ "${addr}" == *"::"* ]]; then
    compressed=1
    [[ "${addr}" != *:::* ]] || return 1
    rest="${addr#*::}"
    [[ "${rest}" != *"::"* ]] || return 1
  fi
  if [[ "${addr}" == *.* ]]; then
    local v4="${addr##*:}" octet
    [[ "${v4}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for octet in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
      ((10#${octet} <= 255)) || return 1
    done
    # Placeholder group for the IPv4 tail (counts as the second group).
    addr="${addr%:*}:0"
    v4_groups=1
    [[ -n "${addr}" ]] || return 1
  fi
  # read drops a trailing empty field, so reject a lone edge colon here.
  if [[ "${addr}" == :* && "${addr}" != ::* ]]; then
    return 1
  fi
  if [[ "${addr}" == *: && "${addr}" != *:: ]]; then
    return 1
  fi
  local -a parts=()
  local old_ifs="${IFS}"
  IFS=':'
  read -ra parts <<<"${addr}"
  IFS="${old_ifs}"
  local part groups=0 idx
  for idx in "${!parts[@]}"; do
    part="${parts[$idx]}"
    if [[ -z "${part}" ]]; then
      # An empty group is only legal as the gap a "::" makes at an edge.
      if [[ "${compressed}" -ne 1 ]]; then
        return 1
      fi
      if [[ "${idx}" -eq 0 && "${addr}" == ::* ]]; then
        continue
      fi
      if [[ "${idx}" -eq $((${#parts[@]} - 1)) && "${addr}" == *:: ]]; then
        continue
      fi
      if [[ "${idx}" -gt 0 && "${idx}" -lt $((${#parts[@]} - 1)) ]]; then
        continue
      fi
      return 1
    fi
    [[ "${part}" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
    groups=$((groups + 1))
  done
  groups=$((groups + v4_groups))
  if [[ "${compressed}" -eq 1 ]]; then
    ((groups <= 7))
  else
    ((groups == 8))
  fi
}
if [[ ! "${FLUXER_DOMAIN_VALUE}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]] &&
  ! is_valid_ipv6 "${FLUXER_DOMAIN_VALUE}"; then
  msg_error "Invalid var_fluxer_domain: ${FLUXER_DOMAIN_VALUE} (expected a bare hostname or IP address, no scheme, port or path)"
  exit 1
fi
# fluxer.env always carries the bare address; URL displays re-bracket IPv6.
FLUXER_DOMAIN_VALUE="${FLUXER_DOMAIN_VALUE#\[}"
FLUXER_DOMAIN_VALUE="${FLUXER_DOMAIN_VALUE%\]}"
FLUXER_URL_HOST="${FLUXER_DOMAIN_VALUE}"
if [[ "${FLUXER_URL_HOST}" == *:* ]]; then
  FLUXER_URL_HOST="[${FLUXER_URL_HOST}]"
fi
if [[ "${FLUXER_DOMAIN_VALUE}" =~ ^(10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; then
  msg_warn "FLUXER_DOMAIN is a private IP address: Fluxer serves a certificate from its own authority, so browsers warn until each device trusts it (http://${FLUXER_URL_HOST}/fluxer-root.crt), and passkeys do not work on an IP address."
fi

msg_info "Installing Docker"
if ! setup_docker; then
  msg_error "Docker installation failed; Fluxer needs Docker Engine with the Compose plugin"
  exit 1
fi
msg_ok "Installed Docker"

# --- Fluxer version pin ------------------------------------------------------
# Pinned to the fluxer-release published 2026-12-15 (verified live against
# the upstream release assets). The release compose.yaml already carries
# this exact image tag; the installer additionally verifies the downloaded
# files against the SHA-256 recorded for the pinned release and refuses to
# deploy anything else. An operator override (var_fluxer_version) is
# structure-checked (image tag + published ports) but cannot be hash-pinned
# ahead of its release, and says so.
FLUXER_VERSION="${var_fluxer_version:-2026.1215.42847}"
if [[ ! "${FLUXER_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_fluxer_version: ${FLUXER_VERSION} (expected a fluxer-release version such as 2026.1215.42847)"
  exit 1
fi
PINNED_VERSION="2026.1215.42847"
PINNED_COMPOSE_SHA256="a6e58312be96b88b66065f19d4784a40ef849e3dfaa9370153eec31a874b31cd"
PINNED_ENV_SHA256="875f69bb9d61d90f5687c5b1d25ed4c7d2ebe96d1b7f5169e061b5807df33595"

msg_info "Creating Fluxer Updater"
# fluxer-update is the one path install and /usr/bin/update share (the same
# model as sharkord-update): it resolves the target release, changes only
# the image tag in /opt/fluxer/compose.yaml — upstream's documented compose
# upgrade step — pulls the image and restarts the service, verifying health
# afterwards. /opt/fluxer/fluxer.env is never rewritten, so FLUXER_DOMAIN
# and any operator secrets (for example an SMTP password added later) stay
# exactly as the operator left them.
cat <<'EOF' >/usr/local/bin/fluxer-update
#!/usr/bin/env bash
# Usage: fluxer-update [latest | <version> | fluxer-release@<version>]
set -euo pipefail

requested="${1:-latest}"
version=""
if [[ "${requested}" == "latest" ]]; then
  # Prefer the API; fall back to the download redirect (releases/latest ->
  # .../tag/fluxer-release%40<version>) when the unauthenticated API rate
  # limit is hit.
  tag="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 \
    --max-time 60 https://api.github.com/repos/fluxerapp/fluxer/releases/latest \
    2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1 || true)"
  version="${tag##*@}"
  if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    location="$(curl -fsSI --proto '=https' --tlsv1.2 --retry 3 \
      --connect-timeout 30 --max-time 60 \
      https://github.com/fluxerapp/fluxer/releases/latest 2>/dev/null |
      grep -i '^location:' | head -n 1 | tr -d '\r' || true)"
    version="$(grep -oP 'fluxer-release(?:%40|@)\K[0-9]+\.[0-9]+\.[0-9]+' \
      <<<"${location}" | head -n 1 || true)"
  fi
else
  version="${requested#fluxer-release@}"
  version="${version#fluxer-release%40}"
fi
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: could not resolve a Fluxer release version from '${requested}'; refusing to update" >&2
  exit 1
}

compose_file="/opt/fluxer/compose.yaml"
[[ -f "${compose_file}" ]] || {
  echo "ERROR: ${compose_file} not found; no Fluxer compose installation here" >&2
  exit 1
}
current="$(grep -oP 'ghcr\.io/fluxerapp/fluxer:\K[0-9][0-9.]*' "${compose_file}" |
  head -n 1 || true)"
[[ "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the current Fluxer version from ${compose_file}" >&2
  exit 1
}
wait_healthy() {
  local _attempt
  for _attempt in {1..24}; do
    if (cd /opt/fluxer && docker compose exec -T fluxer fluxerd health \
      >/dev/null 2>&1); then
      return 0
    fi
    sleep 5
  done
  return 1
}

if [[ "${current}" == "${version}" ]]; then
  # The tag in compose.yaml can already match after an update that failed
  # its health check (that path leaves the new tag live). Verify the
  # running deployment before reporting success: start it if stopped, and
  # restart it once if it is up but unhealthy, so a retry can repair it.
  # Record whether it was already active: a deliberately stopped service
  # must stay stopped, so the start/restart repairs below only run when
  # it was running (the version-change path below already preserves a
  # stopped service the same way).
  fluxer_was_active=0
  if systemctl is-active --quiet fluxer 2>/dev/null; then
    fluxer_was_active=1
  fi
  # The tag can also match while the running container still uses an older
  # image (a pull or restart failed last time) and could report healthy on
  # that old code. Pull the expected image if it is missing or differs from
  # the running container's, and restart onto it.
  expected_image_id="$(docker image inspect --format '{{.Id}}' \
    "ghcr.io/fluxerapp/fluxer:${version}" 2>/dev/null || true)"
  running_container="$(cd /opt/fluxer && docker compose ps -q fluxer 2>/dev/null |
    head -n 1 || true)"
  running_image_id=""
  if [[ -n "${running_container}" ]]; then
    running_image_id="$(docker inspect --format '{{.Image}}' \
      "${running_container}" 2>/dev/null || true)"
  fi
  # A deliberately stopped service stays stopped: pull/restart/health
  # repair would start it against the operator's intent, so only a
  # pre-pulled image can be refreshed quietly here and the stopped
  # state is preserved exactly as the version-change path preserves it.
  if [[ "${fluxer_was_active}" -eq 0 ]]; then
    echo "Fluxer ${version} is already installed (service intentionally stopped; not started)"
    exit 0
  fi
  if [[ -z "${expected_image_id}" || "${running_image_id}" != "${expected_image_id}" ]]; then
    echo "Running Fluxer image does not match ${version}; pulling and restarting"
    if ! (cd /opt/fluxer && docker compose pull); then
      echo "ERROR: pulling ghcr.io/fluxerapp/fluxer:${version} failed; see journalctl -u fluxer" >&2
      exit 1
    fi
    if ! systemctl restart fluxer; then
      echo "ERROR: failed to restart fluxer on ${version}; see journalctl -u fluxer" >&2
      exit 1
    fi
  fi
  if ! wait_healthy; then
    echo "Fluxer ${version} is not healthy; restarting the fluxer service"
    if ! systemctl restart fluxer; then
      echo "ERROR: failed to restart fluxer on ${version}; see journalctl -u fluxer" >&2
      exit 1
    fi
    if ! wait_healthy; then
      echo "ERROR: Fluxer ${version} did not become healthy; see journalctl -u fluxer" >&2
      exit 1
    fi
  fi
  echo "Fluxer ${version} is already installed and healthy"
  exit 0
fi

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
cp -a "${compose_file}" "${backup}"

echo "Updating Fluxer ${current} -> ${version}"
sed -i -E "s|ghcr\.io/fluxerapp/fluxer:[0-9][0-9.]*|ghcr.io/fluxerapp/fluxer:${version}|" \
  "${compose_file}"
grep -qF "ghcr.io/fluxerapp/fluxer:${version}" "${compose_file}" || {
  cp -a "${backup}" "${compose_file}"
  echo "ERROR: image tag update did not apply to ${compose_file}; restored ${current}" >&2
  exit 1
}

if ! (cd /opt/fluxer && docker compose pull); then
  cp -a "${backup}" "${compose_file}"
  echo "ERROR: pulling ghcr.io/fluxerapp/fluxer:${version} failed; restored ${current}" >&2
  exit 1
fi

# From here the new tag is live: once the new release has started it may
# have upgraded the database in the fluxer-data volume, and an older release
# cannot run on a newer database. If the restart or health check fails,
# leave compose.yaml on the new version and point at the logs and upstream's
# rollback procedure (restore the pre-upgrade backup fluxerd took) instead
# of silently downgrading the tag.
if systemctl is-active --quiet fluxer 2>/dev/null; then
  if ! systemctl restart fluxer; then
    echo "ERROR: failed to restart fluxer on ${version}; see journalctl -u fluxer" >&2
    exit 1
  fi
else
  if ! (cd /opt/fluxer && docker compose up -d); then
    cp -a "${backup}" "${compose_file}"
    echo "ERROR: starting Fluxer ${version} failed; restored ${current}" >&2
    exit 1
  fi
fi
if ! wait_healthy; then
  echo "ERROR: Fluxer ${version} did not become healthy; see journalctl -u fluxer" >&2
  echo "If its database was upgraded, an older release cannot run on it: restore the pre-upgrade backup (see upstream rollback docs) before downgrading the tag." >&2
  exit 1
fi
echo "Updated Fluxer to ${version}"
EOF
chmod +x /usr/local/bin/fluxer-update
msg_ok "Created Fluxer Updater"

msg_info "Downloading Fluxer ${FLUXER_VERSION} Compose Configuration"
# Fetch the exact files the pinned release publishes (the source-tree copies
# refuse to run without FLUXER_VERSION set). Downloads land in a scratch
# directory and are verified before anything is installed into /opt/fluxer.
download_dir="$(mktemp -d)"
# catch_errors (above) installed core's on_exit as the EXIT trap; it writes
# the container failure artifact and must keep running. Chain the scratch
# cleanup in front of it instead of replacing the trap, preserving the
# exit status on_exit reads on entry ($?): save it, clean up with errexit
# off, restore it via the subshell, then call on_exit.
_fluxer_install_exit() {
  local _rc=$?
  set +e
  rm -rf "${download_dir}"
  (exit "$_rc")
  on_exit
}
trap _fluxer_install_exit EXIT
release_base="https://github.com/fluxerapp/fluxer/releases/download/fluxer-release%40${FLUXER_VERSION}"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
  -o "${download_dir}/compose.yaml" "${release_base}/compose.yaml"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 120 \
  -o "${download_dir}/fluxer.env" "${release_base}/fluxer.env"

if [[ "${FLUXER_VERSION}" == "${PINNED_VERSION}" ]]; then
  echo "${PINNED_COMPOSE_SHA256}  ${download_dir}/compose.yaml" | sha256sum -c --quiet - || {
    msg_error "SHA-256 verification failed for the pinned compose.yaml; refusing to install"
    exit 1
  }
  echo "${PINNED_ENV_SHA256}  ${download_dir}/fluxer.env" | sha256sum -c --quiet - || {
    msg_error "SHA-256 verification failed for the pinned fluxer.env; refusing to install"
    exit 1
  }
else
  msg_warn "var_fluxer_version overrides the pinned release; verifying compose structure only (image tag and ports), no recorded checksum exists for ${FLUXER_VERSION}"
fi

# Whatever the version source, the deployed compose must be the upstream
# release file for exactly this version: pinned image tag, the published
# ports (web 80/443, HTTP/3 443/udp, voice 7881/tcp + 7882/udp) and the
# fluxer-data volume at /var/lib/fluxer.
grep -qF "image: ghcr.io/fluxerapp/fluxer:${FLUXER_VERSION}" "${download_dir}/compose.yaml" || {
  msg_error "Downloaded compose.yaml does not pin ghcr.io/fluxerapp/fluxer:${FLUXER_VERSION}; refusing to install"
  exit 1
}
for required_port in '"80:80"' '"443:443"' '"443:443/udp"' '"7881:7881"' '"7882:7882/udp"'; do
  grep -qF -- "${required_port}" "${download_dir}/compose.yaml" || {
    msg_error "Downloaded compose.yaml is missing published port ${required_port}; refusing to install"
    exit 1
  }
done
grep -qF "fluxer-data:/var/lib/fluxer" "${download_dir}/compose.yaml" || {
  msg_error "Downloaded compose.yaml is missing the fluxer-data volume; refusing to install"
  exit 1
}
grep -q '^FLUXER_DOMAIN=' "${download_dir}/fluxer.env" || {
  msg_error "Downloaded fluxer.env has no FLUXER_DOMAIN line; refusing to install"
  exit 1
}
msg_ok "Downloaded and verified Fluxer ${FLUXER_VERSION} configuration"

msg_info "Creating Fluxer Configuration"
mkdir -p /opt/fluxer
install -m 0644 "${download_dir}/compose.yaml" /opt/fluxer/compose.yaml
# The validated domain (bare hostname or IP only, so it cannot break the
# sed replacement) replaces the example domain in the upstream template.
# fluxer.env later holds operator secrets such as an SMTP password, so it
# is installed mode 600 from the start; nothing secret is generated here —
# Fluxer creates its own database passwords and keys inside its data volume
# on first start.
sed -i "s|^FLUXER_DOMAIN=.*|FLUXER_DOMAIN=${FLUXER_DOMAIN_VALUE}|" "${download_dir}/fluxer.env"
grep -qxF "FLUXER_DOMAIN=${FLUXER_DOMAIN_VALUE}" "${download_dir}/fluxer.env" || {
  msg_error "Failed to set FLUXER_DOMAIN=${FLUXER_DOMAIN_VALUE} in fluxer.env"
  exit 1
}
install -m 0600 "${download_dir}/fluxer.env" /opt/fluxer/fluxer.env
msg_ok "Created Fluxer Configuration"

msg_info "Creating Fluxer Service"
cat <<'EOF' >/etc/systemd/system/fluxer.service
[Unit]
Description=Fluxer self-hosted chat server (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/fluxer
ExecStart=/usr/bin/docker compose up
ExecStop=/usr/bin/docker compose down
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Fluxer Service"

msg_info "Pulling Fluxer ${FLUXER_VERSION} Image"
(cd /opt/fluxer && $STD docker compose pull) || {
  msg_error "Pulling ghcr.io/fluxerapp/fluxer:${FLUXER_VERSION} failed"
  exit 1
}
msg_ok "Pulled Fluxer Image"

msg_info "Starting Fluxer Service"
if ! systemctl enable -q --now fluxer; then
  msg_error "Failed to start the fluxer service; check journalctl -u fluxer"
  exit 1
fi
msg_ok "Started Fluxer Service"

# First start creates the database, passwords and keys inside the
# fluxer-data volume and takes a minute or two. Wait for fluxerd's own
# health check (the same signal upstream documents) before asking for the
# setup token; if it never turns healthy, warn instead of failing the whole
# install — systemd keeps the service retrying and the journal says why.
msg_info "Waiting for Fluxer to become healthy"
fluxer_healthy=0
for _ in {1..60}; do
  if (cd /opt/fluxer && docker compose exec -T fluxer fluxerd health \
    >/dev/null 2>&1); then
    fluxer_healthy=1
    break
  fi
  sleep 5
done

# The setup token is printed once by fluxerd setup-token for the setup
# wizard, which creates the first admin account. Save it mode 600 for the
# operator (like the sharkord owner token), never print it to the build log.
setup_token_output=""
# Core traces with set -x under DEV_MODE_TRACE=true; its xtrace would print
# the expanded setup token on stderr. Keep tracing off from capture until
# the token is safely in the mode-600 file, then restore the prior state.
fluxer_trace_was_on=0
case "$-" in
*x*) fluxer_trace_was_on=1 ;;
esac
set +x
if [[ "${fluxer_healthy}" -eq 1 ]]; then
  setup_token_output="$(cd /opt/fluxer && docker compose exec -T fluxer \
    fluxerd setup-token 2>/dev/null || true)"
fi
install -m 0600 /dev/null /root/fluxer.creds
if [[ -n "${setup_token_output}" ]]; then
  {
    printf 'Fluxer setup token (first launch; the setup wizard asks for it):\n\n'
    printf '%s\n\n' "${setup_token_output}"
    printf 'Open https://%s and paste the token to create the first admin account.\n' "${FLUXER_URL_HOST}"
    printf 'Anyone holding this token can finish first-time setup, so use it promptly, store it safely, then delete this file.\n'
    printf 'Reprint it any time with: docker compose -f /opt/fluxer/compose.yaml exec fluxer fluxerd setup-token\n'
  } >/root/fluxer.creds
  chmod 0600 /root/fluxer.creds
  if [[ "${fluxer_trace_was_on}" -eq 1 ]]; then
    set -x
  fi
  msg_ok "Saved setup token to /root/fluxer.creds"
else
  {
    printf 'The setup token could not be read during install (Fluxer may still be starting).\n\n'
    printf 'When it is healthy, print the token with:\n'
    printf '  docker compose -f /opt/fluxer/compose.yaml exec fluxer fluxerd setup-token\n'
    printf 'Then open https://%s and paste it into the setup wizard to create the first admin account.\n' "${FLUXER_URL_HOST}"
  } >/root/fluxer.creds
  chmod 0600 /root/fluxer.creds
  if [[ "${fluxer_trace_was_on}" -eq 1 ]]; then
    set -x
  fi
  msg_warn "Fluxer is not healthy yet and no setup token was saved; see /root/fluxer.creds and journalctl -u fluxer"
fi

motd_ssh
customize
cleanup_lxc

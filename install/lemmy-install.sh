#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/LemmyNet/lemmy

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Lemmy settings. All values can be preset for unattended installs.
#   LEMMY_VERSION       Tap package version (default: 0.19.22, the
#                       version pinned by the homebrew-tap formula;
#                       "latest" resolves from the tap manifest)
#   LEMMY_HOSTNAME      Public domain for the config hostname:
#                       (default: var_lemmy_hostname from the ct
#                       script, else the placeholder lemmy.local).
#                       Only a real public DNS name federates; see the
#                       notes printed at the end of the install.
#   LEMMY_BIND          Listen address written to the config bind:
#                       (default: 127.0.0.1, the tap formula service
#                       bind. Set 0.0.0.0 or a LAN address only behind
#                       a TLS reverse proxy / trusted network: the
#                       server itself speaks plain HTTP.)
#   LEMMY_PORT          Listen port (default: 18036, the tap registry
#                       port; upstream's default is 8536)
#   TAP_ARCH            Tap package arch (default: linux-x86_64, the
#                       only arch the standalone pipeline publishes
#                       for this package)
#   TAP_RELEASE_BASE    Tap release base override (default: the
#                       per-package lemmy-latest rolling release, or
#                       lemmy-<version> when a version is pinned)
# PostgreSQL 16 runs in this container (core setup_postgresql /
# setup_postgresql_db); the binary's embedded migrations run against
# it at first start. pict-rs and the lemmy-ui web frontend are NOT
# bundled: the seeded config sets pictrs image_mode "None" exactly
# like the formula sample (remote images stay direct links, no local
# thumbnails; run pict-rs separately to enable image hosting). The
# host library libpq.so.5 the binary links against comes from the
# Debian libpq5 package installed below. The PostgreSQL password is
# generated once (openssl rand -hex 32) into the mode-0600 config and
# credentials files and never regenerated over an existing config.
LEMMY_VERSION="${LEMMY_VERSION:-0.19.22}"
LEMMY_HOSTNAME="${LEMMY_HOSTNAME:-${var_lemmy_hostname:-lemmy.local}}"
LEMMY_BIND="${LEMMY_BIND:-127.0.0.1}"
LEMMY_PORT="${LEMMY_PORT:-18036}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable editable config outside the versioned tap keg. It mirrors
# the formula etc/lemmy/config.hjson path but survives 'current'
# swaps, which would orphan a config kept inside the keg. It holds
# the PostgreSQL password, so it is mode 0600.
LEMMY_CONFIG_FILE="/opt/lemmy/etc/lemmy/config.hjson"
LEMMY_VAR_DIR="/opt/lemmy/var/lemmy"
LEMMY_DB_CREDS_FILE="/root/lemmy-db-credentials.txt"
LEMMY_SAMPLE_CONFIGS=("/opt/lemmy/current/share/lemmy/config.hjson" "/opt/lemmy/current/etc/lemmy/config.hjson")

# Bare public domain, per-label: each label starts and ends with an
# alphanumeric and contains only alphanumerics and hyphens.
lemmy_hostname_valid() {
  local hostname="$1"
  [[ "$hostname" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

# Loopback, wildcard, localhost, ::1, or a dotted-quad IPv4 address
# with each octet in range. Anything else (names, paths, whitespace)
# is refused before it can reach the config file.
lemmy_bind_valid() {
  local bind="$1" o1 o2 o3 o4 octet
  case "$bind" in
  0.0.0.0 | ::1 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$bind" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"
    for octet in "$o1" "$o2" "$o3" "$o4"; do
      if ((10#$octet > 255)); then
        return 1
      fi
    done
    return 0
  fi
  return 1
}

case "$LEMMY_PORT" in
*[!0-9]* | '')
  msg_error "Invalid LEMMY_PORT value: $LEMMY_PORT"
  exit 1
  ;;
*)
  # All-digit port passes through; the range check below applies.
  ;;
esac
if ((LEMMY_PORT < 1 || LEMMY_PORT > 65535)); then
  msg_error "LEMMY_PORT out of range (1-65535): $LEMMY_PORT"
  exit 1
fi
if ! lemmy_hostname_valid "$LEMMY_HOSTNAME"; then
  msg_error "Invalid LEMMY_HOSTNAME value: $LEMMY_HOSTNAME (expected a bare public domain such as lemmy.example.com, no scheme or path)"
  exit 1
fi
if ! lemmy_bind_valid "$LEMMY_BIND"; then
  msg_error "Invalid LEMMY_BIND value: $LEMMY_BIND (expected an IP address such as 127.0.0.1, 0.0.0.0, or ::1)"
  exit 1
fi
if [[ "$LEMMY_VERSION" != "latest" && ( ! "$LEMMY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$LEMMY_VERSION" == *".."* ) ]]; then
  msg_error "Invalid LEMMY_VERSION value: $LEMMY_VERSION"
  exit 1
fi

# Read one quoted key from the editable config without printing
# secrets to the terminal. Callers pass only the fixed key names
# bind/hostname here; the database URI is never read back this way.
lemmy_config_value() {
  local key="$1"
  sed -n "s/^[[:space:]]*${key}:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$LEMMY_CONFIG_FILE" 2>/dev/null | head -n 1
}

lemmy_config_bind() {
  local bind=""
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    bind="$(lemmy_config_value bind)"
  fi
  case "$bind" in
  '' | *[!A-Za-z0-9.:-]*)
    bind="127.0.0.1"
    ;;
  *)
    # Validated bind characters pass through unchanged.
    ;;
  esac
  printf '%s\n' "$bind"
}

lemmy_config_port() {
  local port=""
  if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$LEMMY_CONFIG_FILE" | head -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*)
    port="18036"
    ;;
  *)
    # All-digit port passes through; the range check below applies.
    ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18036"
  fi
  printf '%s\n' "$port"
}

# Probe host for a configured bind: wildcard and loopback binds are
# probed over loopback; a specific LAN bind is probed at that address.
lemmy_probe_host() {
  local bind="$1"
  case "$bind" in
  0.0.0.0 | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  ::1)
    printf '%s\n' "[::1]"
    ;;
  *)
    printf '%s\n' "$bind"
    ;;
  esac
}

# Bounded site probe: Lemmy answers GET /api/v3/site with HTTP 200
# once it is serving (unauthenticated).
lemmy_wait_for_site() {
  local bind port host deadline code probe_url
  bind="$(lemmy_config_bind)"
  port="$(lemmy_config_port)"
  host="$(lemmy_probe_host "$bind")"
  case "$host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/api/v3/site"
    ;;
  *)
    probe_url="${host}:${port}/api/v3/site"
    ;;
  esac
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Patch a seeded copy of the packaged sample (or the builtin fallback
# below) with the validated install-time values. Every value reaching
# sed here is validated above or generated as hex, so none of them can
# contain the | delimiter, an &, or a backslash. pict-rs stays
# disabled (image_mode "None", as sampled) because no image server is
# bundled, and tls_enabled stays true: it describes the public scheme
# federation peers must use, not a listener this binary terminates.
lemmy_patch_config() {
  local db_password="$1"
  sed -i \
    -e "s|^[[:space:]]*hostname:.*|hostname: \"${LEMMY_HOSTNAME}\"|" \
    -e "s|^[[:space:]]*bind:.*|bind: \"${LEMMY_BIND}\"|" \
    -e "s|^[[:space:]]*port:.*|port: ${LEMMY_PORT}|" \
    -e "s|^[[:space:]]*tls_enabled:.*|tls_enabled: true|" \
    -e "s|^[[:space:]]*uri:.*|uri: \"postgres://lemmy:${db_password}@127.0.0.1:5432/lemmy\"|" \
    -e "s|^[[:space:]]*image_mode:.*|image_mode: \"None\"|" \
    "$LEMMY_CONFIG_FILE"
}

# Seed the editable config once. Prefer the packaged sample from the
# tap keg (share/lemmy/config.hjson is the pristine pkgshare sample;
# etc/lemmy/config.hjson is the formula's editable copy); fall back to
# a builtin template matching the formula sample when neither ships.
lemmy_seed_config() {
  local db_password="$1" sample="" candidate
  mkdir -p "$(dirname "$LEMMY_CONFIG_FILE")" "$LEMMY_VAR_DIR"
  chmod 700 "$(dirname "$LEMMY_CONFIG_FILE")" "$LEMMY_VAR_DIR"
  for candidate in "${LEMMY_SAMPLE_CONFIGS[@]}"; do
    if [[ -s "$candidate" ]]; then
      sample="$candidate"
      break
    fi
  done
  (
    umask 077
    if [[ -n "$sample" ]]; then
      cp "$sample" "$LEMMY_CONFIG_FILE"
    else
      cat >"$LEMMY_CONFIG_FILE" <<EOF
{
  # Instance domain seen by users and federation peers. Actor URLs
  # derive from it; change it to the public hostname before federating.
  hostname: "${LEMMY_HOSTNAME}"

  # Plain-HTTP listen bind/port. Loopback by default (the formula
  # service bind); put a TLS reverse proxy in front for LAN or
  # federated use and keep tls_enabled: true then.
  bind: "${LEMMY_BIND}"
  port: ${LEMMY_PORT}
  tls_enabled: true

  database: {
    # PostgreSQL 16 in this container; embedded migrations run at
    # first start. The password below is generated at install time.
    uri: "postgres://lemmy:${db_password}@127.0.0.1:5432/lemmy"
  }

  pictrs: {
    # No pict-rs image server is bundled. "None" leaves remote
    # images as direct links (no local hosting or thumbnails); run
    # pict-rs separately, point url/api_key at it, and set
    # image_mode to "StoreLinkPreviews" to enable local images.
    url: "http://127.0.0.1:8080"
    image_mode: "None"
  }
}
EOF
    fi
  )
  lemmy_patch_config "$db_password"
  chmod 600 "$LEMMY_CONFIG_FILE"
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  libpq5 \
  openssl \
  python3 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing PostgreSQL 16"
PG_VERSION="16" setup_postgresql
msg_ok "Installed PostgreSQL 16"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (lemmy-latest / lemmy-<version>, both with --latest=false),
# so the repository-wide releases/latest/download default in
# tap-pkg.func never resolves to this package. Point the helper at
# the per-package tag unless the operator preset TAP_RELEASE_BASE;
# tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$LEMMY_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/lemmy-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/lemmy-${LEMMY_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing Lemmy from the homebrew-tap standalone release"
if ! tap_pkg_install lemmy "$LEMMY_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of lemmy failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=lemmy); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/lemmy/current/bin/lemmy_server ]]; then
  msg_error "Tap package activated but /opt/lemmy/current/bin/lemmy_server is missing or not executable."
  exit 1
fi
ln -sf /opt/lemmy/current/bin/lemmy_server /usr/local/bin/lemmy_server
msg_ok "Installed Lemmy from the tap"

msg_info "Creating Lemmy state directory"
mkdir -p "$LEMMY_VAR_DIR"
chmod 700 "$LEMMY_VAR_DIR"
msg_ok "Created state directory"

msg_info "Seeding Lemmy configuration and PostgreSQL database"
if [[ -s "$LEMMY_CONFIG_FILE" ]]; then
  # Never regenerate the database password over an existing config:
  # the running server and PostgreSQL agree on the password already
  # stored there, and setup_postgresql_db would create a second,
  # mismatched credential instead of updating the role.
  msg_info "Existing ${LEMMY_CONFIG_FILE} preserved; database password not regenerated"
else
  lemmy_db_password="$(openssl rand -hex 32)"
  # Pre-create the credentials file mode 0600 so the helper's append
  # never lands in a world-readable file, then enforce the mode again
  # after the helper has written the generated password into it.
  (
    umask 077
    : >"$LEMMY_DB_CREDS_FILE"
  )
  PG_DB_NAME="lemmy" PG_DB_USER="lemmy" PG_DB_PASS="$lemmy_db_password" PG_DB_CREDS_FILE="$LEMMY_DB_CREDS_FILE" setup_postgresql_db
  chmod 600 "$LEMMY_DB_CREDS_FILE"
  lemmy_seed_config "$lemmy_db_password"
  unset lemmy_db_password
  msg_ok "Generated Lemmy PostgreSQL password into the mode-0600 config and ${LEMMY_DB_CREDS_FILE} (never printed)"
fi
chmod 600 "$LEMMY_CONFIG_FILE"

# The binary loads its settings before clap parses arguments, so a
# version probe needs the seeded config (as in the formula test). The
# site probe after service start below is the authoritative check.
lemmy_version_probe="$(LEMMY_CONFIG_LOCATION="$LEMMY_CONFIG_FILE" lemmy_server --version 2>/dev/null || true)"
if [[ -n "$lemmy_version_probe" ]]; then
  msg_info "Lemmy binary: ${lemmy_version_probe}"
fi
unset lemmy_version_probe

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/lemmy.service
[Unit]
Description=Lemmy federated link aggregator server
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
Environment=LEMMY_CONFIG_LOCATION=${LEMMY_CONFIG_FILE}
ExecStart=/usr/local/bin/lemmy_server
WorkingDirectory=${LEMMY_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q lemmy
systemctl restart lemmy
msg_ok "Created Service"

msg_info "Waiting for Lemmy site probe"
if ! lemmy_wait_for_site; then
  msg_error "Lemmy did not pass the /api/v3/site probe within 120 seconds on $(lemmy_config_bind):$(lemmy_config_port). Check: journalctl -u lemmy"
  exit 1
fi
msg_ok "Lemmy site probe passed"

if [[ "$LEMMY_HOSTNAME" == "lemmy.local" ]]; then
  msg_info "Warning: hostname is the placeholder lemmy.local. Set hostname: to your real public domain in ${LEMMY_CONFIG_FILE} (then: systemctl restart lemmy) before federating; the placeholder only serves the local site probe."
fi
case "$(lemmy_config_bind)" in
127.* | ::1 | localhost)
  msg_info "Note: Lemmy binds loopback ($(lemmy_config_bind):$(lemmy_config_port)). For LAN or federated use keep tls_enabled: true, put a TLS reverse proxy on your public hostname in front of it, and/or set bind:/port: in ${LEMMY_CONFIG_FILE} and restart the service."
  ;;
*)
  msg_info "Warning: Lemmy binds $(lemmy_config_bind):$(lemmy_config_port) in plain HTTP (it has no TLS listener). Do not expose it raw to the internet; front it with a TLS reverse proxy on your public hostname and/or restrict it to a trusted network."
  ;;
esac
msg_info "Note: pict-rs is not bundled and image_mode is \"None\": remote images stay direct links with no local thumbnails. Run pict-rs separately and set pictrs.url/api_key plus image_mode \"StoreLinkPreviews\" in ${LEMMY_CONFIG_FILE} to enable local image hosting."
msg_info "Note: register the first account promptly after first start -- it becomes the admin -- then restrict registration in the site settings."

motd_ssh
customize
cleanup_lxc

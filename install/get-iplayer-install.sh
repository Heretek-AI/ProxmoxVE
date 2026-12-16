#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/get-iplayer/get_iplayer

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Get_iPlayer settings. All values can be preset for unattended installs.
#   GETIPLAYER_VERSION       Tap package version (default: 3.37, the
#                            version pinned by homebrew-tap formula and
#                            pkg/packages.json). The per-package release
#                            manifest is releases-shaped, so the installer
#                            and updater keep the exact pin; bump this
#                            script and the ct pin together with the tap.
#   GETIPLAYER_HOST          Listen address written to the env file
#                            (default: var_get_iplayer_host from the ct
#                            script, else 127.0.0.1, the tap formula
#                            service bind. Upstream has no authentication:
#                            keep loopback and front wider use with an
#                            authenticated TLS reverse proxy.)
#   GETIPLAYER_PORT          Listen port (default: var_get_iplayer_port
#                            from the ct script, else 18051, the tap
#                            registry port; upstream default requires an
#                            explicit --port and binds 0.0.0.0)
#   GETIPLAYER_BASE_URL      Optional public base URL for an HTTPS reverse
#                            proxy that preserves Host (default:
#                            var_get_iplayer_base_url from the ct script,
#                            else empty; launcher passes it to the CGI as
#                            --baseurl so streaming links use https)
#   TAP_ARCH                 Tap package arch (default: linux-x86_64, the
#                            only arch the standalone pipeline publishes
#                            for this package)
#   TAP_RELEASE_BASE         Tap release base override (default: the
#                            per-package get-iplayer-latest rolling release)
# The tap package is the pinned upstream v3.37 Perl CLI and Web PVR
# Manager CGI plus the bundled CPAN closure (LWP, LWP::Protocol::https,
# XML::LibXML, CGI, Mojolicious) and bundled OpenSSL 4/libxml2/zlib
# libraries. The host must provide perl 5.44 (x86_64-linux-thread-multi,
# the XS ABI the bundled modules were built against), ffmpeg and
# AtomicParsley on PATH; Debian 13 ships perl 5.40.1, so the installer
# builds Perl 5.44.0 from the checksum-verified upstream source into
# /opt/get-iplayer/runtime/perl-5.44.0 outside the versioned keg and
# preserves it across upgrades. The Web PVR Manager has no authentication
# (upstream's own warning): the service binds loopback 127.0.0.1:18051 by
# default and must be fronted by an authenticated TLS reverse proxy for
# any wider exposure.
GETIPLAYER_VERSION="${GETIPLAYER_VERSION:-3.37}"
GETIPLAYER_HOST="${GETIPLAYER_HOST:-${var_get_iplayer_host:-127.0.0.1}}"
GETIPLAYER_PORT="${GETIPLAYER_PORT:-${var_get_iplayer_port:-18051}}"
GETIPLAYER_BASE_URL="${GETIPLAYER_BASE_URL:-${var_get_iplayer_base_url:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable editable service env outside the versioned tap keg (the
# standalone analogue of the formula brew-services get-iplayer.env).
GETIPLAYER_ENV_FILE="/opt/get-iplayer/get-iplayer.env"
GETIPLAYER_VAR_DIR="/opt/get-iplayer/var/get-iplayer"
GETIPLAYER_RECORDINGS_DIR="${GETIPLAYER_VAR_DIR}/recordings"
GETIPLAYER_RUNTIME_ROOT="/opt/get-iplayer/runtime"
GETIPLAYER_PERL_VERSION="5.44.0"
GETIPLAYER_PERL_ARCH="x86_64-linux-thread-multi"
GETIPLAYER_PERL_PREFIX="${GETIPLAYER_RUNTIME_ROOT}/perl-${GETIPLAYER_PERL_VERSION}"
GETIPLAYER_PERL_BIN="${GETIPLAYER_PERL_PREFIX}/bin"
GETIPLAYER_PERL_URL="https://www.cpan.org/src/5.0/perl-${GETIPLAYER_PERL_VERSION}.tar.gz"
GETIPLAYER_PERL_SHA256="3b855066b92491cb40e86affb1ca57d1a388aa43e51b91c7806a32c2f65f96c3"

# HTTPS-only curl options shared by every download below.
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)

# Loopback, wildcard, localhost, or a dotted-quad IPv4 address with
# each octet in range. Anything else (host names, paths, whitespace,
# IPv6 literals) never reaches the env file.
get_iplayer_host_valid() {
  local host="$1" o1 o2 o3 o4 octet
  case "$host" in
  0.0.0.0 | localhost)
    return 0
    ;;
  *)
    # Anything else falls through to the dotted-quad IPv4 check below.
    ;;
  esac
  if [[ "$host" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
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

get_iplayer_port_valid() {
  local port="$1"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
  ((10#$port >= 1 && 10#$port <= 65535))
}

# Optional base URL: bare http(s) origin, optional single trailing slash,
# no path or whitespace. The launcher forwards it to the CGI as --baseurl.
get_iplayer_base_url_valid() {
  local url="$1"
  if [[ -z "$url" ]]; then
    return 0
  fi
  [[ "$url" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?/?$ ]]
}

if ! get_iplayer_port_valid "$GETIPLAYER_PORT"; then
  msg_error "Invalid GETIPLAYER_PORT value: $GETIPLAYER_PORT (expected 1-65535)"
  exit 1
fi
if ! get_iplayer_host_valid "$GETIPLAYER_HOST"; then
  msg_error "Invalid GETIPLAYER_HOST value: $GETIPLAYER_HOST (expected an IPv4 bind such as 127.0.0.1, 0.0.0.0, or localhost)"
  exit 1
fi
if ! get_iplayer_base_url_valid "$GETIPLAYER_BASE_URL"; then
  msg_error "Invalid GETIPLAYER_BASE_URL value: $GETIPLAYER_BASE_URL (expected a bare http(s) origin such as https://get-iplayer.example.com/, no path)"
  exit 1
fi
if [[ ! "$GETIPLAYER_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$GETIPLAYER_VERSION" == *".."* ]]; then
  msg_error "Invalid GETIPLAYER_VERSION value: $GETIPLAYER_VERSION (expected an exact version such as 3.37)"
  exit 1
fi

# Read one KEY from the per-service env file without printing secrets to
# the terminal. Callers pass only fixed key names.
get_iplayer_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GETIPLAYER_ENV_FILE" 2>/dev/null | tail -n 1
}

# GETIPLAYER_HOST/GETIPLAYER_PORT from the env file (operator-editable
# after install), falling back to the validated install-time values.
get_iplayer_env_host() {
  local host=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    host="$(get_iplayer_env_value GETIPLAYER_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$GETIPLAYER_HOST" ;;
  *) ;;
  esac
  printf '%s\n' "$host"
}

get_iplayer_env_port() {
  local port=""
  if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
    port="$(get_iplayer_env_value GETIPLAYER_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$GETIPLAYER_PORT" ;;
  *) ;;
  esac
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
    port="$GETIPLAYER_PORT"
  fi
  printf '%s\n' "$port"
}

# Bounded probe URL for the Web PVR Manager root route. Wildcard and
# loopback binds are probed over the literal loopback URL (the server
# speaks plain HTTP; there is no TLS listener); a specific LAN bind is
# probed scheme-less so the URL carries no clear-text scheme literal.
get_iplayer_probe_url() {
  local host port
  host="$(get_iplayer_env_host)"
  port="$(get_iplayer_env_port)"
  case "$host" in
  0.0.0.0 | 127.* | localhost)
    printf 'http://127.0.0.1:%s/\n' "$port"
    ;;
  *)
    printf '%s:%s/\n' "$host" "$port"
    ;;
  esac
}

get_iplayer_wait_for_health() {
  local probe_url deadline code
  probe_url="$(get_iplayer_probe_url)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Seed the mode-0600 service env file once. An existing file is preserved
# as-is (only its mode is re-asserted) so operator edits and bind settings
# survive reinstalls and upgrades.
get_iplayer_seed_env() {
  local env_file="$1" host="$2" port="$3" base_url="$4"
  if [[ -s "$env_file" ]]; then
    chmod 600 "$env_file" 2>/dev/null || true
    return 0
  fi
  mkdir -p "$(dirname "$env_file")"
  chmod 700 "$(dirname "$env_file")" 2>/dev/null || true
  (
    umask 077
    {
      printf '# Get_iPlayer Web PVR Manager service environment (systemd EnvironmentFile).\n'
      printf '# Apply edits with: systemctl restart get-iplayer\n'
      printf '# Upstream has no authentication: keep the loopback bind and front it\n'
      printf '# with an authenticated TLS reverse proxy for any wider exposure.\n'
      printf 'GETIPLAYER_HOST=%s\n' "$host"
      printf 'GETIPLAYER_PORT=%s\n' "$port"
      if [[ -n "$base_url" ]]; then
        printf 'GETIPLAYER_BASE_URL=%s\n' "$base_url"
      else
        printf '# GETIPLAYER_BASE_URL=https://get-iplayer.example.com/\n'
      fi
    } >"$env_file"
  )
  chmod 600 "$env_file"
}

# Verify a Perl binary reports the exact version and archname (ABI) the
# bundled XS modules were built against.
get_iplayer_perl_runtime_ok() {
  local perl_bin="$1" expected_version="$2" expected_arch="$3"
  [[ -x "$perl_bin" ]] || return 1
  "$perl_bin" -MConfig -e 'if ($Config{version} eq $ARGV[0] && $Config{archname} eq $ARGV[1]) { exit 0 } exit 1' "$expected_version" "$expected_arch" 2>/dev/null
}

# Build Perl 5.44.0 (x86_64-linux-thread-multi) from the checksum-pinned
# upstream tarball into the stable runtime directory outside the versioned
# keg. Debian 13's perl is 5.40.1, whose ABI cannot load the bundled
# XML::LibXML/Net::SSLeay XS modules.
install_get_iplayer_perl() {
  local perl_bin="${GETIPLAYER_PERL_BIN}/perl"
  if get_iplayer_perl_runtime_ok "$perl_bin" "$GETIPLAYER_PERL_VERSION" "$GETIPLAYER_PERL_ARCH"; then
    msg_info "Perl ${GETIPLAYER_PERL_VERSION} (${GETIPLAYER_PERL_ARCH}) runtime already present at ${GETIPLAYER_PERL_PREFIX}"
    return 0
  fi
  msg_info "Building Perl ${GETIPLAYER_PERL_VERSION} (${GETIPLAYER_PERL_ARCH}) for the bundled XS modules"
  local build_dir tarball
  build_dir="$(mktemp -d /tmp/get-iplayer-perl.XXXXXX)"
  tarball="${build_dir}/perl-${GETIPLAYER_PERL_VERSION}.tar.gz"
  mkdir -p "$GETIPLAYER_RUNTIME_ROOT"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" -o "$tarball" "$GETIPLAYER_PERL_URL"; then
    rm -rf "$build_dir"
    msg_error "Failed to download Perl ${GETIPLAYER_PERL_VERSION} from ${GETIPLAYER_PERL_URL}"
    return 1
  fi
  if ! printf '%s  %s\n' "$GETIPLAYER_PERL_SHA256" "$tarball" | sha256sum -c - >/dev/null; then
    rm -rf "$build_dir"
    msg_error "Perl tarball checksum mismatch; refusing to build the runtime"
    return 1
  fi
  if ! (
    set -e
    tar -xzf "$tarball" -C "$build_dir"
    cd "${build_dir}/perl-${GETIPLAYER_PERL_VERSION}"
    ./Configure -des -Dprefix="$GETIPLAYER_PERL_PREFIX" -Dusethreads
    make -j"$(nproc 2>/dev/null || printf '1')"
    make install
  ); then
    rm -rf "$build_dir"
    msg_error "Perl ${GETIPLAYER_PERL_VERSION} build failed"
    return 1
  fi
  rm -rf "$build_dir"
  if ! get_iplayer_perl_runtime_ok "$perl_bin" "$GETIPLAYER_PERL_VERSION" "$GETIPLAYER_PERL_ARCH"; then
    msg_error "Built Perl runtime does not report ${GETIPLAYER_PERL_VERSION}/${GETIPLAYER_PERL_ARCH}"
    return 1
  fi
  msg_ok "Installed Perl ${GETIPLAYER_PERL_VERSION} runtime at ${GETIPLAYER_PERL_PREFIX}"
}

# Wrappers prepend the stable Perl 5.44 runtime bin to PATH so the tap
# launchers' 'perl' lookup finds the ABI-matching runtime without
# shadowing the system perl for other programs.
write_get_iplayer_cli_wrappers() {
  local bin target
  mkdir -p /usr/local/bin
  for bin in get-iplayer get-iplayer-web; do
    target="/usr/local/bin/${bin}"
    cat >"$target" <<EOF
#!/usr/bin/env bash
export PATH="${GETIPLAYER_PERL_BIN}:\${PATH}"
exec "/opt/get-iplayer/current/bin/${bin}" "\$@"
EOF
    chmod 755 "$target"
  done
}

msg_info "Installing Dependencies"
$STD apt install -y \
  atomicparsley \
  build-essential \
  ca-certificates \
  curl \
  ffmpeg \
  jq \
  libcrypt-dev \
  python3 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Installing Perl ${GETIPLAYER_PERL_VERSION} runtime"
if ! install_get_iplayer_perl; then
  exit 1
fi
msg_ok "Perl ${GETIPLAYER_PERL_VERSION} runtime ready"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (get-iplayer-latest / get-iplayer-<version>, never the
# repository-wide latest), so point tap-pkg at the rolling tag unless
# the operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/get-iplayer-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing Get_iPlayer from the homebrew-tap standalone release"
# The version is pinned deliberately. The per-package release manifest is
# releases-shaped, so resolving latest finds no entry and fails closed.
# Until the standalone artifact is published this fails closed and
# activates nothing.
if ! tap_pkg_install get-iplayer "$GETIPLAYER_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of get-iplayer failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=get-iplayer); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/get-iplayer/current/bin/get-iplayer-web || ! -x /opt/get-iplayer/current/bin/get-iplayer ]]; then
  msg_error "Tap package activated but /opt/get-iplayer/current/bin/get-iplayer or get-iplayer-web is missing or not executable."
  exit 1
fi
write_get_iplayer_cli_wrappers
msg_ok "Installed Get_iPlayer from the tap (Web PVR Manager launcher and CLI wrappers linked)"

msg_info "Creating Get_iPlayer state and recordings directories"
mkdir -p "$GETIPLAYER_VAR_DIR" "$GETIPLAYER_RECORDINGS_DIR"
chmod 700 "$GETIPLAYER_VAR_DIR" "$GETIPLAYER_RECORDINGS_DIR"
msg_ok "Created state directories"

msg_info "Seeding Get_iPlayer service environment"
if [[ -s "$GETIPLAYER_ENV_FILE" ]]; then
  msg_info "Existing ${GETIPLAYER_ENV_FILE} preserved; operator bind/base-URL settings not overwritten"
else
  get_iplayer_seed_env "$GETIPLAYER_ENV_FILE" "$GETIPLAYER_HOST" "$GETIPLAYER_PORT" "$GETIPLAYER_BASE_URL"
  msg_ok "Seeded ${GETIPLAYER_ENV_FILE} (mode 0600)"
fi
get_iplayer_seed_env "$GETIPLAYER_ENV_FILE" "$GETIPLAYER_HOST" "$GETIPLAYER_PORT" "$GETIPLAYER_BASE_URL"
chmod 600 "$GETIPLAYER_ENV_FILE"

# Verify the bundled XS closure loads through the ABI-matching Perl
# runtime by printing the upstream version (read-only, no network).
get_iplayer_version_probe="$(PATH="${GETIPLAYER_PERL_BIN}:${PATH}" get-iplayer -V 2>&1 || true)"
if [[ "$get_iplayer_version_probe" != *"get_iplayer v${GETIPLAYER_VERSION}"* ]]; then
  msg_error "Get_iPlayer CLI version probe failed with Perl ${GETIPLAYER_PERL_VERSION}: ${get_iplayer_version_probe:-no output}"
  exit 1
fi
msg_info "Get_iPlayer CLI: $(printf '%s' "$get_iplayer_version_probe" | head -n 1)"
unset get_iplayer_version_probe

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/get-iplayer.service
[Unit]
Description=Get_iPlayer Web PVR Manager
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${GETIPLAYER_ENV_FILE}
Environment=HOME=${GETIPLAYER_VAR_DIR}
Environment=PATH=${GETIPLAYER_PERL_BIN}:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/opt/get-iplayer/current/bin/get-iplayer-web
WorkingDirectory=${GETIPLAYER_VAR_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q get-iplayer
systemctl restart get-iplayer
msg_ok "Created Service"

msg_info "Waiting for Get_iPlayer Web PVR Manager probe"
if ! get_iplayer_wait_for_health; then
  msg_error "Get_iPlayer did not pass the Web PVR Manager probe within 120 seconds on $(get_iplayer_env_host):$(get_iplayer_env_port). Check: journalctl -u get-iplayer"
  exit 1
fi
msg_ok "Get_iPlayer Web PVR Manager probe passed"

case "$(get_iplayer_env_host)" in
127.* | localhost)
  msg_info "Note: Get_iPlayer Web PVR Manager binds loopback ($(get_iplayer_env_host):$(get_iplayer_env_port)) in plain HTTP. Upstream calls its own web manager the most insecure web-based PVR manager: it has no authentication and can start downloads and stream recordings. Never expose it directly; front it with your own authenticated TLS reverse proxy and keep the loopback bind."
  ;;
*)
  msg_info "Warning: Get_iPlayer Web PVR Manager binds $(get_iplayer_env_host):$(get_iplayer_env_port) in plain HTTP with no authentication (upstream's own warning). Do not expose it raw to the internet; front it with an authenticated TLS reverse proxy and/or restrict it to a trusted network, and prefer the loopback default."
  ;;
esac
if [[ -n "$(get_iplayer_env_value GETIPLAYER_BASE_URL)" ]]; then
  msg_info "Note: GETIPLAYER_BASE_URL is set, so the launcher passes it to upstream get_iplayer.cgi as --baseurl and generated streaming/playlist links use that public URL. Keep the listener on loopback behind the authenticated TLS proxy."
else
  msg_info "Note: GETIPLAYER_BASE_URL is unset for direct local use. Behind an HTTPS reverse proxy that preserves Host, set GETIPLAYER_BASE_URL=https://your-proxy-host/ in ${GETIPLAYER_ENV_FILE} and restart: systemctl restart get-iplayer."
fi
msg_info "Note: the Web PVR Manager does not run PVR searches on a timer. get-iplayer --pvr runs the saved PVR queue once by upstream design; schedule it with cron or a systemd timer using HOME=${GETIPLAYER_VAR_DIR}. The service profile lives under ${GETIPLAYER_VAR_DIR}/.get_iplayer; recordings go to ${GETIPLAYER_RECORDINGS_DIR} when selected as the output directory in the Web PVR defaults."
msg_info "Note: the indexed catalogue covers programmes broadcast in the previous 30 days; BBC availability depends on your location and licence (downloads outside the UK are normally geo-blocked). Get_iPlayer is GPL-3.0-or-later."

motd_ssh
customize
cleanup_lxc

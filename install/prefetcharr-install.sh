#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/p-hueber/prefetcharr

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# prefetcharr settings. All values can be preset for unattended installs.
#   PREFETCHARR_VERSION              Tap package version (default: 1.7.1,
#                                    the version pinned by homebrew-tap
#                                    pkg/packages.json; "latest" resolves
#                                    from the tap manifest)
#   PREFETCHARR_MEDIA_SERVER_TYPE    Media server kind: Jellyfin, Emby,
#                                    Plex, or Tautulli (default:
#                                    var_prefetcharr_media_server_type,
#                                    else Jellyfin; case-insensitive on
#                                    input, canonicalised before seeding)
#   PREFETCHARR_MEDIA_SERVER_URL     Media server base URL (default:
#                                    var_prefetcharr_media_server_url, else
#                                    the packaged loopback Jellyfin URL)
#   PREFETCHARR_MEDIA_SERVER_API_KEY Media server API key / Plex token
#                                    (default: var_prefetcharr_media_server_api_key;
#                                    required unless an existing config is
#                                    preserved; never printed)
#   PREFETCHARR_SONARR_URL           Sonarr base URL (default:
#                                    var_prefetcharr_sonarr_url, else the
#                                    packaged loopback URL)
#   PREFETCHARR_SONARR_API_KEY       Sonarr API key (default:
#                                    var_prefetcharr_sonarr_api_key; required
#                                    unless an existing config is preserved;
#                                    never printed)
#   TAP_ARCH                         Tap package arch (default: linux-x86_64,
#                                    the only arch the standalone pipeline
#                                    publishes for this package)
#   TAP_RELEASE_BASE                 Tap release base override (default: the
#                                    per-package prefetcharr-latest rolling
#                                    release, or prefetcharr-<version> when
#                                    a version is pinned)
# prefetcharr is a Rust polling daemon: it periodically polls a
# Jellyfin/Emby/Plex/Tautulli media server for active TV playback and
# asks Sonarr to monitor and search upcoming episodes/seasons. It
# binds no listening socket (tap port 18045 is reserved only), so the
# probe below is process-based, never HTTP. Both API keys are
# operator-supplied: they are written only into the mode-0600 TOML
# config seeded from the packaged sample, and seeding fails closed
# naming any missing variable. Sonarr and the media server are
# external components and are not bundled.
PREFETCHARR_VERSION="${PREFETCHARR_VERSION:-1.7.1}"
PREFETCHARR_MEDIA_SERVER_TYPE="${PREFETCHARR_MEDIA_SERVER_TYPE:-${var_prefetcharr_media_server_type:-Jellyfin}}"
PREFETCHARR_MEDIA_SERVER_URL="${PREFETCHARR_MEDIA_SERVER_URL:-${var_prefetcharr_media_server_url:-http://127.0.0.1:8096}}"
PREFETCHARR_MEDIA_SERVER_API_KEY="${PREFETCHARR_MEDIA_SERVER_API_KEY:-${var_prefetcharr_media_server_api_key:-}}"
PREFETCHARR_SONARR_URL="${PREFETCHARR_SONARR_URL:-${var_prefetcharr_sonarr_url:-http://127.0.0.1:8989}}"
PREFETCHARR_SONARR_API_KEY="${PREFETCHARR_SONARR_API_KEY:-${var_prefetcharr_sonarr_api_key:-}}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The editable
# config mirrors the formula etc layout (etc/prefetcharr/config.toml)
# but is seeded under var (/opt/prefetcharr/var/prefetcharr), so a tap
# update never orphans or overwrites it: upgrades preserve the
# operator URLs and API keys seeded here.
PREFETCHARR_CONFIG_DIR="/opt/prefetcharr/var/prefetcharr"
PREFETCHARR_CONFIG_FILE="${PREFETCHARR_CONFIG_DIR}/config.toml"
PREFETCHARR_SAMPLE_FILE="/opt/prefetcharr/current/share/prefetcharr/config.toml"

# Values written into the TOML config must not be able to break out of
# the double-quoted string they land in: no double quote, no backslash,
# and no whitespace (which also excludes newlines) anywhere.
prefetcharr_toml_safe_value() {
  local name="$1" value="$2"
  case "$value" in
  *\"* | *\\* | *[[:space:]]*)
    msg_error "Invalid ${name} value: contains a quote, backslash, or whitespace character that cannot be stored safely in the TOML config"
    return 1
    ;;
  *)
    ;;
  esac
  return 0
}

# Base URL: scheme plus a bare host[:port] and an optional path, with
# no credentials, query, fragment, quote, or whitespace. Loopback and
# LAN hosts are expressible; a public host name is equally accepted by
# the pattern (it is configuration data, not a fetch target here).
prefetcharr_url_valid() {
  local name="$1" url="$2"
  if ! prefetcharr_toml_safe_value "$name" "$url"; then
    return 1
  fi
  if [[ ! "$url" =~ ^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/-]*)?$ ]]; then
    msg_error "Invalid ${name} value: $url (expected a base URL such as the packaged loopback default, with no credentials, query, or fragment)"
    return 1
  fi
  return 0
}

# Canonical media-server type. The daemon matches on the Jellyfin /
# Emby / Plex / Tautulli spellings, so normalise case-insensitively
# and refuse anything else before it reaches the config file.
prefetcharr_canonical_type() {
  local lowered=""
  lowered="$(printf '%s' "$PREFETCHARR_MEDIA_SERVER_TYPE" | tr '[:upper:]' '[:lower:]')"
  case "$lowered" in
  jellyfin)
    PREFETCHARR_MEDIA_SERVER_TYPE="Jellyfin"
    ;;
  emby)
    PREFETCHARR_MEDIA_SERVER_TYPE="Emby"
    ;;
  plex)
    PREFETCHARR_MEDIA_SERVER_TYPE="Plex"
    ;;
  tautulli)
    PREFETCHARR_MEDIA_SERVER_TYPE="Tautulli"
    ;;
  *)
    msg_error "Invalid PREFETCHARR_MEDIA_SERVER_TYPE value: $PREFETCHARR_MEDIA_SERVER_TYPE (expected one of Jellyfin, Emby, Plex, Tautulli)"
    return 1
    ;;
  esac
  return 0
}

if ! prefetcharr_url_valid PREFETCHARR_MEDIA_SERVER_URL "$PREFETCHARR_MEDIA_SERVER_URL"; then
  exit 1
fi
if ! prefetcharr_url_valid PREFETCHARR_SONARR_URL "$PREFETCHARR_SONARR_URL"; then
  exit 1
fi
if ! prefetcharr_canonical_type; then
  exit 1
fi
if [[ "$PREFETCHARR_VERSION" != "latest" ]]; then
  if [[ ! "$PREFETCHARR_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$PREFETCHARR_VERSION" == *".."* ]]; then
    msg_error "Invalid PREFETCHARR_VERSION value: $PREFETCHARR_VERSION"
    exit 1
  fi
fi

# The config is ready to preserve only when it exists and holds no
# packaged placeholder keys. A placeholder config was never usable, so
# a reinstall with operator-supplied keys may re-seed over it.
prefetcharr_config_ready() {
  [[ -s "$PREFETCHARR_CONFIG_FILE" ]] &&
    ! grep -qE 'REPLACE_WITH_(MEDIA_SERVER|SONARR)_API_KEY' "$PREFETCHARR_CONFIG_FILE"
}

# Bounded process probe: prefetcharr binds no socket (reserved tap
# port 18045 only), so success is the config file existing plus the
# same MainPID staying alive with a prefetcharr --config command line
# across two polls (or the journal showing the daemon reading its
# config). A daemon exiting at startup changes PID or state between
# polls and keeps the loop going until the deadline.
prefetcharr_wait_for_running() {
  local deadline pid seen_pid=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$PREFETCHARR_CONFIG_FILE" ]] && systemctl is-active --quiet prefetcharr 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value prefetcharr 2>/dev/null || true)"
      case "$pid" in
      '' | *[!0-9]*)
        pid=""
        ;;
      *)
        # All-digit PID passes through; the range check below applies.
        ;;
      esac
      if [[ -n "$pid" ]] && ((pid > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "prefetcharr" "/proc/${pid}/cmdline" &&
        grep -aq "config.toml" "/proc/${pid}/cmdline"; then
        if [[ "$pid" == "$seen_pid" ]]; then
          return 0
        fi
        seen_pid="$pid"
        if journalctl -u prefetcharr --no-pager -n 100 2>/dev/null | grep -q "reading config from"; then
          return 0
        fi
      else
        seen_pid=""
      fi
    else
      seen_pid=""
    fi
    sleep 3
  done
  return 1
}

msg_info "Installing Dependencies"
$STD apt install -y \
  ca-certificates \
  curl \
  jq \
  python3 \
  zstd
msg_ok "Installed Dependencies"

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned
# releases (prefetcharr-latest / prefetcharr-<version>, both with
# --latest=false), so the repository-wide releases/latest/download
# default in tap-pkg.func never resolves to this package. Point the
# helper at the per-package tag unless the operator preset
# TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$PREFETCHARR_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/prefetcharr-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/prefetcharr-${PREFETCHARR_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing prefetcharr from the homebrew-tap standalone release"
if ! tap_pkg_install prefetcharr "$PREFETCHARR_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of prefetcharr failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=prefetcharr); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/prefetcharr/current/bin/prefetcharr ]]; then
  msg_error "Tap package activated but /opt/prefetcharr/current/bin/prefetcharr is missing or not executable."
  exit 1
fi
if [[ ! -s "$PREFETCHARR_SAMPLE_FILE" ]]; then
  msg_error "Tap package activated but the packaged sample config ${PREFETCHARR_SAMPLE_FILE} is missing; refusing to guess the config layout."
  exit 1
fi
ln -sf /opt/prefetcharr/current/bin/prefetcharr /usr/local/bin/prefetcharr
msg_ok "Installed prefetcharr from the tap ($(prefetcharr --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding prefetcharr configuration"
mkdir -p "$PREFETCHARR_CONFIG_DIR"
chmod 700 "$PREFETCHARR_CONFIG_DIR"
if prefetcharr_config_ready; then
  # Never overwrite an operator-edited config on reinstall or upgrade:
  # it holds the URLs and API keys, and the packaged sample stays the
  # pristine reference under current/share/prefetcharr/config.toml.
  chmod 600 "$PREFETCHARR_CONFIG_FILE"
  msg_info "Existing ${PREFETCHARR_CONFIG_FILE} preserved; API keys not regenerated"
else
  # Fail closed when seeding a new (or still-placeholder) config:
  # name every missing environment variable instead of writing keys
  # the daemon would reject at startup. Values are never printed.
  prefetcharr_missing_keys=""
  case "$PREFETCHARR_MEDIA_SERVER_API_KEY" in
  '' | REPLACE_WITH_*)
    prefetcharr_missing_keys="${prefetcharr_missing_keys} PREFETCHARR_MEDIA_SERVER_API_KEY (or preset var_prefetcharr_media_server_api_key)"
    ;;
  *)
    ;;
  esac
  case "$PREFETCHARR_SONARR_API_KEY" in
  '' | REPLACE_WITH_*)
    prefetcharr_missing_keys="${prefetcharr_missing_keys} PREFETCHARR_SONARR_API_KEY (or preset var_prefetcharr_sonarr_api_key)"
    ;;
  *)
    ;;
  esac
  if [[ -n "$prefetcharr_missing_keys" ]]; then
    msg_error "Missing required prefetcharr API key environment variable(s):${prefetcharr_missing_keys}; refusing to seed a config the daemon would reject. Preset them before creating the container."
    exit 1
  fi
  if ! prefetcharr_toml_safe_value PREFETCHARR_MEDIA_SERVER_API_KEY "$PREFETCHARR_MEDIA_SERVER_API_KEY"; then
    exit 1
  fi
  if ! prefetcharr_toml_safe_value PREFETCHARR_SONARR_API_KEY "$PREFETCHARR_SONARR_API_KEY"; then
    exit 1
  fi
  # Render the editable copy from the packaged sample: validated
  # values replace the type, both URLs, and both placeholder keys
  # (the caller-side validation above guarantees no TOML breakout).
  # The sample itself is never modified.
  if ! (
    umask 077
    PREFETCHARR_MEDIA_SERVER_TYPE="$PREFETCHARR_MEDIA_SERVER_TYPE" \
      PREFETCHARR_MEDIA_SERVER_URL="$PREFETCHARR_MEDIA_SERVER_URL" \
      PREFETCHARR_MEDIA_SERVER_API_KEY="$PREFETCHARR_MEDIA_SERVER_API_KEY" \
      PREFETCHARR_SONARR_URL="$PREFETCHARR_SONARR_URL" \
      PREFETCHARR_SONARR_API_KEY="$PREFETCHARR_SONARR_API_KEY" \
      python3 - "$PREFETCHARR_SAMPLE_FILE" "$PREFETCHARR_CONFIG_FILE" <<'PY'
import os
import sys

sample_path, dest_path = sys.argv[1], sys.argv[2]
with open(sample_path, encoding="utf-8") as fh:
    text = fh.read()
replacements = {
    'type = "Jellyfin"': 'type = "%s"' % os.environ["PREFETCHARR_MEDIA_SERVER_TYPE"],
    "http://127.0.0.1:8096": os.environ["PREFETCHARR_MEDIA_SERVER_URL"],
    "REPLACE_WITH_MEDIA_SERVER_API_KEY": os.environ["PREFETCHARR_MEDIA_SERVER_API_KEY"],
    "http://127.0.0.1:8989": os.environ["PREFETCHARR_SONARR_URL"],
    "REPLACE_WITH_SONARR_API_KEY": os.environ["PREFETCHARR_SONARR_API_KEY"],
}
for needle, value in replacements.items():
    if needle not in text:
        raise ValueError("packaged sample is missing expected entry: %s" % needle)
    text = text.replace(needle, value, 1)
if "REPLACE_WITH_" in text:
    raise ValueError("packaged sample still holds a placeholder key after rendering")
if os.path.lexists(dest_path):
    os.unlink(dest_path)
fd = os.open(dest_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
try:
    os.write(fd, text.encode("utf-8"))
finally:
    os.close(fd)
PY
  ); then
    msg_error "Failed to render ${PREFETCHARR_CONFIG_FILE} from the packaged sample ${PREFETCHARR_SAMPLE_FILE}."
    exit 1
  fi
  chmod 600 "$PREFETCHARR_CONFIG_FILE"
  msg_ok "Seeded ${PREFETCHARR_CONFIG_FILE} from the packaged sample (mode 0600, keys never printed)"
fi
unset PREFETCHARR_MEDIA_SERVER_API_KEY PREFETCHARR_SONARR_API_KEY
unset var_prefetcharr_media_server_api_key var_prefetcharr_sonarr_api_key

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/prefetcharr.service
[Unit]
Description=prefetcharr Sonarr prefetch poller (outbound only, no listening socket)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/prefetcharr --config ${PREFETCHARR_CONFIG_FILE}
WorkingDirectory=${PREFETCHARR_CONFIG_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q prefetcharr
systemctl restart prefetcharr
msg_ok "Created Service"

msg_info "Waiting for prefetcharr process probe"
if ! prefetcharr_wait_for_running; then
  msg_error "prefetcharr did not pass the process probe within 120 seconds (service active with --config ${PREFETCHARR_CONFIG_FILE} present). The daemon binds no socket (reserved port 18045 only), so no HTTP probe exists; it exits at startup when Sonarr is unreachable or the API keys are rejected. Check: journalctl -u prefetcharr"
  exit 1
fi
msg_ok "prefetcharr process probe passed"
msg_info "Note: prefetcharr binds no local port (tap port 18045 is reserved only) and reaches Sonarr and the media server outbound. Edit ${PREFETCHARR_CONFIG_FILE} (mode 0600) to change URLs, keys, or polling policy, then restart: systemctl restart prefetcharr."

motd_ssh
customize
cleanup_lxc

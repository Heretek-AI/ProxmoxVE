#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/luigi311/JellyPlex-Watched

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# JellyPlex-Watched settings. All values can be preset for unattended installs.
#   JELLYPLEX_WATCHED_VERSION  Tap package version (default: 9.1.0, the version
#                              pinned by homebrew-tap pkg/packages.json; keep
#                              the pin in step with the tap package)
#   TAP_ARCH                   Tap package arch (default: linux-x86_64, the
#                              only arch the standalone pipeline publishes)
#   TAP_RELEASE_BASE           Tap release base override (default: the
#                              per-package jellyplex-watched-latest rolling
#                              release, or jellyplex-watched-<version> when an
#                              exact version is pinned)
# JellyPlex-Watched is a Python sync daemon that periodically synchronizes
# watched/in-progress history between Plex, Jellyfin and Emby servers. It
# binds no listening socket (tap port 18129 is reserved only and binds
# nothing), so there is no host/port variable and no HTTP probe; the probe
# below is an honest process probe. The upstream app generates no secrets of
# its own: all media-server credentials are operator-supplied, so the
# installer seeds the editable mode-0600 YAML config from the packaged
# upstream sample only when absent, preserves an existing config across
# reinstalls and updates, and never prints or regenerates credentials.
JELLYPLEX_WATCHED_VERSION="${JELLYPLEX_WATCHED_VERSION:-9.1.0}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state directory outside the versioned tap keg. The editable config
# mirrors the formula etc layout but lives under var
# (/opt/jellyplex-watched/var/jellyplex-watched), so a tap update never
# orphans or overwrites operator edits seeded here.
JELLYPLEX_WATCHED_STATE_DIR="/opt/jellyplex-watched/var/jellyplex-watched"
JELLYPLEX_WATCHED_CONFIG_FILE="${JELLYPLEX_WATCHED_STATE_DIR}/config.yaml"
JELLYPLEX_WATCHED_SAMPLE_FILE="/opt/jellyplex-watched/current/share/jellyplex-watched/config.yaml"

if [[ "$JELLYPLEX_WATCHED_VERSION" != "latest" ]]; then
  if [[ ! "$JELLYPLEX_WATCHED_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ || "$JELLYPLEX_WATCHED_VERSION" == *".."* ]]; then
    msg_error "Invalid JELLYPLEX_WATCHED_VERSION value: $JELLYPLEX_WATCHED_VERSION (expected an exact version such as 9.1.0)"
    exit 1
  fi
fi

# Seed the editable config once from the pristine packaged sample. An
# existing non-empty config is preserved untouched (credentials are never
# regenerated or overwritten); either way the file ends mode 0600 and its
# directory mode 0700. Returns non-zero when a new config is needed but the
# sample is missing or the copy fails. Arguments: sample dir dest.
jellyplex_watched_seed_config() {
  local sample="$1" config_dir="$2" config_file="$3"
  if [[ -s "$config_file" ]]; then
    chmod 600 "$config_file" || return 1
    return 0
  fi
  if [[ ! -s "$sample" ]]; then
    msg_error "Packaged sample config not found at ${sample}; refusing to guess the config layout."
    return 1
  fi
  if ! mkdir -p "$config_dir"; then
    msg_error "Could not create config directory ${config_dir}."
    return 1
  fi
  chmod 700 "$config_dir" || return 1
  if ! install -m 0600 "$sample" "$config_file"; then
    msg_error "Could not seed ${config_file} from ${sample}."
    return 1
  fi
  chmod 600 "$config_file" || return 1
  return 0
}

# Bounded process probe: JellyPlex-Watched binds no socket (reserved tap
# port 18129 only), so success is the config file existing plus the same
# MainPID staying alive with the staged libexec/app/main.py command line
# across two polls (or the journal showing the daemon's Dryrun pass started).
# A launcher that exits because Python or the config is broken changes PID
# or state between polls and keeps the loop going until the deadline.
jellyplex_watched_wait_for_running() {
  local deadline pid seen_pid=""
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    if [[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]] && systemctl is-active --quiet jellyplex-watched 2>/dev/null; then
      pid="$(systemctl show -p MainPID --value jellyplex-watched 2>/dev/null || true)"
      case "$pid" in
      '' | *[!0-9]*)
        pid=""
        ;;
      *)
        # All-digit PID passes through; the range check below applies.
        ;;
      esac
      if [[ -n "$pid" ]] && ((pid > 0)) && [[ -r "/proc/${pid}/cmdline" ]] &&
        grep -aq "libexec/app/main.py" "/proc/${pid}/cmdline"; then
        if [[ "$pid" == "$seen_pid" ]]; then
          return 0
        fi
        seen_pid="$pid"
        if journalctl -u jellyplex-watched --no-pager -n 100 2>/dev/null | grep -q "Dryrun:"; then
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

# The standalone package ships cp313 extension wheels (pydantic-core,
# PyYAML, charset-normalizer) and its relocated launcher invokes
# python3.13 from PATH. Debian 13's python3 package provides
# /usr/bin/python3.13; fail closed rather than enabling a dead service.
if ! command -v python3.13 >/dev/null 2>&1; then
  msg_error "python3.13 is not on PATH; the packaged JellyPlex-Watched wheels are cp313 builds and require CPython 3.13 (Debian 13 python3 provides it)."
  exit 1
fi

msg_info "Fetching tap-pkg helper"
mkdir -p /usr/local/lib/heretek
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o /usr/local/lib/heretek/tap-pkg.func \
  "${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}/heretek/lib/tap-pkg.func"
# shellcheck source=/dev/null
source /usr/local/lib/heretek/tap-pkg.func
msg_ok "Fetched tap-pkg helper"

# The standalone publish job creates per-package rolling/versioned releases
# (jellyplex-watched-latest / jellyplex-watched-<version>, both with
# --latest=false), so the repository-wide releases/latest/download default
# in tap-pkg.func never resolves to this package. Point the helper at the
# per-package tag unless the operator preset TAP_RELEASE_BASE; tap-pkg.func
# keeps a preset value. Until the standalone artifact is published this
# fails closed and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  if [[ "$JELLYPLEX_WATCHED_VERSION" == "latest" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/jellyplex-watched-latest"
  else
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/jellyplex-watched-${JELLYPLEX_WATCHED_VERSION}"
  fi
  export TAP_RELEASE_BASE
fi

msg_info "Installing JellyPlex-Watched from the homebrew-tap standalone release"
if ! tap_pkg_install jellyplex-watched "$JELLYPLEX_WATCHED_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of jellyplex-watched failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=jellyplex-watched); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/jellyplex-watched/current/bin/jellyplex-watched ]]; then
  msg_error "Tap package activated but /opt/jellyplex-watched/current/bin/jellyplex-watched is missing or not executable."
  exit 1
fi
if [[ ! -s "$JELLYPLEX_WATCHED_SAMPLE_FILE" ]]; then
  msg_error "Tap package activated but the packaged sample config ${JELLYPLEX_WATCHED_SAMPLE_FILE} is missing; refusing to guess the config layout."
  exit 1
fi
ln -sf /opt/jellyplex-watched/current/bin/jellyplex-watched /usr/local/bin/jellyplex-watched

# The launcher embeds its Python runtime path. In the standalone package
# that is relocated to "python3.13" from PATH; an absolute path that does
# not exist here means the package was not relocated for standalone hosts.
# Fail closed instead of writing a service that cannot start.
jellyplex_watched_launcher="$(readlink -f /opt/jellyplex-watched/current/bin/jellyplex-watched)"
jellyplex_watched_python="$(sed -n 's/^JELLYPLEX_WATCHED_PYTHON="\(.*\)"$/\1/p' "$jellyplex_watched_launcher" | head -n 1)"
case "$jellyplex_watched_python" in
/*)
  if [[ ! -x "$jellyplex_watched_python" ]]; then
    msg_error "JellyPlex-Watched launcher points at nonexistent Python runtime ${jellyplex_watched_python}; the standalone package is not relocated for this host yet. Refusing to enable a dead service."
    exit 1
  fi
  ;;
'')
  msg_error "JellyPlex-Watched launcher is missing JELLYPLEX_WATCHED_PYTHON; refusing to enable a dead service."
  exit 1
  ;;
*[!A-Za-z0-9._+-]* | */*)
  msg_error "JellyPlex-Watched launcher Python runtime '${jellyplex_watched_python}' is not a supported command name or path."
  exit 1
  ;;
*)
  if ! command -v "$jellyplex_watched_python" >/dev/null 2>&1; then
    msg_error "JellyPlex-Watched launcher Python runtime '${jellyplex_watched_python}' is not on PATH."
    exit 1
  fi
  ;;
esac
unset jellyplex_watched_launcher jellyplex_watched_python
msg_ok "Installed JellyPlex-Watched from the tap ($(jellyplex-watched --version 2>/dev/null || printf 'version probe failed'))"

msg_info "Seeding JellyPlex-Watched configuration"
if [[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]]; then
  msg_info "Existing ${JELLYPLEX_WATCHED_CONFIG_FILE} preserved; credentials not regenerated or overwritten"
else
  msg_info "Seeding ${JELLYPLEX_WATCHED_CONFIG_FILE} from the packaged sample (mode 0600)"
fi
if ! jellyplex_watched_seed_config "$JELLYPLEX_WATCHED_SAMPLE_FILE" "$JELLYPLEX_WATCHED_STATE_DIR" "$JELLYPLEX_WATCHED_CONFIG_FILE"; then
  exit 1
fi
chmod 700 "$JELLYPLEX_WATCHED_STATE_DIR"
chmod 600 "$JELLYPLEX_WATCHED_CONFIG_FILE"
if grep -qE 'PLEX_TOKEN_HERE|JELLYFIN_API_KEY_HERE|EMBY_API_KEY_HERE' "$JELLYPLEX_WATCHED_CONFIG_FILE" 2>/dev/null; then
  msg_info "Note: ${JELLYPLEX_WATCHED_CONFIG_FILE} still contains upstream placeholder URLs/credentials. Replace them with your Plex/Jellyfin/Emby values (and directions/mappings), then set dryrun: false to apply updates; upstream defaults to a safe dry run."
fi
msg_ok "Prepared JellyPlex-Watched configuration (mode 0600, placeholders must be replaced)"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/jellyplex-watched.service
[Unit]
Description=JellyPlex-Watched media watched-history sync (outbound only, no listening socket)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=YAML_FILE=${JELLYPLEX_WATCHED_CONFIG_FILE}
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/local/bin/jellyplex-watched
WorkingDirectory=${JELLYPLEX_WATCHED_STATE_DIR}
Restart=on-failure
RestartSec=5
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q jellyplex-watched
systemctl restart jellyplex-watched
msg_ok "Created Service"

msg_info "Waiting for JellyPlex-Watched process probe"
if ! jellyplex_watched_wait_for_running; then
  msg_error "JellyPlex-Watched did not pass the process probe within 120 seconds (service active with the staged libexec/app/main.py command line plus ${JELLYPLEX_WATCHED_CONFIG_FILE} present). The daemon binds no socket (reserved port 18129 only), so no HTTP probe exists; check Python 3.13, the YAML config and: journalctl -u jellyplex-watched"
  exit 1
fi
msg_ok "JellyPlex-Watched process probe passed"
msg_info "Note: JellyPlex-Watched binds no local port (tap port 18129 is reserved only) and reaches the configured Plex/Jellyfin/Emby servers outbound. Edit ${JELLYPLEX_WATCHED_CONFIG_FILE} (mode 0600) to replace the sample placeholder URLs/tokens, configure sync directions and mappings, and set dryrun: false (or JPW_DRYRUN=false), then restart: systemctl restart jellyplex-watched. Run 'jellyplex-watched login plex' interactively to obtain a Plex token."

motd_ssh
customize
cleanup_lxc

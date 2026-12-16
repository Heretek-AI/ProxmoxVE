#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/GameServerManagers/LinuxGSM

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# LinuxGSM settings. All values can be preset for unattended installs.
#   LINUXGSM_VERSION      Tap package version (default: 26.6.0, the exact
#                         version pinned by homebrew-tap pkg/packages.json
#                         and its formula; "latest" is rejected because
#                         the per-package tap release ships a
#                         releases-shaped manifest that tap_pkg_install
#                         cannot resolve from the repository-wide latest).
#   LINUXGSM_USER         Dedicated non-root account that owns instance
#                         state and runs LinuxGSM (default: linuxgsm).
#                         LinuxGSM refuses root except install/auto-install.
#   TAP_ARCH              Tap package arch (default: linux-x86_64, the
#                         only arch the standalone pipeline publishes
#                         for this package)
#   TAP_RELEASE_BASE      Tap release base override (default: the
#                         per-package linuxgsm-latest rolling release)
# LinuxGSM is a command-line tool, not a daemon: this installer creates
# no systemd unit, binds no listening socket, and generates no
# application secrets or credential files. Tap port 18124 is reserved
# only in the homebrew-tap port registry; each game server chooses its
# own game/query/RCON ports in its per-instance config. The tap package
# is a pinned upstream source tree (LinuxGSM v26.6.0 Bash scripts,
# config templates, icons, serverlist) plus a self-locating wrapper; the
# wrapper seeds each new instance's configuration under the stable state
# directory /opt/linuxgsm/var/linuxgsm (owned by the linuxgsm user, mode
# 0700, outside the versioned keg so updates preserve instances), with
# per-instance secret templates seeded mode 0600 and placeholders only.
LINUXGSM_VERSION="${LINUXGSM_VERSION:-26.6.0}"
LINUXGSM_USER="${LINUXGSM_USER:-linuxgsm}"
TAP_ARCH="${TAP_ARCH:-linux-x86_64}"
# Stable state/config directory outside the versioned tap keg. The
# /usr/local/bin/linuxgsm launcher wrapper exports it as LINUXGSM_VAR so
# tap updates (which swap /opt/linuxgsm/current) never touch instances,
# worlds, game files, logs, backups or per-instance configs.
LINUXGSM_STATE_DIR="/opt/linuxgsm/var/linuxgsm"
LINUXGSM_LAUNCHER="/usr/local/bin/linuxgsm"
LINUXGSM_PROBE_TIMEOUT=15

# Exact release version only: characters safe for next to the tap name
# and no "latest" (releases-shaped per-package manifest limitation).
linuxgsm_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != "latest" ]] || return 1
  if [[ "$version" == *".."* ]]; then
    return 1
  fi
  [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]
}

# Dedicated account name must be a plain local name.
linuxgsm_user_valid() {
  local user="$1"
  [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

if ! linuxgsm_version_valid "$LINUXGSM_VERSION"; then
  msg_error "Invalid LINUXGSM_VERSION value: $LINUXGSM_VERSION (expected an exact version such as 26.6.0; 'latest' is not supported because the per-package tap release manifest is releases-shaped)"
  exit 1
fi
if ! linuxgsm_user_valid "$LINUXGSM_USER"; then
  msg_error "Invalid LINUXGSM_USER value: $LINUXGSM_USER (expected a plain lowercase local user name)"
  exit 1
fi

# Bounded local launcher probe (no network, no listening socket): the
# wrapper must print the pinned version and list the bundled serverlist.
linuxgsm_probe() {
  local launcher="$1" output
  [[ -x "$launcher" ]] || return 1
  output="$(timeout "$LINUXGSM_PROBE_TIMEOUT" "$launcher" --version 2>/dev/null || true)"
  case "$output" in
  linuxgsm\ *"upstream GameServerManagers/LinuxGSM"*) ;;
  *)
    return 1
    ;;
  esac
  timeout "$LINUXGSM_PROBE_TIMEOUT" "$launcher" list 2>/dev/null | grep -q 'cs2server' || return 1
  return 0
}

msg_info "Installing Dependencies"
$STD apt install -y \
  bzip2 \
  ca-certificates \
  curl \
  gzip \
  jq \
  openssl \
  tar \
  tmux \
  wget \
  xz-utils \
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
# releases (linuxgsm-latest / linuxgsm-<version>, never the repository-
# wide latest), so point tap-pkg at the per-package tag unless the
# operator preset TAP_RELEASE_BASE; tap-pkg.func keeps a preset value.
# Until the linuxgsm standalone artifact is published this fails closed
# and activates nothing.
if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
  TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/linuxgsm-latest"
  export TAP_RELEASE_BASE
fi

msg_info "Installing LinuxGSM from the homebrew-tap standalone release"
# The version is pinned deliberately. tap_pkg_install's "latest"
# resolution reads a manifest with a top-level packages/artifacts
# array, but the per-package tap release ships a releases-shaped
# manifest ({"schema_version":1,"package":...,"latest":...,
# "releases":{"26.6.0":{"linux-x86_64":{...}}}}), so resolving "latest"
# finds no entry and fails closed. Keep the pin in step with
# homebrew-tap pkg/packages.json.
if ! tap_pkg_install linuxgsm "$LINUXGSM_VERSION" "$TAP_ARCH"; then
  msg_error "Tap install of linuxgsm failed (nothing was activated). The standalone package must be published first (homebrew-tap: workflow_dispatch 'Build Standalone Packages' with package=linuxgsm); check TAP_RELEASE_BASE=${TAP_RELEASE_BASE} and retry."
  exit 1
fi
if [[ ! -x /opt/linuxgsm/current/bin/linuxgsm ]]; then
  msg_error "Tap package activated but /opt/linuxgsm/current/bin/linuxgsm is missing or not executable."
  exit 1
fi
if [[ ! -s /opt/linuxgsm/current/libexec/linuxgsm-src/linuxgsm.sh ]]; then
  msg_error "Tap package activated but the pinned upstream source /opt/linuxgsm/current/libexec/linuxgsm-src/linuxgsm.sh is missing."
  exit 1
fi
msg_ok "Installed LinuxGSM from the tap"

msg_info "Creating dedicated LinuxGSM user and state directory"
if ! id -u "$LINUXGSM_USER" >/dev/null 2>&1; then
  $STD useradd --system --user-group --create-home --home-dir "$LINUXGSM_STATE_DIR" --shell /bin/bash "$LINUXGSM_USER"
fi
mkdir -p "$LINUXGSM_STATE_DIR"
chown "$LINUXGSM_USER:$LINUXGSM_USER" "$LINUXGSM_STATE_DIR"
chmod 0700 "$LINUXGSM_STATE_DIR"
msg_ok "Created ${LINUXGSM_USER} user and ${LINUXGSM_STATE_DIR} (mode 0700)"

# Stable launcher wrapper: defaults LINUXGSM_VAR to the state directory
# outside the versioned keg and execs the active package. The wrapper
# carries no credentials and is rewritten on reinstall/update only when
# missing; operators may override LINUXGSM_VAR in the environment.
if [[ ! -x "$LINUXGSM_LAUNCHER" ]]; then
  cat <<EOF >"$LINUXGSM_LAUNCHER"
#!/usr/bin/env bash
set -euo pipefail
export LINUXGSM_VAR="\${LINUXGSM_VAR:-${LINUXGSM_STATE_DIR}}"
exec /opt/linuxgsm/current/bin/linuxgsm "\$@"
EOF
  chmod 0755 "$LINUXGSM_LAUNCHER"
fi
msg_ok "Installed launcher wrapper at ${LINUXGSM_LAUNCHER}"

# No systemd service is created: LinuxGSM manages game servers itself
# from the instance config, and the tool itself opens no socket (tap
# port 18124 is reserved only). Verify the installed wrapper and pinned
# source answer the bounded offline probe before reporting success.
if ! linuxgsm_probe "$LINUXGSM_LAUNCHER"; then
  msg_error "LinuxGSM launcher probe failed for ${LINUXGSM_LAUNCHER} (expected --version and serverlist output). Check the installed package under /opt/linuxgsm/current."
  exit 1
fi
msg_ok "LinuxGSM launcher probe passed"

motd_ssh
customize
cleanup_lxc

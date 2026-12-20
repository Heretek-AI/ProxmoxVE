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
#   LINUXGSM_VERSION  Upstream GameServerManagers/LinuxGSM tag or "latest"
#                     (default: latest)
#   LINUXGSM_USER     Dedicated non-root account that owns instance state
#                     and runs LinuxGSM (default: linuxgsm). LinuxGSM refuses
#                     root except install/auto-install.
# LinuxGSM is a command-line tool, not a daemon: this installer creates
# no systemd unit, binds no listening socket, and generates no application
# secrets or credential files. The upstream source tree (linuxgsm.sh,
# lgsm/modules, lgsm/config-default, lgsm/data) is fetched directly from
# GameServerManagers/LinuxGSM GitHub releases into /opt/linuxgsm/src, and the
# native /usr/local/bin/linuxgsm wrapper seeds each new instance under
# /opt/linuxgsm/var/linuxgsm (owned by linuxgsm, mode 0700) with per-instance
# secret templates seeded mode 0600 and placeholders only.
LINUXGSM_VERSION="${LINUXGSM_VERSION:-latest}"
LINUXGSM_USER="${LINUXGSM_USER:-linuxgsm}"
LINUXGSM_DIR="/opt/linuxgsm"
LINUXGSM_SRC_DIR="/opt/linuxgsm/src"
LINUXGSM_VERSION_FILE="/opt/linuxgsm/VERSION"
LINUXGSM_BIN="/opt/linuxgsm/bin/linuxgsm"
LINUXGSM_STATE_DIR="/opt/linuxgsm/var/linuxgsm"
LINUXGSM_LAUNCHER="/usr/local/bin/linuxgsm"
LINUXGSM_PROBE_TIMEOUT=15

linuxgsm_version_valid() {
  local version="$1"
  [[ -n "$version" && "$version" != *".."* ]] || return 1
  [[ "$version" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]
}

linuxgsm_user_valid() {
  local user="$1"
  [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

if ! linuxgsm_version_valid "$LINUXGSM_VERSION"; then
  msg_error "Invalid LINUXGSM_VERSION value: $LINUXGSM_VERSION (expected latest or a release tag such as v26.6.0)"
  exit 1
fi
if ! linuxgsm_user_valid "$LINUXGSM_USER"; then
  msg_error "Invalid LINUXGSM_USER value: $LINUXGSM_USER (expected a plain lowercase local user name)"
  exit 1
fi

# Bounded local launcher probe (no network, no listening socket): the
# wrapper must print the installed version and list the bundled serverlist.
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
  xz-utils
msg_ok "Installed Dependencies"

linuxgsm_release_tag="latest"
if [[ "$LINUXGSM_VERSION" != "latest" ]]; then
  linuxgsm_release_tag="v${LINUXGSM_VERSION#v}"
fi
fetch_and_deploy_gh_release "linuxgsm" "GameServerManagers/LinuxGSM" "tarball" "$linuxgsm_release_tag" "$LINUXGSM_SRC_DIR"
unset linuxgsm_release_tag

if [[ ! -s "${LINUXGSM_SRC_DIR}/linuxgsm.sh" || ! -s "${LINUXGSM_SRC_DIR}/lgsm/data/serverlist.csv" ]]; then
  msg_error "Downloaded LinuxGSM source under ${LINUXGSM_SRC_DIR} is incomplete."
  exit 1
fi
if [[ ! -f "${HOME:-/root}/.linuxgsm" ]]; then
  msg_error "LinuxGSM release version marker missing after fetch."
  exit 1
fi
install -d -m 0755 "$LINUXGSM_DIR"
chmod 0755 "$LINUXGSM_SRC_DIR"
install -m 0644 "${HOME:-/root}/.linuxgsm" "$LINUXGSM_VERSION_FILE"

msg_info "Installing native LinuxGSM launcher"
install -d -m 0755 "${LINUXGSM_DIR}/bin"
cat <<'LAUNCHER' >"$LINUXGSM_BIN"
#!/usr/bin/env bash
set -euo pipefail

LINUXGSM_SOURCE_DIR="${LINUXGSM_SOURCE_DIR:-/opt/linuxgsm/src}"
LINUXGSM_VAR_ROOT="${LINUXGSM_VAR:-/opt/linuxgsm/var/linuxgsm}"
LINUXGSM_SERVERLIST="${LINUXGSM_SOURCE_DIR}/lgsm/data/serverlist.csv"
LINUXGSM_VERSION_FILE="/opt/linuxgsm/VERSION"

current_version() {
  if [[ -s "$LINUXGSM_VERSION_FILE" ]]; then
    tr -d '[:space:]' <"$LINUXGSM_VERSION_FILE"
  else
    printf 'unknown\n'
  fi
}

usage() {
  cat <<'USAGE'
Usage: linuxgsm [command]

LinuxGSM (Linux Game Server Managers) is a command-line manager for Linux
dedicated game servers.

  --version                 print version
  --help                    print this help
  list                      list supported game servers from the local list
  instances                 list server instances created under the state dir
  create <servername>       create a local instance (shortname or server name)
  <servername> <command>    run LinuxGSM for that instance, e.g.
                            install, start, stop, restart, monitor, details,
                            backup, update, console
USAGE
}

fail() {
  printf 'linuxgsm: %s\n' "$*" >&2
  exit 1
}

linuxgsm_lookup_server() {
  local input="$1"
  [[ -f "$LINUXGSM_SERVERLIST" ]] || fail "serverlist missing: $LINUXGSM_SERVERLIST"
  [[ "$input" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || return 1
  awk -F, -v name="$input" '
    NR > 1 {
      sub(/\r$/, "", $0)
      if ($1 == name || $2 == name) {
        print $2
        found = 1
        exit
      }
    }
    END { if (!found) exit 1 }
  ' "$LINUXGSM_SERVERLIST"
}

linuxgsm_shortname_for() {
  local server="$1"
  awk -F, -v name="$server" '
    NR > 1 {
      sub(/\r$/, "", $0)
      if ($2 == name) {
        print $1
        exit
      }
    }
  ' "$LINUXGSM_SERVERLIST"
}

linuxgsm_create_instance() {
  local input="$1" server shortname src root dir tmp
  server="$(linuxgsm_lookup_server "$input")" || fail "unknown game server: $input (run 'linuxgsm list')"
  [[ "$server" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "refusing unsafe server name: $server"
  shortname="$(linuxgsm_shortname_for "$server")"
  src="$LINUXGSM_SOURCE_DIR"
  [[ -f "$src/linuxgsm.sh" ]] || fail "LinuxGSM source missing: $src"
  [[ -d "$src/lgsm/modules" && -d "$src/lgsm/config-default" && -d "$src/lgsm/data" ]] ||
    fail "LinuxGSM source incomplete: $src"
  root="${LINUXGSM_VAR_ROOT}/servers"
  dir="$root/$server"
  if [[ -d "$dir" ]]; then
    printf '%s\n' "$dir"
    return 0
  fi
  if ! mkdir -p -- "$root"; then
    fail "could not create instance root: $root"
  fi
  tmp="$root/.$server.tmp.$$"
  if ! rm -rf -- "$tmp"; then
    fail "could not clear temporary instance tree: $tmp"
  fi
  if ! {
    mkdir -p -- "$tmp/lgsm/tmp" "$tmp/lgsm/lock" "$tmp/log" "$tmp/serverfiles" &&
    cp -R -- "$src/lgsm/modules" "$src/lgsm/config-default" "$src/lgsm/data" "$tmp/lgsm/" &&
    cp -- "$src/linuxgsm.sh" "$tmp/$server" &&
    cp -- "$src/linuxgsm.sh" "$tmp/lgsm/tmp/linuxgsm.sh" &&
    mkdir -p -- "$tmp/lgsm/config-lgsm/$server" &&
    cp -- "$src/lgsm/config-default/config-lgsm/common-template.cfg" "$tmp/lgsm/config-lgsm/$server/common.cfg" &&
    cp -- "$src/lgsm/config-default/config-lgsm/secrets-common-template.cfg" "$tmp/lgsm/config-lgsm/$server/secrets-common.cfg" &&
    cp -- "$src/lgsm/config-default/config-lgsm/instance-template.cfg" "$tmp/lgsm/config-lgsm/$server/$server.cfg" &&
    cp -- "$src/lgsm/config-default/config-lgsm/secrets-instance-template.cfg" "$tmp/lgsm/config-lgsm/$server/secrets-$server.cfg" &&
    sed -i \
      -e "s/shortname=\"core\"/shortname=\"$shortname\"/g" \
      -e "s/gameservername=\"core\"/gameservername=\"$server\"/g" \
      "$tmp/$server" &&
    chmod 0755 "$tmp/$server" "$tmp/lgsm/tmp/linuxgsm.sh" &&
    chmod 0600 "$tmp/lgsm/config-lgsm/$server/secrets-common.cfg" "$tmp/lgsm/config-lgsm/$server/secrets-$server.cfg"
  }; then
    rm -rf -- "$tmp"
    fail "could not initialize instance: $server"
  fi
  if ! mv -T -- "$tmp" "$dir"; then
    rm -rf -- "$tmp"
    [[ -d "$dir" ]] || fail "could not create instance: $server"
  fi
  printf '%s\n' "$dir"
}

case "${1:-}" in
-h | --help)
  usage
  exit 0
  ;;
--version)
  ver="$(current_version)"
  printf 'linuxgsm %s (upstream GameServerManagers/LinuxGSM %s)\n' "$ver" "$ver"
  exit 0
  ;;
"")
  usage
  exit 2
  ;;
list)
  [[ -f "$LINUXGSM_SERVERLIST" ]] || fail "serverlist missing: $LINUXGSM_SERVERLIST"
  printf '%-16s %-24s %s\n' "SHORTNAME" "SERVER" "GAME"
  awk -F, 'NR > 1 { sub(/\r$/, "", $0); printf "%-16s %-24s %s\n", $1, $2, $3 }' "$LINUXGSM_SERVERLIST"
  ;;
instances)
  root="${LINUXGSM_VAR_ROOT}/servers"
  if [[ -d "$root" ]]; then
    find "$root" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | sort
  fi
  ;;
create)
  [[ $# -eq 2 ]] || fail "usage: linuxgsm create <servername>"
  linuxgsm_create_instance "$2"
  ;;
*)
  server="$(linuxgsm_lookup_server "$1")" || fail "unknown command or game server: $1 (try 'linuxgsm --help' or 'linuxgsm list')"
  dir="$(linuxgsm_create_instance "$1")"
  shift
  cd "$dir"
  exec "./$server" "$@"
  ;;
esac
LAUNCHER
chmod 0755 "$LINUXGSM_BIN"
msg_ok "Installed native LinuxGSM launcher"

msg_info "Creating dedicated LinuxGSM user and state directory"
if ! id -u "$LINUXGSM_USER" >/dev/null 2>&1; then
  $STD useradd --system --user-group --create-home --home-dir "$LINUXGSM_STATE_DIR" --shell /bin/bash "$LINUXGSM_USER"
fi
mkdir -p "$LINUXGSM_STATE_DIR"
chown "$LINUXGSM_USER:$LINUXGSM_USER" "$LINUXGSM_STATE_DIR"
chmod 0700 "$LINUXGSM_STATE_DIR"
msg_ok "Created ${LINUXGSM_USER} user and ${LINUXGSM_STATE_DIR} (mode 0700)"

cat <<EOF >"$LINUXGSM_LAUNCHER"
#!/usr/bin/env bash
set -euo pipefail
export LINUXGSM_VAR="\${LINUXGSM_VAR:-${LINUXGSM_STATE_DIR}}"
exec ${LINUXGSM_BIN} "\$@"
EOF
chmod 0755 "$LINUXGSM_LAUNCHER"
msg_ok "Installed launcher wrapper at ${LINUXGSM_LAUNCHER}"

if ! linuxgsm_probe "$LINUXGSM_LAUNCHER"; then
  msg_error "LinuxGSM launcher probe failed for ${LINUXGSM_LAUNCHER} (expected --version and serverlist output)."
  exit 1
fi
msg_ok "LinuxGSM launcher probe passed"

motd_ssh
customize
cleanup_lxc

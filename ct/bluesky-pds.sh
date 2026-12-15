#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/bluesky-social/pds

APP="Bluesky PDS"
var_tags="${var_tags:-social;atproto;fediverse}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-16}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
# Set var_bluesky_pds_hostname to the public domain (for example
# pds.example.com) before creating the container when real federation
# is intended; empty seeds the placeholder bluesky-pds.local, which
# only works for the local health probe.
export var_bluesky_pds_hostname="${var_bluesky_pds_hostname:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/bluesky-pds-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("Bluesky PDS" would
# not survive lowercasing with the hyphen intact).
NSAPP="bluesky-pds"
var_install="${NSAPP}-install"
color
catch_errors

# PDS_PORT from the per-service env file (operator-editable), falling
# back to the tap registry port 18017 when unset or malformed.
bluesky_pds_health_port() {
  local port=""
  if [[ -s /opt/bluesky-pds/bluesky-pds.env ]]; then
    port="$(sed -n 's/^PDS_PORT=//p' /opt/bluesky-pds/bluesky-pds.env | tail -n 1)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="18017" ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="18017"
  fi
  printf '%s\n' "$port"
}

# Bounded health probe: the PDS answers /xrpc/_health with HTTP 200
# once it is serving (the formula caveat check). Any other result
# keeps the loop going until the deadline.
bluesky_pds_wait_for_health() {
  local port deadline code
  port="$(bluesky_pds_health_port)"
  deadline=$((SECONDS + 120))
  while ((SECONDS < deadline)); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 5 "http://127.0.0.1:${port}/xrpc/_health" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -L /opt/bluesky-pds/current && ! -x /opt/bluesky-pds/current/bin/bluesky-pds ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    msg_error "tap-pkg helper not found at /usr/local/lib/heretek/tap-pkg.func; reinstall ${APP}."
    exit 1
  fi

  # The packaged better-sqlite3 addon is built for Node 24 (upstream
  # Dockerfile pin); the launcher refuses any other major. Fail before
  # touching the tap package when the runtime no longer matches.
  local node_major=""
  node_major="$(node -v 2>/dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*/\1/p')"
  if [[ "$node_major" != "24" ]]; then
    msg_error "${APP} requires Node 24.x on PATH (found: ${node_major:-none}); reinstall ${APP} to provision it."
    exit 1
  fi

  # The standalone publish job creates per-package rolling/versioned
  # releases (bluesky-pds-latest / bluesky-pds-<version>, never the
  # repository-wide latest), so point tap-pkg at the rolling tag
  # unless the operator preset TAP_RELEASE_BASE.
  if [[ -z "${TAP_RELEASE_BASE:-}" ]]; then
    TAP_RELEASE_BASE="https://github.com/Heretek-AI/homebrew-tap/releases/download/bluesky-pds-latest"
    export TAP_RELEASE_BASE
  fi
  # shellcheck source=/dev/null
  source /usr/local/lib/heretek/tap-pkg.func

  msg_info "Updating ${APP} from the homebrew-tap standalone release"
  # tap_pkg_update only swaps `current` after download + checksum pass, so
  # a failure before the swap leaves the running version untouched. Roll
  # back only when this attempt actually changed `current`; an unconditional
  # rollback would silently downgrade to `.previous` on a transient fetch
  # or verification failure.
  local current_before=""
  current_before=$(readlink /opt/bluesky-pds/current 2>/dev/null || true)
  if ! tap_pkg_update bluesky-pds latest "${TAP_ARCH:-linux-x86_64}"; then
    local current_after=""
    current_after=$(readlink /opt/bluesky-pds/current 2>/dev/null || true)
    if [[ "$current_after" != "$current_before" ]]; then
      msg_error "Tap update failed after activation; rolling back"
      tap_pkg_rollback bluesky-pds || msg_error "Rollback failed"
      ln -sf /opt/bluesky-pds/current/bin/bluesky-pds /usr/local/bin/bluesky-pds 2>/dev/null || true
    else
      msg_error "Tap update failed before activation; current version unchanged"
    fi
    exit 1
  fi
  ln -sf /opt/bluesky-pds/current/bin/bluesky-pds /usr/local/bin/bluesky-pds
  msg_ok "Updated ${APP} package"

  msg_info "Restarting Service"
  if ! systemctl restart bluesky-pds; then
    msg_error "Failed to restart ${APP} on the updated package; rolling back"
    if tap_pkg_rollback bluesky-pds; then
      ln -sf /opt/bluesky-pds/current/bin/bluesky-pds /usr/local/bin/bluesky-pds
      systemctl restart bluesky-pds || true
    else
      msg_error "Rollback failed; check journalctl -u bluesky-pds"
    fi
    exit 1
  fi
  msg_ok "Restarted Service"

  # A swapped-in package can pass checksum verification yet fail to
  # serve (for example a Node ABI edge the launcher does not catch).
  # Probe the health endpoint before reporting success; on failure
  # roll back, restart the previous version, and probe that too.
  if bluesky_pds_wait_for_health; then
    msg_ok "Updated successfully!"
    exit 0
  fi
  msg_error "${APP} did not pass the /xrpc/_health probe on the updated package; rolling back"
  if tap_pkg_rollback bluesky-pds; then
    ln -sf /opt/bluesky-pds/current/bin/bluesky-pds /usr/local/bin/bluesky-pds
    systemctl restart bluesky-pds || true
    if bluesky_pds_wait_for_health; then
      msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
    else
      msg_error "Rollback version also failed the health probe; check journalctl -u bluesky-pds"
    fi
  else
    msg_error "Rollback failed; check journalctl -u bluesky-pds"
  fi
  exit 1
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Local health probe (plain HTTP on the container address; upstream has no TLS listener):${CL}"
# Scheme-less on purpose: the PDS serves plain HTTP on port 18017 in
# this install behind your own TLS reverse proxy, and a bare
# host keeps this banner free of any clear-text scheme literal.
echo -e "${TAB}${GATEWAY}${BGN}${IP}:18017/xrpc/_health${CL}"
echo -e "${INFO}${YW} Operator credentials (generated PDS admin password, never printed here): /root/bluesky-pds-credentials.txt (mode 0600, root only).${CL}"
echo -e "${INFO}${YW} Service secrets and settings: /opt/bluesky-pds/bluesky-pds.env (mode 0600). Set PDS_HOSTNAME there to your public domain before federating for real.${CL}"
echo -e "${INFO}${YW} The PDS binds all interfaces on port 18017 (upstream passes only the port to listen(), so no loopback bind exists). Do not expose it raw to the internet: front it with a TLS reverse proxy on your public hostname, exactly as upstream's compose stack puts Caddy in front.${CL}"
echo -e "${INFO}${YW} Data: /opt/bluesky-pds/var/bluesky-pds (SQLite state and disk blobstore, mode 0700).${CL}"

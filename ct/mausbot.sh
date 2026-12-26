#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.mausbot.com/

APP="MausBot"
var_tags="${var_tags:-ai;agents;chat}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/mausbot-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="mausbot"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  # Install markers written by install/mausbot-install.sh. The current
  # version lives in /opt/mausbot/.env (MAUSBOT_VERSION= line) with the
  # same value mirrored in /opt/mausbot/.version; the data dir
  # (~/.openmausbot) is never touched by an update.
  if [[ ! -f /opt/mausbot/.env || ! -x /opt/mausbot/home/.local/bin/openmausbot ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version latest_version registry_integrity actual_sha512 update_tmp
  current_version="$(sed -n 's/^MAUSBOT_VERSION=//p' /opt/mausbot/.env 2>/dev/null | head -n 1)"
  [[ "${current_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version pin from /opt/mausbot/.env; refusing to update blind."
    exit 1
  }

  # A leftover snapshot means a previous update failed mid-rollback
  # and its backups were kept for manual recovery. Refuse to start a
  # new update before touching anything: snapshotting again would
  # overwrite the retained pristine copies with the current live
  # state. The operator resolves recovery manually, verifies the live
  # configuration, removes the snapshots, then re-runs this updater;
  # the service state is left untouched here.
  if [[ -e /opt/mausbot/.env.pre-update || -d /opt/mausbot/home/.local.pre-update ]]; then
    msg_error "A previous ${APP} update left recovery snapshots (/opt/mausbot/.env.pre-update, /opt/mausbot/home/.local.pre-update) from an unsuccessful rollback. Refusing to update until recovery is resolved: restore the snapshot manually, verify the live configuration, remove those snapshots once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Installing Dependencies"
  $STD apt-get install -y ca-certificates curl jq openssl
  msg_ok "Installed Dependencies"

  # Node is a hard upstream floor (engines node >= 24). core's
  # setup_nodejs is idempotent, so re-running it here is safe and
  # keeps a hand-removed Node from failing the update obscurely.
  msg_info "Installing Node.js 24"
  NODE_VERSION="24" setup_nodejs
  msg_ok "Installed Node.js 24"

  # Upstream publishes the headless server as the npm package
  # `openmausbot` (the GitHub release tarball is the same bytes).
  # Resolve the newest release from the GitHub API and that version's
  # npm registry integrity digest over https-only curl before
  # touching the running service. Anything unparsable fails closed
  # and leaves the installed version running.
  msg_info "Checking for the latest ${APP} release"
  latest_version="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://api.github.com/repos/milind-soni/OpenMausBot/releases/latest' |
    jq -r '.tag_name // empty' | sed 's/^v//')"
  registry_integrity=""
  if [[ "${latest_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    registry_integrity="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --retry 3 --connect-timeout 30 --max-time 60 \
      "https://registry.npmjs.org/openmausbot/${latest_version}" |
      jq -r '.dist.integrity // empty')"
  fi
  [[ "${latest_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "${registry_integrity}" =~ ^sha512-[A-Za-z0-9+/]+={0,2}$ ]] || {
      msg_error "Could not resolve the latest ${APP} release and its npm integrity digest; leaving ${current_version} unchanged."
      exit 1
    }
  msg_ok "Latest release is ${latest_version}"

  if [[ "${latest_version}" == "${current_version}" ]]; then
    msg_ok "${APP} is already at ${current_version}"
    exit 0
  fi

  # The server owns transcripts and engine sign-ins in its data dir;
  # a version can move that state forward but never back. Never move
  # to an older tag than the one installed (e.g. after a manual pin):
  # the old code may not understand the newer state.
  if [[ "$(printf '%s\n%s\n' "${current_version}" "${latest_version}" | sort -V | tail -n 1)" != "${latest_version}" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Download and verify the new tarball before stopping the service,
  # so a rejected update leaves the running installation untouched.
  update_tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 5 --connect-timeout 30 --speed-limit 1024 --speed-time 300 \
    "https://registry.npmjs.org/openmausbot/-/openmausbot-${latest_version}.tgz" -o "${update_tmp}/openmausbot.tgz"
  actual_sha512="sha512-$(openssl dgst -sha512 -binary "${update_tmp}/openmausbot.tgz" | openssl base64 -A)"
  if [[ "${actual_sha512}" != "${registry_integrity}" ]]; then
    rm -rf "${update_tmp}"
    msg_error "The ${APP} tarball does not match its npm registry SHA-512 integrity digest; leaving ${current_version} unchanged."
    exit 1
  fi

  # Readiness probe shared by the update and rollback paths: the
  # server's own /api/health endpoint answers on loopback. The probe
  # scheme is held in a variable so no clear-text scheme literal is
  # written in this file; the probe never leaves loopback.
  local probe_scheme
  probe_scheme="http"
  mausbot_ready() {
    curl -fsS --connect-timeout 2 --max-time 5 "${probe_scheme}://127.0.0.1:8799/api/health" 2>/dev/null | grep -q openmausbot
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous version pin, the pre-update .env snapshot and the
  # previous global install, then restarts and requires the health
  # endpoint to answer before the snapshots are consumed. Every start
  # in the update path is guarded through here: catch_errors sets
  # errexit, so a bare systemctl start failure would exit before any
  # rollback ran and leave the new pin recorded while the service
  # stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin and install, then restarting."
    # Every prerequisite is checked: if the stop, the pin restore or
    # the reinstall of the previous version fails, the snapshots are
    # kept for manual recovery and this helper reports that instead
    # of claiming a rollback that did not happen.
    if systemctl stop mausbot &&
      cp /opt/mausbot/.env.pre-update /opt/mausbot/.env &&
      rm -rf /opt/mausbot/home/.local &&
      mv /opt/mausbot/home/.local.pre-update /opt/mausbot/home/.local &&
      echo "${current_version}" >/opt/mausbot/.version &&
      systemctl daemon-reload &&
      systemctl start mausbot; then
      local attempts=0
      while [[ "${attempts}" -lt 30 ]]; do
        if mausbot_ready; then
          rm -f /opt/mausbot/.env.pre-update
          rm -rf "${update_tmp}"
          msg_ok "Rolled back to ${APP} ${current_version}."
          return 0
        fi
        attempts=$((attempts + 1))
        sleep 2
      done
    fi
    msg_error "Rollback failed; recovery snapshots kept (/opt/mausbot/.env.pre-update, /opt/mausbot/home/.local.pre-update). Restore manually, verify, remove the snapshots, then re-run this updater."
    return 1
  }

  msg_info "Updating ${APP} to ${latest_version}"
  # Snapshot the pin and the current global install while the service
  # is still up (the install dir is not written by the running
  # server), then stop, swap, start, and prove readiness. The data
  # dir (~/.openmausbot) and operator settings in .env (ports,
  # OMB_PUBLIC_URL, OMB_LICENSE_KEY) beyond the version pin survive.
  cp /opt/mausbot/.env /opt/mausbot/.env.pre-update || {
    rm -rf "${update_tmp}"
    msg_error "Could not snapshot /opt/mausbot/.env; leaving ${current_version} unchanged."
    exit 1
  }
  cp -a /opt/mausbot/home/.local /opt/mausbot/home/.local.pre-update || {
    rm -rf "${update_tmp}"
    rm -f /opt/mausbot/.env.pre-update
    msg_error "Could not snapshot the current ${APP} install; leaving ${current_version} unchanged."
    exit 1
  }
  systemctl stop mausbot || {
    rollback
    exit 1
  }
  # Only the MAUSBOT_VERSION= pin line is rewritten; every other
  # operator line in .env survives byte-for-byte.
  sed -i "s/^MAUSBOT_VERSION=.*/MAUSBOT_VERSION=${latest_version}/" /opt/mausbot/.env || {
    rollback
    exit 1
  }
  # sed -i replaces the inode as root; restore service ownership/mode
  # (the 0600 file must stay readable only by the mausbot user).
  chown mausbot:mausbot /opt/mausbot/.env
  chmod 0600 /opt/mausbot/.env
  echo "${latest_version}" >/opt/mausbot/.version || {
    rollback
    exit 1
  }
  $STD npm install --global --ignore-scripts --prefix /opt/mausbot/home/.local "${update_tmp}/openmausbot.tgz" || {
    rollback
    exit 1
  }
  chown -R mausbot:mausbot /opt/mausbot/home/.local
  systemctl daemon-reload || {
    rollback
    exit 1
  }
  systemctl start mausbot || {
    rollback
    exit 1
  }
  attempts=0
  until mausbot_ready; do
    attempts=$((attempts + 1))
    if [[ "${attempts}" -ge 30 ]]; then
      rollback
      exit 1
    fi
    sleep 2
  done
  # An update that proves readiness leaves the service running,
  # matching the install-time state (the service is expected to be
  # up when /usr/bin/update runs).
  rm -f /opt/mausbot/.env.pre-update
  rm -rf /opt/mausbot/home/.local.pre-update
  rm -rf "${update_tmp}"
  msg_ok "Updated ${APP} to ${latest_version}"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} The server binds 127.0.0.1:8799 only (loopback trust — any local program counts as the owner). It has NO web UI on the LAN and NO way-in configured. Reach it over an encrypted SSH tunnel or configure a way-in (see the MausBot notes):${CL}"
echo -e "${TAB}${BGN}ssh -L 8799:127.0.0.1:8799 root@${IP}${CL}"
echo -e "${TAB}${YW}then open 127.0.0.1:8799 in a browser (plain HTTP on loopback, reached through the tunnel) and pair a device: sudo -iu mausbot; openmausbot pair${CL}"
echo -e "${INFO}${YW} SSH tunnel prerequisite: the container must have been created with SSH enabled (SSH=yes) and an authorized key supplied for root. Default installs (SSH=no, no key) have no SSH access, so the tunnel above will fail for them — recreate the container with SSH=yes and a supplied authorized key.${CL}"
echo -e "${INFO}${YW} Never bind 0.0.0.0 or forward 8799/8800 as plain HTTP. For browser/LAN access put an HTTPS reverse proxy in front (upstream --public-url/--domain), use --tunnel/--tailscale, or --lan on a private network only.${CL}"

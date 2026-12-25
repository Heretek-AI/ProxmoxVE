#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/anonaddy/docker

APP="addy.io"
var_tags="${var_tags:-mail;smtp;forwarder;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl.
# The addy container also binds the privileged SMTP port 25 inside
# this container's own network namespace — an LXC owns its namespace,
# so no Proxmox host port forwarding or host networking is involved.
# The installer stops/disables/masks any host MTA (the Debian base
# template's Postfix listens on loopback :25) before the first
# `docker compose up`: a wildcard Docker bind on :25 fails with
# "address already in use" while a host listener holds the port, and
# the addy-io systemd unit then fails. The addy image's own Postfix
# (inside the container) is the only SMTP listener this LXC needs.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# All default empty on purpose: the install script falls back to the
# container IP, a placeholder mail domain and the pinned addy.io
# release, and an empty var_addy_io_version inside the container means
# "latest" to update_script — a pinned default here would be
# re-exported every time /usr/bin/update re-sources this script and
# updates would never move past the pin.
export var_addy_io_domain="${var_addy_io_domain:-}"
export var_addy_io_hostname="${var_addy_io_hostname:-}"
export var_addy_io_version="${var_addy_io_version:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/addy-io-install.sh regardless of
# how variables() derives NSAPP/var_install from APP ("addy.io" as a
# slug would not).
NSAPP="addy-io"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/addy-io/docker-compose.yml || ! -f /opt/addy-io/.env ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local current_version current_digest latest_line latest_version latest_digest
  current_version="$(sed -n 's/^ADDY_VERSION=//p' /opt/addy-io/.env 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/addy-io/.env; refusing to update blind."
    exit 1
  }
  current_digest="$(sed -n 's/^ADDY_DIGEST=//p' /opt/addy-io/.env 2>/dev/null | head -n 1)"
  [[ "$current_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Cannot read the installed ${APP} image digest from /opt/addy-io/.env; refusing to update blind."
    exit 1
  }

  # Config sanity before anything else: a compose file or .env that
  # no longer renders is not one to update blind. The running stack
  # is left untouched when this fails.
  if ! $STD docker compose -p addy-io --project-directory /opt/addy-io -f /opt/addy-io/docker-compose.yml config -q; then
    msg_error "The ${APP} compose configuration in /opt/addy-io no longer renders (docker compose config failed); refusing to update. Fix /opt/addy-io/docker-compose.yml and /opt/addy-io/.env first."
    exit 1
  fi

  # Upstream publishes addy.io only as the anonaddy/anonaddy Docker
  # image (the s6 rootfs with Postfix, Rspamd, nginx and php-fpm), so
  # "latest" is the newest plain x.y.z tag on Docker Hub together
  # with the index digest published for that tag. Resolve both
  # BEFORE touching the running service; anything unparsable fails
  # closed and leaves the installed version running.
  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/anonaddy/anonaddy/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  latest_version="${latest_line%% *}"
  latest_digest="${latest_line#* }"
  [[ "$latest_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ "$latest_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
      msg_error "Could not resolve the latest ${APP} image tag/digest from Docker Hub; leaving ${current_version} unchanged."
      exit 1
    }

  if [[ "$latest_version" == "$current_version" ]]; then
    msg_ok "${APP} ${latest_version} already installed; nothing to do."
    exit 0
  fi

  # A manual pin to an older tag must never be silently "updated"
  # backwards; refuse to move below the installed version.
  if [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n 1)" != "$latest_version" ]]; then
    msg_error "Resolved latest ${APP} ${latest_version} is older than installed ${current_version}; refusing to downgrade."
    exit 1
  fi

  # Bounded readiness probe: poll the web interface on 8000 until it
  # answers before claiming any start (new image or restored pin)
  # succeeded — the systemd unit is oneshot around docker compose, so
  # is-active alone proves little. The first start after an image
  # change also runs the s6 init and database migrations, hence the
  # wide window; every probe carries its own timeouts.
  probe_addy_io_ready() {
    local probe_deadline
    probe_deadline=$(($(date +%s) + 300))
    while (($(date +%s) < probe_deadline)); do
      if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8000/ >/dev/null 2>&1; then
        return 0
      fi
      sleep 5
    done
    return 1
  }

  # Recovery helper, usable once the update below has begun: restores
  # the previous .env pin (only ADDY_VERSION/ADDY_DIGEST are rewritten
  # by an update, so restoring the backed-up file brings back the
  # exact previous configuration), then recreates the previous
  # deployment. Every start in the update path is guarded through
  # here: catch_errors sets errexit, so a bare systemctl start
  # failure would exit before any rollback ran and leave the new pin
  # recorded while the service stayed stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/addy-io/.env.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/addy-io/.env.pre-update is missing; restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/addy-io/.env.pre-update /opt/addy-io/.env 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/addy-io/.env.pre-update failed; restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose -p addy-io --project-directory /opt/addy-io -f /opt/addy-io/docker-compose.yml up -d; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/addy-io/.env.pre-update - recreate it manually (docker compose -p addy-io up -d in /opt/addy-io), then remove the backup."
      exit 1
    fi
    if ! systemctl start addy-io >/dev/null 2>&1; then
      msg_error "Restored pin but the ${current_version} service failed to restart; the pin backup is kept in /opt/addy-io/.env.pre-update - check journalctl -u addy-io, then remove the backup once running."
      exit 1
    fi
    # Consume the pin backup ONLY after the restored service answers
    # on 8000: if it never becomes ready, keep the backup (which
    # blocks the next update via the guard below) instead of deleting
    # the only copy of the previous pin.
    if ! probe_addy_io_ready; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready on port 8000; the pin backup is kept in /opt/addy-io/.env.pre-update - check journalctl -u addy-io -n 50, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/addy-io/.env.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did not
  # complete (failed restore kept it for manual recovery). Refuse to
  # start a new update BEFORE pulling, stopping the service or
  # backing up .env: overwriting it would destroy the retained
  # previous pin. The operator resolves recovery manually, verifies
  # the live pin, removes the backup, then re-runs this updater; the
  # service state is left untouched here.
  if [[ -f /opt/addy-io/.env.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery pin backup /opt/addy-io/.env.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the live pin in /opt/addy-io/.env, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Fetch the new image BEFORE stopping the service: while the
  # current version keeps serving, a failed pull (network, registry,
  # disk) aborts the update with the service untouched and no pin
  # written.
  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker pull "anonaddy/anonaddy:${latest_version}@${latest_digest}"; then
    msg_error "Pulling ${APP} ${latest_version} failed before the update began; ${current_version} is still running unchanged."
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Stopping ${APP} Service"
  systemctl stop addy-io
  msg_ok "Stopped ${APP} Service"

  cp /opt/addy-io/.env /opt/addy-io/.env.pre-update || {
    msg_error "Failed to back up /opt/addy-io/.env; restarting the service unchanged."
    rm -f /opt/addy-io/.env.pre-update
    systemctl start addy-io || true
    exit 1
  }

  # Rewrite only the two pin lines; the generated secrets and every
  # operator setting in .env (domain, hostname, APP_KEY, ...) survive
  # the update untouched.
  sed -i "s/^ADDY_VERSION=.*/ADDY_VERSION=${latest_version}/" /opt/addy-io/.env
  sed -i "s/^ADDY_DIGEST=.*/ADDY_DIGEST=${latest_digest}/" /opt/addy-io/.env

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead of
  # exiting through catch_errors (errexit) with the new pin recorded
  # and the service stopped.
  systemctl start addy-io || rollback

  if ! probe_addy_io_ready; then
    msg_error "${APP} ${latest_version} did not become ready on port 8000 (check: journalctl -u addy-io -n 50)."
    rollback
  fi
  rm -f /opt/addy-io/.env.pre-update
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access the web interface using the following URL:${CL}"
addy_url_host="${var_addy_io_hostname:-${IP}}"
if [[ "${addy_url_host}" == *:* && "${addy_url_host}" != \[*\] ]]; then
  addy_url_host="[${addy_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}${addy_url_host}:8000${CL}"
echo -e "${INFO}${YW} Create the first user inside the container (interactive):${CL}"
echo -e "${TAB}docker compose -p addy-io --project-directory /opt/addy-io exec addy anonaddy anonaddy:create-user \"<username>\" \"<email>\"${CL}"

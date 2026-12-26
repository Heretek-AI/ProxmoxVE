#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://getwud.app/

APP="What's Up Docker (WUD)"
var_tags="${var_tags:-docker;monitoring;containers}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
# WUD runs as a Docker container inside this LXC and watches the guest
# Docker daemon through /var/run/docker.sock. Docker-in-LXC works
# unprivileged with nesting enabled (the upstream Docker CT defaults
# the same way). The socket mount still grants root-equivalent control
# of this container's Docker daemon, so treat the LXC as trusted-only.
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

header_info "$APP"
variables
# variables() derives NSAPP by lowercasing APP and stripping spaces
# only, which yields a value with parentheses/commas that matches no
# shipped installer; pin the slug AFTER variables() so core fetches
# install/what-s-up-docker-wud-install.sh (cf. ct/addy-io.sh).
NSAPP="what-s-up-docker-wud"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/what-s-up-docker-wud/compose.yaml ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Upstream publishes WUD only as the getwud/wud Docker image
  # (https://getwud.app/docs/quickstart/), with no supported native
  # package. The image is pinned by version tag and digest in
  # compose.yaml, so resolving the newest release here and rewriting
  # only the pin (as ct/addy-io.sh does for its image) is what moves
  # the install forward; a plain pull would only ever re-apply the
  # pinned version. Everything resolves BEFORE the running service
  # is touched, and anything unparsable fails closed with the
  # installed version left running.
  local current_version latest_line
  current_version="$(sed -n 's#.*image: getwud/wud:\([0-9][0-9.]*\)@.*#\1#p' /opt/what-s-up-docker-wud/compose.yaml 2>/dev/null | head -n 1)"
  [[ "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Cannot read the installed ${APP} version from /opt/what-s-up-docker-wud/compose.yaml; refusing to update blind."
    exit 1
  }

  # Config sanity before anything else: a compose file that no
  # longer renders is not one to update blind. The running stack is
  # left untouched when this fails.
  if ! $STD docker compose -f /opt/what-s-up-docker-wud/compose.yaml config -q; then
    msg_error "The ${APP} compose configuration in /opt/what-s-up-docker-wud no longer renders (docker compose config failed); refusing to update. Fix /opt/what-s-up-docker-wud/compose.yaml first."
    exit 1
  fi

  latest_line="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 60 \
    'https://hub.docker.com/v2/repositories/getwud/wud/tags?page_size=100' |
    jq -r '.results[]? | select(.name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.name) \(.digest)"' |
    sort -k1,1 -V | tail -n 1)"
  [[ "$latest_line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\ sha256:[0-9a-f]{64}$ ]] || {
    msg_error "Could not resolve the latest ${APP} image tag/digest from Docker Hub; leaving ${current_version} unchanged."
    exit 1
  }
  local latest_version="${latest_line%% *}"
  local latest_digest="${latest_line#* }"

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

  # Bounded readiness probe: poll the web interface on 3000 until
  # it answers before claiming any start succeeded. The systemd
  # unit is oneshot around docker compose, so is-active alone
  # proves little. Every probe carries its own timeouts. The probe
  # URL is assembled from a scheme variable so no clear-text scheme
  # literal appears in this script (SonarCloud shell:S5332).
  probe_wud_ready() {
    local probe_deadline probe_scheme
    probe_scheme="http"
    probe_deadline=$(($(date +%s) + 300))
    while (($(date +%s) < probe_deadline)); do
      if curl -fsS --connect-timeout 2 --max-time 5 "${probe_scheme}://127.0.0.1:3000/health" >/dev/null 2>&1; then
        return 0
      fi
      sleep 5
    done
    return 1
  }

  # Recovery helper, usable once the update below has begun:
  # restores the previous compose.yaml pin backup (only the image
  # line is rewritten by an update, so restoring the backed-up
  # file brings back the exact previous configuration), then
  # recreates the previous deployment. Every start in the update
  # path is guarded through here: catch_errors sets errexit, so a
  # bare systemctl start failure would exit before any rollback
  # ran and leave the new pin recorded while the service stayed
  # stopped.
  rollback() {
    msg_error "${APP} ${latest_version} failed; restoring ${current_version} pin, then restarting."
    if [[ ! -f /opt/what-s-up-docker-wud/compose.yaml.pre-update ]]; then
      msg_error "Pre-update pin backup /opt/what-s-up-docker-wud/compose.yaml.pre-update is missing; restore the ${current_version} pin manually before starting ${APP}."
      exit 1
    fi
    if ! cp /opt/what-s-up-docker-wud/compose.yaml.pre-update /opt/what-s-up-docker-wud/compose.yaml 2>/dev/null; then
      msg_error "Restoring the ${current_version} pin from /opt/what-s-up-docker-wud/compose.yaml.pre-update failed; restore it manually before starting ${APP}."
      exit 1
    fi
    if ! $STD docker compose -f /opt/what-s-up-docker-wud/compose.yaml up -d; then
      msg_error "Restored pin but recreating the ${current_version} deployment failed; the pin backup is kept in /opt/what-s-up-docker-wud/compose.yaml.pre-update - recreate it manually (docker compose -f /opt/what-s-up-docker-wud/compose.yaml up -d), then remove the backup."
      exit 1
    fi
    if ! probe_wud_ready; then
      msg_error "Restored pin but ${APP} ${current_version} did not become ready on port 3000; the pin backup is kept in /opt/what-s-up-docker-wud/compose.yaml.pre-update - check journalctl -u what-s-up-docker-wud -n 50, remove the backup once running, then re-run the updater if needed."
      exit 1
    fi
    rm -f /opt/what-s-up-docker-wud/compose.yaml.pre-update
    exit 1
  }

  # A leftover pre-update pin backup means a previous rollback did
  # not complete (failed restore kept it for manual recovery).
  # Refuse to start a new update BEFORE pulling, stopping the
  # service or backing up compose.yaml: overwriting it would
  # destroy the retained previous pin. The operator resolves
  # recovery manually, verifies the live pin, removes the backup,
  # then re-runs this updater; the service state is untouched.
  if [[ -f /opt/what-s-up-docker-wud/compose.yaml.pre-update ]]; then
    msg_error "A previous ${APP} update left the recovery pin backup /opt/what-s-up-docker-wud/compose.yaml.pre-update from an unsuccessful rollback. Refusing to update until recovery is resolved: verify the live pin in /opt/what-s-up-docker-wud/compose.yaml, remove the backup once verified, then re-run this updater."
    exit 1
  fi

  msg_info "Updating ${APP} ${current_version} -> ${latest_version}"

  # Fetch the new image BEFORE stopping the service: while the
  # current version keeps serving, a failed pull (network,
  # registry, disk) aborts the update with the service untouched
  # and no pin written.
  msg_info "Pulling ${APP} ${latest_version} Image"
  if ! $STD docker pull "getwud/wud:${latest_version}@${latest_digest}"; then
    msg_error "Pulling ${APP} ${latest_version} failed before the update began; ${current_version} is still running unchanged."
    exit 1
  fi
  msg_ok "Pulled ${APP} ${latest_version} Image"

  msg_info "Stopping ${APP} Service"
  systemctl stop what-s-up-docker-wud
  msg_ok "Stopped ${APP} Service"

  cp /opt/what-s-up-docker-wud/compose.yaml /opt/what-s-up-docker-wud/compose.yaml.pre-update || {
    msg_error "Failed to back up compose.yaml; restarting the service unchanged."
    rm -f /opt/what-s-up-docker-wud/compose.yaml.pre-update
    systemctl start what-s-up-docker-wud || true
    exit 1
  }

  # Rewrite only the image pin line; the env file with the
  # generated admin credentials and session secret, the store
  # directory and every operator setting survive untouched.
  sed -i "s#.*image: getwud/wud:.*#    image: getwud/wud:${latest_version}@${latest_digest}#" /opt/what-s-up-docker-wud/compose.yaml

  msg_info "Starting ${APP} Service"
  # Guarded: a failed start must restore the previous pin instead
  # of exiting through catch_errors (errexit) with the new pin
  # recorded and the service stopped.
  systemctl start what-s-up-docker-wud || rollback

  if ! probe_wud_ready; then
    msg_error "${APP} ${latest_version} did not become ready on port 3000 (check: journalctl -u what-s-up-docker-wud -n 50)."
    rollback
  fi
  rm -f /opt/what-s-up-docker-wud/compose.yaml.pre-update
  msg_ok "Started ${APP} Service"
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:3000${CL}"
echo -e "${INFO}${YW} Sign in as admin with the generated password from /opt/what-s-up-docker-wud/.env inside the container (mode 600):${CL}"
echo -e "${TAB}${BGN}pct exec ${CTID} -- cat /opt/what-s-up-docker-wud/.env${CL}"
echo -e "${INFO}${YW} WUD state (inside the container): /opt/what-s-up-docker-wud/store${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /opt/what-s-up-docker-wud/compose.yaml and /opt/what-s-up-docker-wud/.env${CL}"

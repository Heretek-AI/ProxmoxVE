#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/arabcoders/ytptube

APP="YTPTube"
var_tags="${var_tags:-media;downloads;youtube}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-20}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/ytptube/app/YTPTube ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  case "$(uname -m)" in
  x86_64) YTPTUBE_ARCH="amd64" ;;
  aarch64) YTPTUBE_ARCH="arm64" ;;
  *)
    msg_error "Unsupported architecture: $(uname -m)"
    exit 1
    ;;
  esac

  msg_info "Checking for a new ${APP} release"
  RELEASE_JSON="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
    https://api.github.com/repos/arabcoders/ytptube/releases/latest)" || {
      msg_error "Could not read the latest YTPTube release"
      exit 1
    }
  RELEASE="$(printf '%s' "$RELEASE_JSON" | jq -r '.tag_name')"
  YTPTUBE_ASSET="ytptube-Linux-${YTPTUBE_ARCH}-${RELEASE}.zip"
  EXPECTED_SHA256="$(printf '%s' "$RELEASE_JSON" |
    jq -r --arg asset "$YTPTUBE_ASSET" \
      '.assets[] | select(.name == $asset) | .digest' |
    sed 's/^sha256://')"
  [[ "$RELEASE" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    msg_error "Unexpected YTPTube release tag: ${RELEASE}"
    exit 1
  }
  [[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]] || {
    msg_error "No usable SHA256 digest for ${YTPTUBE_ASSET} in the release metadata"
    exit 1
  }
  CURRENT_RELEASE="$(cat /opt/ytptube/.installed-version 2>/dev/null || true)"
  if [[ "$CURRENT_RELEASE" == "$RELEASE" ]]; then
    msg_ok "YTPTube ${RELEASE} is already installed"
    exit 0
  fi
  msg_ok "YTPTube ${RELEASE} is available (installed: ${CURRENT_RELEASE:-unknown})"

  # Allocate the temporary directory BEFORE stopping the service: if
  # mktemp fails (e.g. /tmp full) the running service must be left alone.
  YTPTUBE_TMP="$(mktemp -d)" || {
    msg_error "Could not create a temporary directory for the update"
    exit 1
  }

  # fail_update restarts the previous version. Once the app swap has
  # happened (SWAPPED=1) it also puts the previous app back; the version
  # marker is only advanced after the new version starts successfully,
  # so the previous marker is still intact at that point (it is restored
  # explicitly in case the commit write itself failed part-way).
  SWAPPED=0
  fail_update() {
    msg_error "YTPTube update failed; restarting the previous version"
    rm -rf "$YTPTUBE_TMP"
    if [[ "$SWAPPED" == "1" && -d /opt/ytptube/app.previous ]]; then
      systemctl stop ytptube 2>/dev/null || true
      rm -rf /opt/ytptube/app
      mv /opt/ytptube/app.previous /opt/ytptube/app || true
      rm -f /opt/ytptube/.installed-version
      if [[ -n "$CURRENT_RELEASE" ]]; then
        printf '%s\n' "$CURRENT_RELEASE" >/opt/ytptube/.installed-version
        chown root:root /opt/ytptube/.installed-version 2>/dev/null || true
        chmod 0644 /opt/ytptube/.installed-version 2>/dev/null || true
      fi
    fi
    systemctl start ytptube 2>/dev/null || true
    exit 1
  }

  msg_info "Stopping Service"
  systemctl stop ytptube
  msg_ok "Stopped Service"

  msg_info "Downloading YTPTube ${RELEASE}"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 600 \
    "https://github.com/arabcoders/ytptube/releases/download/${RELEASE}/${YTPTUBE_ASSET}" \
    -o "$YTPTUBE_TMP/${YTPTUBE_ASSET}" || fail_update
  printf '%s  %s\n' "$EXPECTED_SHA256" "$YTPTUBE_TMP/${YTPTUBE_ASSET}" |
    sha256sum -c --quiet - || fail_update
  msg_ok "Downloaded YTPTube ${RELEASE}"

  msg_info "Updating YTPTube"
  unzip -q -o "$YTPTUBE_TMP/${YTPTUBE_ASSET}" -d "$YTPTUBE_TMP/extract" || fail_update
  YTPTUBE_STAGED="$YTPTUBE_TMP/extract/dist/YTPTube-${RELEASE}"
  [[ -x "$YTPTUBE_STAGED/YTPTube" ]] || fail_update
  # Guarded like every other post-stop staging step: an unguarded
  # failure (e.g. /tmp inodes exhausted by the extraction above) would
  # exit through the error trap and leave the service stopped, with
  # the rollback path never running.
  mkdir -p "$YTPTUBE_TMP/app" || fail_update
  cp -a "$YTPTUBE_STAGED/." "$YTPTUBE_TMP/app/" || fail_update
  mkdir -p /opt/ytptube/cache /opt/ytptube/config /opt/ytptube/downloads/files /opt/ytptube/downloads/tmp || fail_update
  chown -R ytptube:ytptube /opt/ytptube/config /opt/ytptube/downloads /opt/ytptube/cache || fail_update
  # Keep /opt/ytptube root-owned (also repairs installs created with the
  # old service-owned directory): the service user must not be able to
  # replace root-managed files such as .installed-version with symlinks.
  chown root:root /opt/ytptube || fail_update
  chmod 0755 /opt/ytptube || fail_update
  rm -rf /opt/ytptube/app.previous
  mv /opt/ytptube/app /opt/ytptube/app.previous || fail_update
  SWAPPED=1
  mv "$YTPTUBE_TMP/app" /opt/ytptube/app || fail_update
  chown -R root:root /opt/ytptube/app || fail_update
  chmod 0755 /opt/ytptube/app/YTPTube || fail_update
  msg_ok "Updated YTPTube"

  msg_info "Starting Service"
  systemctl daemon-reload || fail_update
  systemctl start ytptube || fail_update
  # Type=simple only proves the process started, not that application
  # initialization finished. Probe the application's own health
  # endpoint (bounded) and require a real response before committing:
  # advancing the version marker and deleting app.previous on the
  # first is-active result would strand a candidate that fails during
  # initialization, with no way back. A failed probe rolls back via
  # fail_update. /api/ping is upstream's public readiness route (it
  # awaits the download queue, and is what upstream's container
  # healthcheck curls with -f); the bare "/" route sits behind auth
  # (YTP_DISABLE_AUTH=false in the unit) and must not be the probe.
  START_OK=0
  for _ in $(seq 1 30); do
    if ! systemctl is-active --quiet ytptube; then
      START_OK=0
      break
    fi
    if curl -fsS --max-time 3 -o /dev/null "http://127.0.0.1:8082/api/ping"; then
      START_OK=1
      break
    fi
    sleep 1
  done
  [[ "$START_OK" == "1" ]] || fail_update
  msg_ok "Started Service"

  # Commit point: the new version is running, so advance the marker and
  # drop the backup. rm -f first so the marker is recreated as a regular
  # file and never written through a pre-existing symlink. If this write
  # fails, fail_update rolls back to the previous app and marker.
  rm -f /opt/ytptube/.installed-version || fail_update
  printf '%s\n' "$RELEASE" >/opt/ytptube/.installed-version || fail_update
  chown root:root /opt/ytptube/.installed-version || fail_update
  chmod 0644 /opt/ytptube/.installed-version || fail_update
  rm -rf "$YTPTUBE_TMP" /opt/ytptube/app.previous
  SWAPPED=0
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8082${CL}"
echo -e "${INFO}${YW} Create the first local account in the web interface.${CL}"

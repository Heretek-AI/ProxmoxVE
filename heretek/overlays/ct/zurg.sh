#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://zurg.debridmediamanager.com/

APP="Zurg"
var_tags="${var_tags:-debrid;webdav;rclone;media}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Single literal for the upstream release API base (avoids repeating it).
ZURG_API_BASE="https://api.github.com/repos/debridmediamanager/zurg-public/releases"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/zurg/zurg ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "zurg" "debridmediamanager/zurg-public" "${ZURG_VERSION:-}"; then
    # Resolve the upstream release (latest by default; override with
    # ZURG_VERSION) and verify the asset SHA256 from the release's own
    # digest metadata before replacing anything.
    ZURG_VERSION="${ZURG_VERSION:-}"
    ZURG_RELEASE_JSON=""
    if [[ -z "$ZURG_VERSION" ]]; then
      ZURG_API="${ZURG_API_BASE}/latest"
    else
      ZURG_API="${ZURG_API_BASE}/tags/${ZURG_VERSION}"
    fi
    ZURG_RELEASE_JSON="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "$ZURG_API")" || {
      msg_error "Failed to query the Zurg release from the GitHub API"
      exit 1
    }
    if [[ -z "$ZURG_VERSION" ]]; then
      ZURG_VERSION="$(printf '%s' "$ZURG_RELEASE_JSON" | jq -r '.tag_name // empty')"
    fi
    [[ "$ZURG_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      msg_error "Could not resolve a valid Zurg version (got: '${ZURG_VERSION}')"
      exit 1
    }

    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) ZURG_ARCHTAG="linux-amd64" ;;
    arm64 | aarch64) ZURG_ARCHTAG="linux-arm64" ;;
    *)
      msg_error "Unsupported architecture for Zurg: $(uname -m)"
      exit 1
      ;;
    esac

    ZURG_ASSET="zurg-${ZURG_VERSION}-${ZURG_ARCHTAG}.zip"
    ZURG_REPO="https://github.com/debridmediamanager/zurg-public/releases/download/${ZURG_VERSION}"
    ZURG_DIGEST="$(printf '%s' "$ZURG_RELEASE_JSON" | jq -r --arg name "$ZURG_ASSET" \
      '.assets[] | select(.name == $name) | (.digest // empty | sub("^sha256:"; ""))')"
    [[ "$ZURG_DIGEST" =~ ^[0-9a-f]{64}$ ]] || {
      msg_error "No SHA256 digest published for ${ZURG_ASSET}; refusing to update unverified"
      exit 1
    }

    msg_info "Downloading and Verifying Zurg ${ZURG_VERSION}"
    ZURG_TMP="$(mktemp -d)"
    # Preserve core's EXIT handler: catch_errors installed `trap on_exit EXIT`,
    # and a bare trap would replace it (losing completion reporting and, on
    # update, cleanup_lxc/update_motd_ip). Capture the exit status, clean up,
    # restore the status, then delegate to on_exit (which itself exits with $?).
    cleanup_zurg_tmp() {
      local rc=$?
      rm -rf "${ZURG_TMP}"
      # `(exit "$rc")` as a bare command fails under core's set -Ee for a
      # nonzero rc: the ERR handler/errexit would terminate cleanup before
      # on_exit runs (verified probe: rc=7 skipped on_exit). As the left
      # side of || it is exempt from errexit, and on_exit — which reads $?
      # on entry — still sees rc. For rc=0 the subshell succeeds, the ||
      # short-circuits, and the bare on_exit below runs with $?=0.
      (exit "$rc") || on_exit
      on_exit
    }
    trap cleanup_zurg_tmp EXIT
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${ZURG_REPO}/${ZURG_ASSET}" -o "${ZURG_TMP}/${ZURG_ASSET}"
    printf '%s  %s\n' "$ZURG_DIGEST" "${ZURG_TMP}/${ZURG_ASSET}" >"${ZURG_TMP}/expected.sha256"
    sha256sum -c "${ZURG_TMP}/expected.sha256" >/dev/null || {
      msg_error "SHA256 verification failed for ${ZURG_ASSET}; refusing to update"
      exit 1
    }
    unzip -qo "${ZURG_TMP}/${ZURG_ASSET}" -d "${ZURG_TMP}/extracted"
    [[ -f "${ZURG_TMP}/extracted/zurg" ]] || {
      msg_error "Unexpected Zurg archive layout: no zurg binary at archive root"
      exit 1
    }
    msg_ok "Verified Zurg package checksum"

    # Stage the replacement next to the installed binary BEFORE stopping
    # the service: this copy can fail (e.g. disk full), and a failure here
    # must leave the running service untouched. Only the rename below
    # needs the service stopped, and a rename within one directory does
    # not copy data. Only the binary is replaced; /opt/zurg/config.yml
    # (which holds the operator's Real-Debrid token) is never touched.
    install -m 0755 "${ZURG_TMP}/extracted/zurg" /opt/zurg/zurg.new

    msg_info "Stopping Service"
    systemctl stop zurg
    msg_ok "Stopped Service"

    mv /opt/zurg/zurg.new /opt/zurg/zurg
    msg_ok "Updated Zurg"

    msg_info "Starting Service"
    systemctl start zurg
    msg_ok "Started Service"
    # Record the deployed release only after the replacement succeeded;
    # check_for_gh_release compares against $HOME/.zurg, so without this
    # marker every update would re-download and restart the same release.
    printf '%s\n' "${ZURG_VERSION#v}" >"$HOME/.zurg"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} WebDAV endpoint and dashboard (loopback bind by default; see config.yml host):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:9999/config/${CL}"
echo -e "${INFO}${YW} Set your Real-Debrid token in /opt/zurg/config.yml (username/password there gate the dashboard, WebDAV and API), then restart:${CL}"
echo -e "${TAB}${BGN}systemctl restart zurg${CL}"

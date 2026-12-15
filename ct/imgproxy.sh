#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://imgproxy.net

APP="imgproxy"
var_tags="${var_tags:-image;proxy;media}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_arm64="${var_arm64:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/imgproxy/bin/imgproxy ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  # Serialize the whole update transaction (deploy, restart, health
  # check, rollback, backup removal) on a per-container lock held on
  # FD 9 until this script exits. Without it, two overlapping updates
  # can replace each other's rollback bundle while one is still health
  # checking. The deploy helper is told via IMGPROXY_UPDATE_LOCKED that
  # the caller already holds the lock.
  if ! mkdir -p /run/lock ||
    ! exec 9>/run/lock/imgproxy-update.lock; then
    msg_error "Could not open the ${APP} update lock; aborting this update."
    exit 1
  fi
  if ! flock -n 9; then
    msg_error "Another imgproxy update is already running; aborting this one."
    exit 1
  fi
  export IMGPROXY_UPDATE_LOCKED=1

  # Restore the bundle kept at /opt/imgproxy.previous by the deploy
  # helper and restart from it. Used for both restart and health-check
  # failures so a failed restart never leaves the unverified bundle in
  # place with the service stopped.
  imgproxy_rollback_previous() {
    if [[ -d /opt/imgproxy.previous ]]; then
      rm -rf /opt/imgproxy.failed
      if mv /opt/imgproxy /opt/imgproxy.failed && mv /opt/imgproxy.previous /opt/imgproxy; then
        rm -rf /opt/imgproxy.failed
        ln -sfn /opt/imgproxy/bin/imgproxy /usr/local/bin/imgproxy
        if systemctl restart imgproxy; then
          msg_ok "Rolled back to the previous imgproxy installation"
        else
          msg_error "Rollback restart failed. Check: journalctl -u imgproxy"
        fi
      else
        msg_error "Rollback failed; the previous installation is kept at /opt/imgproxy.previous"
      fi
    else
      msg_error "No previous installation to roll back to."
    fi
  }

  # True when the configured bind port is being listened on by
  # imgproxy.service's own main process, so a foreign listener that
  # happens to answer /health cannot satisfy the readiness probe.
  imgproxy_service_owns_bind() {
    local bind="$1" port="" port_hex="" main_pid="" inode="" fd="" target="" proto=""
    port="${bind##*:}"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    printf -v port_hex '%04X' "$port"
    main_pid="$(systemctl show -p MainPID --value imgproxy 2>/dev/null || true)"
    [[ "$main_pid" =~ ^[0-9]+$ && "$main_pid" != "0" ]] || return 1
    [[ -d "/proc/$main_pid/fd" ]] || return 1
    for proto in tcp tcp6; do
      [[ -r "/proc/net/$proto" ]] || continue
      while IFS= read -r inode; do
        [[ -n "$inode" ]] || continue
        for fd in "/proc/$main_pid/fd"/*; do
          target="$(readlink "$fd" 2>/dev/null || true)"
          if [[ "$target" == "socket:[$inode]" ]]; then
            return 0
          fi
        done
      done < <(awk -v p=":$port_hex" '$4 == "0A" && $2 ~ p "$" {print $10}' "/proc/net/$proto")
    done
    return 1
  }

  # imgproxy publishes no release archives: updates deploy the pinned
  # GHCR image (v4.0.27) through the same checksum-verified helper the
  # installer uses. The helper stages and verifies everything before
  # swapping, so a failed transfer or verification leaves the running
  # installation untouched, and it keeps the previous bundle at
  # /opt/imgproxy.previous for rollback below. Operator configuration
  # (/etc/imgproxy.rc) is never rewritten by an update.
  local IMGPROXY_VERSION="4.0.27"
  local IMGPROXY_MANIFEST_AMD64="sha256:8d71f0d4938bd8746361cedf0651376d5421686082336a167f4107da359be401"
  local IMGPROXY_MANIFEST_ARM64="sha256:24049d7b9b9726f2a8db9f17ac06c1acceb51a77676811b8ff4826c97347c117"
  local IMGPROXY_BINARY_LAYER_AMD64="sha256:e8b46956cfbc959a6af58822129b5ed794ea306bad5a9635efdf922cf1b087bc"
  local IMGPROXY_LIB_LAYER_AMD64="sha256:3e3a0a5c840a91df31b51541945e123d82a2a76fd84a1ed57a3bdc537777d473"
  local IMGPROXY_BINARY_LAYER_ARM64="sha256:23d2ce8ff12b84086a080009a59c32e298dd747ed525e1f78ea7e575be75650d"
  local IMGPROXY_LIB_LAYER_ARM64="sha256:88c78b296de7f6380e9d256f6ef40132abec1f1013191775bfafbda866ab2795"
  local IMGPROXY_NOTICE_LAYER_AMD64="sha256:c5e6fc89dfde8ddb291891529baaf71cf67bf00df3c52575fb079d2fbe212f4a"
  local IMGPROXY_NOTICE_LAYER_ARM64="sha256:dcd2d52bf784ece5ad5fc5cb23dd3d7a055b418c43060b0a11ae66981d072438"

  msg_info "Deploying imgproxy ${IMGPROXY_VERSION}"
  if ! $STD /usr/local/bin/imgproxy-deploy "$IMGPROXY_VERSION" \
    "$IMGPROXY_MANIFEST_AMD64" "$IMGPROXY_MANIFEST_ARM64" \
    "$IMGPROXY_BINARY_LAYER_AMD64" "$IMGPROXY_LIB_LAYER_AMD64" \
    "$IMGPROXY_BINARY_LAYER_ARM64" "$IMGPROXY_LIB_LAYER_ARM64" \
    "$IMGPROXY_NOTICE_LAYER_AMD64" "$IMGPROXY_NOTICE_LAYER_ARM64"; then
    msg_error "imgproxy ${IMGPROXY_VERSION} deploy failed; the running installation was left untouched. Check: journalctl -u imgproxy"
    exit 1
  fi
  msg_ok "Deployed imgproxy ${IMGPROXY_VERSION}"

  msg_info "Restarting imgproxy Service"
  if ! systemctl restart imgproxy; then
    msg_error "Failed to restart imgproxy ${IMGPROXY_VERSION}. Rolling back to the previous installation."
    imgproxy_rollback_previous
    exit 1
  fi
  msg_ok "Restarted imgproxy Service"

  # Readiness goes through the operator's own IMGPROXY_BIND when one is
  # configured in /etc/imgproxy.rc (the last plain export wins, matching
  # how the launch script sources the file); the documented default
  # :8080 is used otherwise. The probe is the upstream `imgproxy
  # health` subcommand, which honours IMGPROXY_BIND, inside a bounded
  # 30-second deadline with a bounded per-attempt timeout.
  local IMGPROXY_BIND_VALUE=":8080"
  if [[ -f /etc/imgproxy.rc ]]; then
    local _parsed_bind
    _parsed_bind="$(sed -n 's/^[[:space:]]*export[[:space:]]\+IMGPROXY_BIND=\([^[:space:]#]*\)[[:space:]]*\(#.*\)\?$/\1/p' /etc/imgproxy.rc | tail -n 1)"
    case "$_parsed_bind" in
    \"*\")
      _parsed_bind="${_parsed_bind#\"}"
      _parsed_bind="${_parsed_bind%\"}"
      ;;
    \'*\')
      _parsed_bind="${_parsed_bind#\'}"
      _parsed_bind="${_parsed_bind%\'}"
      ;;
    esac
    if [[ -n "$_parsed_bind" ]]; then
      IMGPROXY_BIND_VALUE="$_parsed_bind"
    fi
  fi

  msg_info "Waiting for imgproxy to become healthy"
  local IMGPROXY_HEALTHY=""
  local IMGPROXY_HEALTH_DEADLINE=$((SECONDS + 30))
  local IMGPROXY_TIME_LEFT IMGPROXY_CURL_MAX_TIME
  while ((SECONDS < IMGPROXY_HEALTH_DEADLINE)); do
    IMGPROXY_TIME_LEFT=$((IMGPROXY_HEALTH_DEADLINE - SECONDS))
    if ((IMGPROXY_TIME_LEFT <= 0)); then
      break
    fi
    IMGPROXY_CURL_MAX_TIME="${IMGPROXY_TIME_LEFT}"
    if ((IMGPROXY_CURL_MAX_TIME > 5)); then
      IMGPROXY_CURL_MAX_TIME=5
    fi
    if IMGPROXY_BIND="$IMGPROXY_BIND_VALUE" timeout --signal=TERM "${IMGPROXY_CURL_MAX_TIME}s" /opt/imgproxy/bin/imgproxy health >/dev/null 2>&1 &&
      imgproxy_service_owns_bind "$IMGPROXY_BIND_VALUE"; then
      IMGPROXY_HEALTHY="yes"
      break
    fi
    IMGPROXY_TIME_LEFT=$((IMGPROXY_HEALTH_DEADLINE - SECONDS))
    if ((IMGPROXY_TIME_LEFT > 1)); then
      IMGPROXY_TIME_LEFT=1
    fi
    if ((IMGPROXY_TIME_LEFT > 0)); then
      sleep "${IMGPROXY_TIME_LEFT}"
    fi
  done
  if [[ -z "$IMGPROXY_HEALTHY" ]]; then
    msg_error "imgproxy ${IMGPROXY_VERSION} did not become healthy within 30 seconds after restart. Rolling back to the previous installation."
    imgproxy_rollback_previous
    exit 1
  fi
  msg_ok "imgproxy is healthy"

  # The deploy kept the previous bundle only as a rollback copy; the
  # update is healthy now, so it can go.
  rm -rf /opt/imgproxy.previous

  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW} Health check: http://${IP}:8080/health${CL}"
echo -e "${INFO}${YW} Configuration (inside the container): /etc/imgproxy.rc${CL}"
echo -e "${INFO}${YW} No URL signing key is configured by default (IMGPROXY_KEY/IMGPROXY_SALT unset): anyone who can reach port 8080 can request processing of any source URL. Set IMGPROXY_KEY and IMGPROXY_SALT in /etc/imgproxy.rc, then restart imgproxy, before exposing this service beyond a trusted network.${CL}"
echo -e "${INFO}${YW} SSRF note: by default imgproxy may fetch private and link-local addresses (IMGPROXY_ALLOW_PRIVATE_SOURCE_ADDRESSES defaults to true). Set it to false in /etc/imgproxy.rc if this instance must never reach internal services.${CL}"

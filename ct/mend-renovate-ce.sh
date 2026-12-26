#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/mend/renovate-ce-ee

APP="Mend Renovate CE"
var_tags="${var_tags:-devops;automation;renovate}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-15}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Single empty-string value (Sonar shell:S1192): reuse instead of
# repeating the literal in the update path below.
EMPTY=""

header_info "$APP"
variables
# Guarantee the slug matches install/mend-renovate-ce-install.sh regardless
# of how variables() derives NSAPP/var_install from APP ("Mend Renovate CE"
# as a slug would not).
NSAPP="mend-renovate-ce"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  local app_dir="/opt/mend-renovate-ce"
  local compose_file="${app_dir}/docker-compose.yml"

  if [[ ! -f "${compose_file}" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  # Current pinned image tag, e.g. ghcr.io/mend/renovate-ce:16.1.0
  # Older installs pinned a digest (15.13.0@sha256:...); the sed below
  # still extracts the bare version before any separator.
  local current_tag="${EMPTY}"
  current_tag="$(sed -n 's|.*ghcr.io/mend/renovate-ce:\([0-9][0-9.]*\).*|\1|p' "${compose_file}" | head -n 1)"
  if [[ -z "${current_tag}" ]]; then
    msg_error "Cannot read the installed ${APP} image tag from ${compose_file}; refusing to update blind."
    exit 1
  fi

  # Was the server already listening before we touched anything? Without a
  # valid Mend license key + TOS acceptance the proprietary server may not
  # bind its port at all; that pre-existing state must not be misread as an
  # update failure (and must not trigger a pointless rollback).
  local was_listening=0
  if (exec 3<>"/dev/tcp/127.0.0.1/80") >/dev/null 2>&1; then
    was_listening=1
  fi

  # Newest stable 16.x.y tag published to GHCR (bare version tags only;
  # betas/latest are ignored). Resolution is best-effort: any failure falls
  # back to a plain pull + recreate of the pinned tag, never a blind exit.
  local latest_tag="${EMPTY}"
  if command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
    local token="${EMPTY}"
    token="$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 30 \
      "https://ghcr.io/token?service=ghcr.io&scope=repository:mend/renovate-ce:pull" 2>/dev/null |
      jq -r '.token // empty' 2>/dev/null || true)"
    if [[ -n "${token}" ]]; then
      latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 30 \
        -H "Authorization: Bearer ${token}" \
        "https://ghcr.io/v2/mend/renovate-ce/tags/list" 2>/dev/null |
        jq -r '.tags[]?' 2>/dev/null |
        grep -E '^16\.[0-9]+\.[0-9]+$' |
        sort -V | tail -n 1 || true)"
    fi
  fi

  deploy() {
    cd "${app_dir}" || return 1
    $STD docker compose pull || return 1
    $STD docker compose up -d || return 1
  }

  if [[ -n "${latest_tag}" ]] && [[ "$(printf '%s\n' "${current_tag}" "${latest_tag}" | sort -V | tail -n 1)" == "${latest_tag}" ]] && [[ "${latest_tag}" != "${current_tag}" ]]; then
    msg_info "Updating ${APP} from ${current_tag} to ${latest_tag}"
    cp "${compose_file}" "${compose_file}.pre-update" || exit 1
    # Replace the whole image line so a legacy digest pin
    # (15.13.0@sha256:...) is upgraded to a clean tag pin as well.
    sed -i "s|.*ghcr.io/mend/renovate-ce:[^[:space:]\"']*|    image: ghcr.io/mend/renovate-ce:${latest_tag}|" "${compose_file}" || {
      msg_error "Failed to re-pin the image tag in ${compose_file}; restoring and aborting."
      cp "${compose_file}.pre-update" "${compose_file}" 2>/dev/null || true
      exit 1
    }

    if ! deploy; then
      msg_error "${APP} ${latest_tag} deploy failed; restoring ${current_tag} pin."
      cp "${compose_file}.pre-update" "${compose_file}" 2>/dev/null || true
      deploy || msg_error "Rollback deploy of ${current_tag} also failed; check: cd ${app_dir} && docker compose up -d"
      exit 1
    fi

    # Bounded readiness check on the published port (80 -> container 8080).
    # Only roll back when the service was healthy before the update: with no
    # license key configured it may legitimately stay silent on both versions.
    local ready=0 attempt
    for attempt in $(seq 1 30); do
      if (exec 3<>"/dev/tcp/127.0.0.1/80") >/dev/null 2>&1; then
        ready=1
        break
      fi
      sleep 2
    done
    if [[ "${ready}" != "1" && "${was_listening}" == "1" ]]; then
      msg_error "${APP} ${latest_tag} did not come up on port 80; restoring ${current_tag} pin."
      cp "${compose_file}.pre-update" "${compose_file}" 2>/dev/null || true
      deploy || msg_error "Rollback deploy of ${current_tag} also failed; check: cd ${app_dir} && docker compose up -d"
      exit 1
    fi
    rm -f "${compose_file}.pre-update"
    msg_ok "Updated ${APP} to ${latest_tag}"
    if [[ "${ready}" != "1" ]]; then
      msg_warn "${APP} is not listening on port 80 yet (missing/invalid Mend license key or TOS not accepted?). Edit ${app_dir}/.env, then run: systemctl restart mend-renovate-ce"
    fi
  else
    # Already on the newest resolvable tag (or GHCR unreachable): refresh the
    # pinned image and recreate, which is idempotent and safe.
    msg_info "Refreshing ${APP} ${current_tag} (no newer stable tag resolved)"
    deploy || exit 1
    msg_ok "Refreshed ${APP} ${current_tag}"
    if [[ "${was_listening}" != "1" ]]; then
      msg_warn "${APP} is not listening on port 80 yet (missing/invalid Mend license key or TOS not accepted?). Edit ${app_dir}/.env, then run: systemctl restart mend-renovate-ce"
    fi
  fi
  msg_ok "Updated successfully!"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using the following URL:${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:80${CL}"
echo -e "${INFO}${YW} Configure the license key and TOS in: /opt/mend-renovate-ce/.env${CL}"

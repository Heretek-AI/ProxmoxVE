#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://koha-community.org/

APP="Koha"
var_tags="${var_tags:-library;ils;perl}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-30}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

# Only exported variables reach the install script through lxc-attach.
export var_koha_host="${var_koha_host:-}"
export var_koha_port="${var_koha_port:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/koha-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="koha"
var_install="${NSAPP}-install"
color
catch_errors

KOHA_ENV_FILE="/opt/koha/koha.env"
KOHA_VAR_DIR="/opt/koha/var/koha"
KOHA_APP_DIR="/opt/koha/app"
KOHA_VERSION_FILE="/opt/koha/version"
KOHA_DOWNLOAD_INDEX="https://download.koha-community.org/"
KOHA_HOST="127.0.0.1"
KOHA_PORT="18118"

koha_env_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$KOHA_ENV_FILE" 2>/dev/null | tail -n 1
}

koha_config_host() {
  local host=""
  if [[ -s "$KOHA_ENV_FILE" ]]; then
    host="$(koha_env_value KOHA_HOST)"
  fi
  case "$host" in
  '' | *[!A-Za-z0-9.:-]*) host="$KOHA_HOST" ;;
  *)
    if [[ ! "$host" =~ ^(0\.0\.0\.0|localhost|([0-9]{1,3}\.){3}[0-9]{1,3})$ ]]; then
      host="$KOHA_HOST"
    fi
    ;;
  esac
  printf '%s\n' "$host"
}

koha_config_port() {
  local port=""
  if [[ -s "$KOHA_ENV_FILE" ]]; then
    port="$(koha_env_value KOHA_PORT)"
  fi
  case "$port" in
  '' | *[!0-9]*) port="$KOHA_PORT" ;;
  *) ;;
  esac
  if ((port < 1 || port > 65535)); then
    port="$KOHA_PORT"
  fi
  printf '%s\n' "$port"
}

koha_probe_host() {
  local host="$1"
  case "$host" in
  0.0.0.0 | :: | 127.* | localhost)
    printf '%s\n' "127.0.0.1"
    ;;
  *)
    printf '%s\n' "$host"
    ;;
  esac
}

koha_health_once() {
  local probe_url="$1" code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time 5 "$probe_url" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

koha_wait_for_health() {
  local probe_host port timeout deadline probe_url
  probe_host="$(koha_probe_host "$(koha_config_host)")"
  port="$(koha_config_port)"
  case "$probe_host" in
  127.0.0.1)
    probe_url="http://127.0.0.1:${port}/opac/opac-main.pl"
    ;;
  *)
    probe_url="${probe_host}:${port}/opac/opac-main.pl"
    ;;
  esac
  timeout="${KOHA_PROBE_TIMEOUT:-180}"
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if koha_health_once "$probe_url"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

koha_resolve_latest_version() {
  local index_html latest_tar
  index_html="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "$KOHA_DOWNLOAD_INDEX")" || return 1
  latest_tar="$(grep -oE 'koha-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz' <<<"$index_html" | sort -V | tail -n 1)"
  [[ -n "$latest_tar" ]] || return 1
  latest_tar="${latest_tar#koha-}"
  printf '%s\n' "${latest_tar%.tar.gz}"
}

koha_stage_templates() {
  local src_dir="$1" tmpl_dir="$2"
  mkdir -p "$tmpl_dir"
  cp -a "${src_dir}/debian/templates/koha-conf-site.xml.in" "${tmpl_dir}/koha-conf.xml"
  cp -a "${src_dir}/debian/templates/log4perl-site.conf.in" "${tmpl_dir}/log4perl.conf"
  local f
  for f in \
    zebra-biblios-dom-site.cfg.in \
    zebra-authorities-dom-site.cfg.in \
    zebra.passwd.in \
    marc21-retrieval-info-auth-dom.xml \
    marc21-retrieval-info-bib-dom.xml \
    plack.psgi; do
    cp -a "${src_dir}/debian/templates/${f}" "${tmpl_dir}/${f}"
  done
}

koha_rollback_and_probe() {
  local backup_dir="${KOHA_APP_DIR}.bak"
  rm -rf "${KOHA_APP_DIR}.stage"
  if [[ -d "$backup_dir" ]]; then
    rm -rf "$KOHA_APP_DIR"
    mv "$backup_dir" "$KOHA_APP_DIR" || true
  fi
  systemctl restart koha || true
  if koha_wait_for_health; then
    msg_error "Rolled back to the previous ${APP} version (healthy again); the update itself failed"
  else
    msg_error "Rollback version also failed the /opac/opac-main.pl probe; check journalctl -u koha"
  fi
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /usr/local/bin/koha || ! -d "$KOHA_APP_DIR/koha-src/C4" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi
  if [[ ! -s "$KOHA_ENV_FILE" ]]; then
    msg_error "Koha env file ${KOHA_ENV_FILE} not found; reinstall ${APP}."
    exit 1
  fi

  local version current_version
  msg_info "Checking latest ${APP} release"
  if ! version="$(koha_resolve_latest_version)"; then
    msg_error "Failed to resolve latest ${APP} tarball version from ${KOHA_DOWNLOAD_INDEX}."
    exit 1
  fi
  current_version=""
  [[ -s "$KOHA_VERSION_FILE" ]] && current_version="$(tr -d '[:space:]' <"$KOHA_VERSION_FILE")"
  if [[ "$current_version" == "$version" ]]; then
    msg_ok "${APP} is already at version ${version}"
    exit 0
  fi

  local work_dir stage_dir archive tarball_url
  work_dir="$(mktemp -d)"
  archive="${work_dir}/koha.tar.gz"
  stage_dir="${KOHA_APP_DIR}.stage"
  tarball_url="${KOHA_DOWNLOAD_INDEX}koha-${version}.tar.gz"
  rm -rf "$stage_dir"

  msg_info "Downloading and staging ${APP} ${version}"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 -o "$archive" "$tarball_url"; then
    rm -rf "$work_dir"
    msg_error "Failed to download ${APP} ${version} tarball."
    exit 1
  fi
  mkdir -p "${stage_dir}/koha-src"
  if ! tar -xzf "$archive" -C "${stage_dir}/koha-src" --strip-components=1; then
    rm -rf "$work_dir" "$stage_dir"
    msg_error "Failed to extract ${APP} ${version} tarball."
    exit 1
  fi
  rm -rf "$work_dir"
  if [[ ! -d "${stage_dir}/koha-src/C4" || ! -f "${stage_dir}/koha-src/debian/templates/koha-conf-site.xml.in" ]]; then
    rm -rf "$stage_dir"
    msg_error "Extracted ${APP} ${version} tarball is incomplete."
    exit 1
  fi
  koha_stage_templates "${stage_dir}/koha-src" "${stage_dir}/templates"
  cp -a "${KOHA_APP_DIR}/koha-admin.pl" "${stage_dir}/koha-admin.pl"
  chmod 755 "${stage_dir}/koha-admin.pl"
  chmod -R a+rX "$stage_dir"
  msg_ok "Staged ${APP} ${version}"

  msg_info "Stopping ${APP} and swapping application tree"
  systemctl stop koha || true
  rm -rf "${KOHA_APP_DIR}.bak"
  mv "$KOHA_APP_DIR" "${KOHA_APP_DIR}.bak" || {
    rm -rf "$stage_dir"
    koha_rollback_and_probe
    exit 1
  }
  mv "$stage_dir" "$KOHA_APP_DIR" || {
    koha_rollback_and_probe
    exit 1
  }
  msg_ok "Swapped ${APP} application tree"

  msg_info "Refreshing Koha runtime configuration"
  if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /usr/local/bin/koha setup; then
    msg_error "Koha config refresh failed on ${version}; rolling back"
    koha_rollback_and_probe
    exit 1
  fi
  msg_ok "Refreshed Koha configuration"

  msg_info "Backing up and upgrading ${APP} database schema"
  if ! KOHA_VAR="$KOHA_VAR_DIR" KOHA_ENV_FILE="$KOHA_ENV_FILE" /usr/local/bin/koha upgrade-db; then
    msg_error "Koha database schema upgrade failed on ${version}; rolling back"
    koha_rollback_and_probe
    exit 1
  fi
  msg_ok "Upgraded Koha database schema"

  msg_info "Restarting Service"
  if ! systemctl restart koha; then
    msg_error "Failed to restart ${APP} on ${version}; rolling back"
    koha_rollback_and_probe
    exit 1
  fi
  msg_ok "Restarted Service"

  if koha_wait_for_health; then
    if [[ -x /usr/local/bin/koha ]]; then
      sed -i -E "s|^KOHA_VERSION=\"[^\"]*\"|KOHA_VERSION=\"${version}\"|" /usr/local/bin/koha
    fi
    printf '%s\n' "$version" >"$KOHA_VERSION_FILE"
    rm -rf "${KOHA_APP_DIR}.bak"
    msg_ok "Updated ${APP} to ${version}!"
    exit 0
  fi
  msg_error "${APP} did not pass the /opac/opac-main.pl probe on ${version}; rolling back"
  koha_rollback_and_probe
  exit 1
}

start
build_container
description

readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Koha staff and OPAC (plain HTTP on the container address through starman/plack; no TLS listener configured):%s\n%s%s%s%s:18118%s\n%s%s Service secrets and settings: /opt/koha/koha.env (mode 0600); operator copy with the generated admin password: /root/koha-credentials.txt (mode 0600, root only, never printed here); database credentials: /root/koha-db-credentials.txt.%s\n%s%s First staff login is the generated superlibrarian from /root/koha-credentials.txt (use /intranet/mainpage.pl; OPAC is /opac/opac-main.pl). Change that password immediately and protect the copy.%s\n%s%s The service binds loopback 127.0.0.1:18118 by default (KOHA_HOST/KOHA_PORT in the env file). Front the port with a TLS reverse proxy on your public hostname for LAN or public use; do not expose plain HTTP raw to the internet.%s\n%s%s Koha Perl modules (koha-perldeps), starman, MariaDB and idzebra-2.0 are installed; the Zebra search daemon, SIP, RabbitMQ workers and cronjobs are not supervised by this installer. Catalogue search needs a running Zebra (zebrasrv against /opt/koha/var/koha/etc/koha-conf.xml) or Elasticsearch configured in that file.%s\n%s%s Licence: Koha is GPL-3.0-or-later; review upstream terms before distribution.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${BGN}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}"
echo -e "${_cs_footer}"

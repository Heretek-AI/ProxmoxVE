#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck source=/dev/null
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/kortix-ai/CompanyOS

APP="Suna"
var_tags="${var_tags:-ai;agent;docker}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-16384}"
var_disk="${var_disk:-40}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
# Docker inside an unprivileged LXC needs nesting (overlay2) and keyctl;
# the generated Kortix + Supabase stacks publish ports from inside this
# container's own network namespace.
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"

# Only exported variables reach the install script through lxc-attach.
# All default empty on purpose: the install script resolves the pinned
# Kortix CLI release and the stable image channel itself, and an empty
# var_suna_cli_version inside the container keeps /usr/bin/update from
# re-pinning anything. var_suna_domain is the exception: upstream
# self-host is domain-first (Caddy ACME on 80/443, DNS A/AAAA for the
# domain and api.<domain>), so the installer refuses to run without it
# rather than silently producing a loopback-only evaluation stack.
export var_suna_domain="${var_suna_domain:-}"
export var_suna_email="${var_suna_email:-}"
export var_suna_cli_version="${var_suna_cli_version:-}"
export var_suna_channel="${var_suna_channel:-}"

header_info "$APP"
variables
# Guarantee the slug matches install/suna-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="suna"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  # The CLI renders the whole stack (kortix compose + Supabase compose,
  # Caddyfile, generated .env with its secrets) into this directory and
  # the in-compose kortix-updater service keeps its images current on
  # the configured channel. /usr/bin/update therefore does not manage
  # versions itself: it triggers the same upstream update the updater
  # service runs (pull the channel images, apply migrations, roll the
  # stack forward) instead of inventing a parallel mechanism that
  # would fight it. The CLI binary itself stays at the version pinned
  # at install time (var_suna_cli_version); moving it is an explicit
  # operator action (re-run the pinned Kortix installer or
  # kortix update inside the container), never a side effect here.
  local suna_instance_dir="/root/.config/kortix/self-host/default"
  if [[ ! -f "${suna_instance_dir}/.env" || ! -f "${suna_instance_dir}/docker-compose.yml" ]]; then
    msg_error "No ${APP} Installation Found!"
    exit 1
  fi

  local kortix_bin
  kortix_bin="$(command -v kortix || true)"
  if [[ -z "${kortix_bin}" && -x "/root/.kortix/kortix" ]]; then
    kortix_bin="/root/.kortix/kortix"
  fi
  if [[ -z "${kortix_bin}" || ! -x "${kortix_bin}" ]]; then
    msg_error "The kortix CLI installed by ${APP} was not found; refusing to update blind."
    exit 1
  fi

  export KORTIX_SELF_HOST_CONFIG_DIR="/root/.config/kortix/self-host"

  msg_info "Updating ${APP}"
  if ! $STD "${kortix_bin}" self-host update --instance default; then
    msg_error "Updating ${APP} failed; check the output above and inside the container with: kortix self-host status --instance default"
    exit 1
  fi
  msg_ok "Updated ${APP} successfully!"

  # The update command rolling the stack forward only proves its own
  # exit status; also require the frontend to answer before claiming
  # success. Domain-mode instances (the only kind this script
  # creates) publish no frontend host port: Caddy fronts the frontend
  # on 443, so probe https://<KORTIX_DOMAIN> through Caddy on loopback
  # with the domain pinned via --resolve (certificate verification
  # skipped while ACME may still be issuing; public reachability
  # depends on the operator's DNS/NAT). An instance the operator
  # reconfigured without a domain keeps the generated loopback
  # FRONTEND_PORT binding instead, recorded in the same .env.
  local suna_domain frontend_port
  suna_domain="$(sed -n 's/^KORTIX_DOMAIN=//p' "${suna_instance_dir}/.env" | head -n 1)"
  frontend_port="$(sed -n 's/^FRONTEND_PORT=//p' "${suna_instance_dir}/.env" | head -n 1)"
  if [[ ! "${frontend_port}" =~ ^[0-9]+$ ]]; then
    frontend_port="13737"
  fi
  msg_info "Waiting for ${APP} frontend"
  local frontend_ready=0
  local deadline http_code=""
  deadline=$(($(date +%s) + 300))
  while (($(date +%s) < deadline)); do
    if [[ -n "${suna_domain}" ]]; then
      http_code="$(curl -sk --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' --resolve "${suna_domain}:443:127.0.0.1" "https://${suna_domain}/" 2>/dev/null || true)"
      if [[ "${http_code}" =~ ^[23] ]]; then
        frontend_ready=1
        break
      fi
    elif curl -s --connect-timeout 2 --max-time 5 -o /dev/null "http://127.0.0.1:${frontend_port}/" 2>/dev/null; then
      frontend_ready=1
      break
    fi
    sleep 5
  done
  if [[ "${frontend_ready}" != "1" ]]; then
    msg_error "${APP} frontend did not become ready after the update (check: kortix self-host status --instance default)"
    exit 1
  fi
  msg_ok "${APP} frontend is ready"
  exit 0
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access the web interface using the following URL:${CL}"
suna_url_host="${var_suna_domain:-${IP}}"
if [[ "${suna_url_host}" == *:* && "${suna_url_host}" != \[*\] ]]; then
  suna_url_host="[${suna_url_host}]"
fi
echo -e "${TAB}${GATEWAY}${BGN}https://${suna_url_host}${CL}"
echo -e "${INFO}${YW} First sign-up at that URL becomes the platform admin — sign up first, then close registration (see the JSON notes). Agent sessions also need a Platinum sandbox key set inside the container:${CL}"
echo -e "${TAB}kortix self-host env set --instance default PLATINUM_API_KEY=<your-key>${CL}"

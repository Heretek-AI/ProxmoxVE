#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/amidaware/tacticalrmm | https://docs.tacticalrmm.com/install_server/

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection, so this file keeps only the COMMUNITY_SCRIPTS_URL default and
# loads that guest contract; the host-side build.func loads must not be
# sourced inside the guest (same exception as install/ztnet-install.sh).
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# --- Upstream compatibility (read before changing anything below) ----------
# Tactical RMM's documented install is a VM-only, interactive procedure:
#   * docs.tacticalrmm.com/install_server: "A fresh Linux VM running either
#     Debian 13 or Ubuntu 26.04 LTS with at least 4GB RAM" and "CT's on
#     Proxmox are unsupported, only use VMs".
#   * install.sh exits immediately under systemd-detect-virt=lxc, refuses
#     to run as root, requires a .UTF-8 locale, and prompts for the api,
#     frontend and MeshCentral subdomains, the root domain, the admin
#     email, the Django superuser name/password and a final keypress.
#   * Its default certificate path runs certbot --manual DNS-01 in a retry
#     loop, which needs a human to publish TXT records mid-install and
#     cannot be unattended. The documented unattended alternative is
#     --insecure (self-signed cert for any DNS name), which upstream
#     scopes to test driving: agent traffic is MITM-compromisable, the
#     install cannot later be converted to a trusted cert without
#     reinstalling agents, and restore does not work.
# This wrapper therefore runs upstream's own script as the non-root
# "tactical" sudo user the docs prescribe, feeds the prompts from a
# mode-600 answers file, passes --insecure, and removes exactly one
# thing from the checksum-verified pinned copy: the five-line LXC guard.
# The removal is verified line-by-line below (5 lines out, 0 lines in,
# bash -n clean) so the patch can never silently grow. That makes this
# LXC "unsupported" by upstream exactly as the catalogue notes say; for
# production, deploy a Debian 13 VM and follow the upstream certbot or
# --use-own-cert procedure instead.
#
# Pin: amidaware/tacticalrmm v1.6.1 install.sh, SCRIPT_VERSION=93,
# SHA-256 verified live against the tag before this script was written
# (master was byte-identical at pin time). Upstream's script re-downloads
# master/install.sh and refuses to run if SCRIPT_VERSION has advanced,
# so installs fail closed until this pin is bumped. Note the pinned
# script then clones floating master/main repositories itself; that is
# upstream behaviour and is disclosed in the catalogue notes - this
# wrapper never pipes a floating script to a shell.
TRMM_PINNED_TAG="v1.6.1"
TRMM_INSTALL_SHA256="51648ba506a0fedaca806202234e7edf34c4deff469bfa84f991de70933e0e70"
TRMM_UPDATE_SHA256="643ba55c1f1b190ce1a1ffa773fc7ab2f1e587fefe79fb3ba979cd9541d943ee"

# --- Operator answers (exported by ct/tacticalrmm.sh) -----------------------
TRMM_API_DOMAIN_VALUE="$(printf '%s' "${var_tacticalrmm_api_domain:-api.tactical.local}" | tr '[:upper:]' '[:lower:]')"
TRMM_FRONTEND_DOMAIN_VALUE="$(printf '%s' "${var_tacticalrmm_frontend_domain:-rmm.tactical.local}" | tr '[:upper:]' '[:lower:]')"
TRMM_MESH_DOMAIN_VALUE="$(printf '%s' "${var_tacticalrmm_mesh_domain:-mesh.tactical.local}" | tr '[:upper:]' '[:lower:]')"
TRMM_ROOT_DOMAIN_VALUE="$(printf '%s' "${var_tacticalrmm_root_domain:-tactical.local}" | tr '[:upper:]' '[:lower:]')"
TRMM_EMAIL_VALUE="${var_tacticalrmm_email:-admin@tactical.local}"
TRMM_ADMIN_USERNAME_VALUE="${var_tacticalrmm_admin_username:-admin}"

trmm_label_ok='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
for trmm_domain in "${TRMM_API_DOMAIN_VALUE}" "${TRMM_FRONTEND_DOMAIN_VALUE}" "${TRMM_MESH_DOMAIN_VALUE}"; do
  if [[ ! "${trmm_domain}" =~ ^${trmm_label_ok}(\.${trmm_label_ok}){2,}$ ]]; then
    msg_error "Invalid Tactical RMM subdomain '${trmm_domain}': upstream needs at least two dots (e.g. api.example.com) at one level under the root domain; set var_tacticalrmm_*_domain at create time."
    exit 1
  fi
done
if [[ ! "${TRMM_ROOT_DOMAIN_VALUE}" =~ ^${trmm_label_ok}(\.${trmm_label_ok})+$ ]]; then
  msg_error "Invalid var_tacticalrmm_root_domain '${TRMM_ROOT_DOMAIN_VALUE}' (expected a domain such as example.com)."
  exit 1
fi
for trmm_domain in "${TRMM_API_DOMAIN_VALUE}" "${TRMM_FRONTEND_DOMAIN_VALUE}" "${TRMM_MESH_DOMAIN_VALUE}"; do
  if [[ "${trmm_domain}" != *.${TRMM_ROOT_DOMAIN_VALUE} ]]; then
    msg_error "Tactical RMM subdomain '${trmm_domain}' is not under root domain '${TRMM_ROOT_DOMAIN_VALUE}': upstream issues one wildcard/self-signed cert per root and the three subdomains must share its suffix."
    exit 1
  fi
done
if [[ ! "${TRMM_EMAIL_VALUE}" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
  msg_error "Invalid var_tacticalrmm_email '${TRMM_EMAIL_VALUE}' (expected a valid email address)."
  exit 1
fi
if [[ ! "${TRMM_ADMIN_USERNAME_VALUE}" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
  msg_error "Invalid var_tacticalrmm_admin_username '${TRMM_ADMIN_USERNAME_VALUE}' (expected 1-64 letters, digits, dot, underscore or hyphen)."
  exit 1
fi
case "$(uname -m)" in
x86_64 | aarch64) ;;
*)
  msg_error "Tactical RMM supports x86_64 and aarch64 only, not $(uname -m)."
  exit 1
  ;;
esac
if [[ -d /rmm/api/tacticalrmm ]]; then
  msg_error "Existing Tactical RMM installation found at /rmm; upstream's installer must run on a clean server. Re-create the container to reinstall."
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  lsb-release \
  locales \
  openssl \
  sudo \
  wget
msg_ok "Installed Dependencies"

# Nginx inside the container binds 80/443. An unprivileged LXC may only
# bind ports >= ip_unprivileged_port_start (default 1024); lower it for
# this container's network namespace and fail closed if we cannot, so a
# privileged container or a VM is used instead of a half-bound install.
msg_info "Allowing the container to bind ports 80/443"
printf 'net.ipv4.ip_unprivileged_port_start=0\nnet.ipv6.ip_unprivileged_port_start=0\n' >/etc/sysctl.d/99-tacticalrmm.conf
if ! sysctl -w net.ipv4.ip_unprivileged_port_start=0 >/dev/null; then
  msg_error "Cannot set net.ipv4.ip_unprivileged_port_start=0 inside this container, so nginx cannot bind 80/443 unprivileged. Re-create the container privileged, or deploy Tactical RMM in a VM as upstream requires."
  exit 1
fi
sysctl -w net.ipv6.ip_unprivileged_port_start=0 >/dev/null 2>&1 || true
msg_ok "Enabled low-port binds in this container"

# Upstream refuses to run as root and every build artefact (repos under
# /rmm, services' User=, python venv) is owned by the install user. The
# docs create a "tactical" sudo user for exactly this; mirror that with
# passwordless sudo inside the container, as upstream's script shells
# out to sudo throughout. Container root can already su here, so this
# grants the guest nothing it did not have; it keeps service ownership
# (and update.sh's same-user check) aligned with upstream.
msg_info "Creating the tactical service user"
if ! id -u tactical >/dev/null 2>&1; then
  $STD useradd -m -G sudo -s /bin/bash tactical
fi
printf 'tactical ALL=(ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/tacticalrmm
chmod 0440 /etc/sudoers.d/tacticalrmm
if ! visudo -cf /etc/sudoers.d/tacticalrmm >/dev/null; then
  rm -f /etc/sudoers.d/tacticalrmm
  msg_error "Generated sudoers entry for user tactical failed validation; refusing to continue."
  exit 1
fi
msg_ok "Created User tactical"

# --- Pinned upstream installer ----------------------------------------------
msg_info "Downloading Tactical RMM installer ${TRMM_PINNED_TAG}"
TRMM_STAGE_DIR="$(mktemp -d)"
TRMM_PRISTINE="${TRMM_STAGE_DIR}/install.sh.pristine"
TRMM_PATCHED="/home/tactical/install.sh"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${TRMM_PRISTINE}" "https://raw.githubusercontent.com/amidaware/tacticalrmm/${TRMM_PINNED_TAG}/install.sh"; then
  rm -rf "${TRMM_STAGE_DIR}"
  msg_error "Downloading pinned Tactical RMM ${TRMM_PINNED_TAG} install.sh failed; refusing to run an unverified installer."
  exit 1
fi
if ! printf '%s  %s\n' "${TRMM_INSTALL_SHA256}" "${TRMM_PRISTINE}" | sha256sum -c - >/dev/null; then
  rm -rf "${TRMM_STAGE_DIR}"
  msg_error "SHA-256 mismatch for downloaded install.sh (expected ${TRMM_INSTALL_SHA256}); refusing to run it. Upstream may have moved the ${TRMM_PINNED_TAG} tag - investigate before re-pinning."
  exit 1
fi
if ! grep -q '^SCRIPT_VERSION="93"$' "${TRMM_PRISTINE}"; then
  rm -rf "${TRMM_STAGE_DIR}"
  msg_error "Pinned install.sh does not carry SCRIPT_VERSION=93; refusing to patch/run an unexpected upstream revision."
  exit 1
fi
msg_ok "Verified pinned installer SHA-256"

# Remove only the five-line LXC guard
#   virt_type=$(systemd-detect-virt)
#   if [[ "$virt_type" == "lxc" ]]; then
#     echo ... "LXC is not supported, use a VM instead."
#     exit 1
#   fi
# and prove the edit is exactly that: guard text gone, 5 deletions,
# 0 additions, syntax valid. The patched copy stays at
# /home/tactical/install.sh so the operator can diff it against the tag.
awk '/^virt_type=\$\(systemd-detect-virt\)$/ {skip=1; next} skip && /^fi$/ {skip=0; next} !skip {print}' \
  "${TRMM_PRISTINE}" >"${TRMM_PATCHED}"
TRMM_DIFF="$(diff "${TRMM_PRISTINE}" "${TRMM_PATCHED}" || true)"
TRMM_DIFF_REMOVED="$(printf '%s\n' "${TRMM_DIFF}" | grep -c '^< ' || true)"
TRMM_DIFF_ADDED="$(printf '%s\n' "${TRMM_DIFF}" | grep -c '^> ' || true)"
if grep -q 'LXC is not supported' "${TRMM_PATCHED}" ||
  grep -q '^virt_type=' "${TRMM_PATCHED}" ||
  [[ "${TRMM_DIFF_REMOVED}" != "5" || "${TRMM_DIFF_ADDED}" != "0" ]] ||
  ! bash -n "${TRMM_PATCHED}"; then
  rm -rf "${TRMM_STAGE_DIR}"
  msg_error "LXC-guard removal did not produce the verified 5-line deletion; refusing to run a differently-patched installer."
  exit 1
fi
chown tactical:tactical "${TRMM_PATCHED}"
chmod 0750 "${TRMM_PATCHED}"
rm -rf "${TRMM_STAGE_DIR}"
msg_ok "Patched LXC guard (5 lines removed, 0 added) in /home/tactical/install.sh"

# --- First admin + interactive answers ---------------------------------------
# Upstream prompts (in this order, verified against the pinned file):
# api domain, frontend domain, mesh domain, root domain, email, then -
# after the long build - Django superuser username, password (twice,
# via getpass on stdin), and a final press-any-key read. The generated
# password is stored mode 600 for root only, fed to the installer via
# the answers file (never argv), and the file is deleted after the run.
msg_info "Generating first-admin credentials"
TRMM_ADMIN_PASSWORD_VALUE="$(openssl rand -hex 18)"
printf 'Tactical RMM first admin (generated at install; store safely, then delete this file):\n\nFrontend: https://%s\nAPI:      https://%s\nMesh:     https://%s\nUsername: %s\nPassword: %s\nEmail:    %s\n\nThe MeshCentral username/password are random, generated by upstream, and printed at the end of the install log - save them from there. Accept the self-signed certificate warning for all three hostnames in the browser BEFORE logging in.\n' \
  "${TRMM_FRONTEND_DOMAIN_VALUE}" "${TRMM_API_DOMAIN_VALUE}" "${TRMM_MESH_DOMAIN_VALUE}" \
  "${TRMM_ADMIN_USERNAME_VALUE}" "${TRMM_ADMIN_PASSWORD_VALUE}" "${TRMM_EMAIL_VALUE}" \
  >/root/tacticalrmm.creds
chmod 0600 /root/tacticalrmm.creds

TRMM_ANSWERS="/home/tactical/.trmm-answers"
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\nx\n' \
  "${TRMM_API_DOMAIN_VALUE}" \
  "${TRMM_FRONTEND_DOMAIN_VALUE}" \
  "${TRMM_MESH_DOMAIN_VALUE}" \
  "${TRMM_ROOT_DOMAIN_VALUE}" \
  "${TRMM_EMAIL_VALUE}" \
  "${TRMM_ADMIN_USERNAME_VALUE}" \
  "${TRMM_ADMIN_PASSWORD_VALUE}" \
  "${TRMM_ADMIN_PASSWORD_VALUE}" \
  >"${TRMM_ANSWERS}"
chown tactical:tactical "${TRMM_ANSWERS}"
chmod 0600 "${TRMM_ANSWERS}"
unset TRMM_ADMIN_PASSWORD_VALUE

msg_info "Running upstream installer (--insecure self-signed; unsupported in LXC - see catalogue notes)"
msg_warn "Upstream requires a VM with a trusted certificate for production. This unattended LXC install uses --insecure: agent traffic is MITM-compromisable and cannot be converted to a trusted cert without reinstalling agents."
if ! sudo -u tactical env \
  HOME=/home/tactical USER=tactical LOGNAME=tactical \
  LANG=C.UTF-8 LC_ALL=C.UTF-8 PATH="${PATH}" \
  bash -c 'exec bash "$1" --insecure <"$2"' _ "${TRMM_PATCHED}" "${TRMM_ANSWERS}"; then
  rm -f "${TRMM_ANSWERS}"
  msg_error "Upstream Tactical RMM installer failed. The first-admin password (if the superuser was created) is in /root/tacticalrmm.creds; upstream requires a clean server, so re-create the container to retry."
  exit 1
fi
rm -f "${TRMM_ANSWERS}"
msg_ok "Installed Tactical RMM"

# --- Updater ------------------------------------------------------------------
# Upstream updates run update.sh as the install user (never root) and the
# script self-updates from master when a newer revision exists. Stage the
# same pinned revision (v1.6.1, SHA-256 verified) and expose it through a
# helper that /usr/bin/update (ct/tacticalrmm.sh update_script) calls.
msg_info "Staging Tactical RMM updater ${TRMM_PINNED_TAG}"
TRMM_UPDATE_STAGE="$(mktemp -d)"
if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 300 \
  -o "${TRMM_UPDATE_STAGE}/update.sh" "https://raw.githubusercontent.com/amidaware/tacticalrmm/${TRMM_PINNED_TAG}/update.sh" ||
  ! printf '%s  %s\n' "${TRMM_UPDATE_SHA256}" "${TRMM_UPDATE_STAGE}/update.sh" | sha256sum -c - >/dev/null; then
  rm -rf "${TRMM_UPDATE_STAGE}"
  msg_error "Downloading/verifying pinned Tactical RMM ${TRMM_PINNED_TAG} update.sh failed."
  exit 1
fi
install -o tactical -g tactical -m 0750 "${TRMM_UPDATE_STAGE}/update.sh" /home/tactical/update.sh
rm -rf "${TRMM_UPDATE_STAGE}"

cat >/usr/local/bin/tacticalrmm-update <<'TRMM_UPDATE_EOF'
#!/usr/bin/env bash
# Tactical RMM updater: runs upstream's pinned update.sh as the tactical
# user (upstream refuses root and checks the run user matches the
# rmm.service User=). Upstream's script self-updates from master when a
# newer revision exists, and upstream warns future versions may prompt;
# stdin is inherited, so run /usr/bin/update interactively if possible.
set -euo pipefail
if [[ ! -d /rmm/api/tacticalrmm ]]; then
  echo "No Tactical RMM installation found at /rmm." >&2
  exit 1
fi
if [[ ! -f /home/tactical/update.sh ]]; then
  echo "Upstream update.sh is not staged at /home/tactical/update.sh; reinstall the container or download it per upstream docs." >&2
  exit 1
fi
echo "Back up the Tactical RMM server before updating (upstream backup script). Continuing in 5 seconds..."
sleep 5
exec sudo -u tactical env HOME=/home/tactical USER=tactical LOGNAME=tactical LANG=C.UTF-8 LC_ALL=C.UTF-8 PATH="${PATH}" bash /home/tactical/update.sh "$@"
TRMM_UPDATE_EOF
chmod 0755 /usr/local/bin/tacticalrmm-update
msg_ok "Staged Tactical RMM updater"

msg_info "Checking Tactical RMM services"
for trmm_svc in rmm nginx; do
  if ! systemctl is-active --quiet "${trmm_svc}"; then
    msg_error "Tactical RMM service ${trmm_svc} is not active after install; check: journalctl -u ${trmm_svc} --no-pager -n 100"
    exit 1
  fi
done
for trmm_svc in daphne celery celerybeat nats nats-api meshcentral postgresql redis-server; do
  if ! systemctl is-active --quiet "${trmm_svc}"; then
    msg_warn "Tactical RMM service ${trmm_svc} is not active yet; check: journalctl -u ${trmm_svc} --no-pager -n 100"
  fi
done
msg_ok "Tactical RMM services checked"

motd_ssh
customize
cleanup_lxc

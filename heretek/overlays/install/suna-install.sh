#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/kortix-ai/CompanyOS

# Install scripts run inside the container via core's FUNCTIONS_FILE_PATH
# injection (install.func), like every other install/*-install.sh (e.g.
# install/ztnet-install.sh); the ct/ COMMUNITY_SCRIPTS_URL + build.func
# bootstrap does not apply here. The COMMUNITY_SCRIPTS_URL default below
# keeps this file aligned with the fixed new-installer header (AGENTS.md)
# without sourcing the host-side build.func inside the container, where
# lxc/platform.func detection and the pve//ui loads would misfire.
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Suna (now Kortix CompanyOS, kortix-ai/CompanyOS) is published upstream
# only as a self-hosted Docker stack driven by the kortix CLI: there
# is no single-binary or package install. kortix self-host init
# renders a two-project Compose deployment into
# ~/.config/kortix/self-host/<instance>/ — the Kortix app services
# (frontend, kortix-api, kortix-migrate, llm-gateway, capture-store,
# kortix-updater, cloudflared for tunnel mode, and caddy in domain
# mode) next to the official
# Supabase distribution (studio, kong, auth, rest, realtime, storage,
# imgproxy, meta, functions, db, supavisor, analytics, vector) — and kortix self-host
# start pulls and runs it. This installer therefore deploys that same
# upstream stack inside the LXC instead of reimplementing it: Docker
# comes from core's setup_docker, the CLI and the bootstrap script are
# downloaded as files and verified against pinned SHA-256 checksums
# before anything executes (never a floating download piped into a
# shell), and the pinned bootstrap then performs init + start.
#
# Upstream facts this design depends on (re-verified 2026-12-15 against
# kortix-ai/CompanyOS dev at the pinned commit below, its
# scripts/kortix-selfhost-up.sh, self-host/README.md and the CLI's
# embedded compose assets):
#   * Domain-first: production self-host needs a public domain whose
#     A/AAAA record — and api.<domain>'s — points at this box, with
#     80/443 reachable from the internet for the bundled Caddy
#     reverse proxy's ACME HTTP-01 certificates. Without a domain the
#     stack binds loopback only (evaluation via tunnel), which is
#     useless inside an LXC, so this installer refuses to run without
#     var_suna_domain instead of pretending otherwise.
#   * Agent sessions are not part of this box: sandboxes run on
#     Platinum, Kortix's cloud sandbox provider, configured with an
#     operator-supplied PLATINUM_API_KEY. The key is never accepted
#     through a ct variable (exported variables travel through
#     lxc-attach) and never committed; the operator sets it inside the
#     container after install (see the final hint). Without it the
#     platform runs and the UI answers, but no agent session can start.
#   * Two version axes: the CLI binary (pinned here by
#     var_suna_cli_version, default the newest stable release at
#     verification time) and the stack images (tracked by channel —
#     stable by default — inside the generated .env). Image updates
#     are managed in-compose by the kortix-updater service, which
#     checks the channel nightly and rolls the stack forward; the
#     /usr/bin/update path triggers that same upstream update on
#     demand instead of maintaining a second mechanism.
#   * Sizing: upstream's floor is 2 vCPU / 4 GB RAM with 4 vCPU /
#     16 GB recommended for real use; this LXC defaults to
#     4 CPU / 16 GB / 40 GB disk (ct/suna.sh) so the 20-service stack
#     and its image pulls fit.
#   * License: Elastic License 2.0 — own-use self-hosting is permitted,
#     offering the software to third parties as a hosted or managed
#     service is not. Run this LXC for your own organisation only.
SUNA_PINNED_CLI_VERSION="0.18.15"
SUNA_UPSTREAM_COMMIT="4c68e510568b299e916d463de66d9fad3d38aee5"
SUNA_CLI_INSTALLER_SHA256="b43a1344e402190821b0715ef3bb05559a08a9c3e3ef254cf2871381907bbc12"
SUNA_BOOTSTRAP_SHA256="29e22e04229165f3de52b858c5221b25355815d3433fbfe09f4ea742f895aeb9"
SUNA_INSTANCE="default"
SUNA_CONFIG_ROOT="/root/.config/kortix/self-host"
SUNA_INSTANCE_DIR="${SUNA_CONFIG_ROOT}/${SUNA_INSTANCE}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl
msg_ok "Installed Dependencies"

# --- Suna domain / ACME email (required, fail fast) ---------------------------
# A bare FQDN, no scheme/port/path: it becomes KORTIX_DOMAIN (and, by
# upstream default, api.<domain> becomes KORTIX_API_DOMAIN) in the
# generated .env, and Caddy must be able to resolve and reach it for
# ACME HTTP-01 before the first start succeeds publicly.
SUNA_DOMAIN="${var_suna_domain:-}"
if [[ -z "${SUNA_DOMAIN}" ]]; then
  msg_error "var_suna_domain is required: upstream Kortix self-host is domain-first (Caddy ACME on 80/443; DNS A/AAAA for the domain and api.<domain> must point at this container's public IP before creation). Re-create the container with var_suna_domain=<fqdn-you-own> and var_suna_email=<acme-contact-email>."
  exit 1
fi
if [[ ! "${SUNA_DOMAIN}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]; then
  msg_error "Invalid var_suna_domain: ${SUNA_DOMAIN} (expected a bare FQDN such as kortix.example.com, no scheme, port or path)"
  exit 1
fi

# ACME contact email; upstream's own default is admin@<domain>.
SUNA_EMAIL="${var_suna_email:-admin@${SUNA_DOMAIN}}"
if [[ ! "${SUNA_EMAIL}" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
  msg_error "Invalid var_suna_email: ${SUNA_EMAIL} (expected an e-mail address such as ops@example.com)"
  exit 1
fi

# Image channel tracked by the generated stack (kortix-updater follows
# it nightly). Bootstrap validates the same two values.
SUNA_CHANNEL="${var_suna_channel:-stable}"
if [[ "${SUNA_CHANNEL}" != "stable" && "${SUNA_CHANNEL}" != "latest" ]]; then
  msg_error "Invalid var_suna_channel: ${SUNA_CHANNEL} (expected 'stable' or 'latest')"
  exit 1
fi

# CLI version axis. Empty installs the pinned release above; any other
# version is structure-checked here and then installed by the pinned
# CLI installer, which itself verifies the downloaded binary against
# the release SHA256SUMS before making it executable (and refuses on
# mismatch) — the version pin still decides exactly which release.
SUNA_CLI_VERSION="${var_suna_cli_version:-${SUNA_PINNED_CLI_VERSION}}"
if [[ ! "${SUNA_CLI_VERSION}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid var_suna_cli_version: ${SUNA_CLI_VERSION} (expected a Kortix release such as ${SUNA_PINNED_CLI_VERSION})"
  exit 1
fi
SUNA_CLI_VERSION="${SUNA_CLI_VERSION#v}"
if [[ "${SUNA_CLI_VERSION}" != "${SUNA_PINNED_CLI_VERSION}" ]]; then
  msg_warn "var_suna_cli_version overrides the pinned Kortix CLI ${SUNA_PINNED_CLI_VERSION}; installing ${SUNA_CLI_VERSION} instead (its binary is still checksum-verified by the pinned installer against that release's SHA256SUMS)"
fi

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker. Installing
# Docker first also makes the upstream bootstrap skip its own
# floating Docker download: its first step is a no-op when
# docker compose version already succeeds.
setup_docker

# Download one pinned upstream script to a file and verify it against
# its recorded SHA-256 before it may execute. A mismatch or a failed
# download is a hard stop, with no fallback to an unverified copy.
download_pinned_script() {
  local url="$1" destination="$2" expected_sha256="$3" label="$4"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --retry 3 --connect-timeout 30 --max-time 120 --remove-on-error \
    -o "${destination}" "${url}"; then
    msg_error "Failed to download the pinned ${label} from ${url}; refusing to continue."
    exit 1
  fi
  if ! printf '%s  %s\n' "${expected_sha256}" "${destination}" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Checksum mismatch for the pinned ${label} (expected sha256 ${expected_sha256}); refusing to run an unverified copy."
    exit 1
  fi
  msg_ok "Verified ${label} Checksum"
}

pinned_tmpdir="$(mktemp -d)"
cli_installer_script="${pinned_tmpdir}/kortix-install.sh"
bootstrap_script="${pinned_tmpdir}/kortix-selfhost-up.sh"

msg_info "Installing the Kortix CLI ${SUNA_CLI_VERSION}"
download_pinned_script \
  "https://raw.githubusercontent.com/kortix-ai/CompanyOS/${SUNA_UPSTREAM_COMMIT}/scripts/install.sh" \
  "${cli_installer_script}" "${SUNA_CLI_INSTALLER_SHA256}" "Kortix CLI installer"
# KORTIX_VERSION pins the exact release; KORTIX_HOME/KORTIX_BIN_DIR pin
# the install locations under root regardless of the attaching user's
# HOME. The installer downloads kortix-linux-<arch> for this release,
# verifies it against the release SHA256SUMS, and refuses to install
# anything unverified. Pre-installing it here means the bootstrap's
# own CLI step (a floating download) is skipped as already installed.
if ! KORTIX_VERSION="${SUNA_CLI_VERSION}" KORTIX_HOME="/root/.kortix" KORTIX_BIN_DIR="/usr/local/bin" bash "${cli_installer_script}"; then
  rm -rf "${pinned_tmpdir}"
  msg_error "Kortix CLI ${SUNA_CLI_VERSION} installation failed; see the installer output above."
  exit 1
fi
kortix_bin=""
if kortix_path="$(command -v kortix 2>/dev/null)"; then
  kortix_bin="${kortix_path}"
elif [[ -x "/root/.kortix/kortix" ]]; then
  kortix_bin="/root/.kortix/kortix"
fi
if [[ -z "${kortix_bin}" ]] || ! "${kortix_bin}" version >/dev/null 2>&1; then
  rm -rf "${pinned_tmpdir}"
  msg_error "The Kortix CLI installer finished but no runnable kortix binary was found; refusing to continue."
  exit 1
fi
msg_ok "Installed Kortix CLI (${kortix_bin}: $("${kortix_bin}" version 2>/dev/null | head -n 1))"

msg_info "Installing Suna (Kortix self-host)"
download_pinned_script \
  "https://raw.githubusercontent.com/kortix-ai/CompanyOS/${SUNA_UPSTREAM_COMMIT}/scripts/kortix-selfhost-up.sh" \
  "${bootstrap_script}" "${SUNA_BOOTSTRAP_SHA256}" "Kortix self-host bootstrap"
# Run the verified bootstrap with the operator's domain and ACME email
# on the pinned CLI. It performs, in order: kortix self-host init
# (renders docker-compose.yml + the generated .env with fresh secrets
# into the instance directory, mode 0600), kortix self-host env set
# for the domain wiring, and kortix self-host start (pulls the
# images and brings the stack up). Docker and the CLI are already
# present, so both of the bootstrap's own download steps are skipped.
# No PLATINUM_API_KEY is passed: keys are operator-supplied inside the
# container after install, never through a script argument.
export KORTIX_SELF_HOST_CONFIG_DIR="${SUNA_CONFIG_ROOT}"
if ! bash "${bootstrap_script}" \
  --domain "${SUNA_DOMAIN}" \
  --email "${SUNA_EMAIL}" \
  --channel "${SUNA_CHANNEL}" \
  --instance "${SUNA_INSTANCE}"; then
  rm -rf "${pinned_tmpdir}"
  msg_error "Kortix self-host bootstrap failed; re-run inside the container with: kortix self-host doctor --instance ${SUNA_INSTANCE} (Docker and the CLI are already installed; the bootstrap is idempotent)."
  exit 1
fi
rm -rf "${pinned_tmpdir}"
msg_ok "Installed Suna (Kortix self-host)"

# The generated instance directory holds every secret the stack uses
# (database passwords, JWT/session secrets, generated keys). The CLI
# already writes it mode 0600; enforce it here as the container-side
# guarantee, and never copy it anywhere near version control.
if [[ ! -f "${SUNA_INSTANCE_DIR}/.env" || ! -f "${SUNA_INSTANCE_DIR}/docker-compose.yml" ]]; then
  msg_error "Kortix self-host init finished but ${SUNA_INSTANCE_DIR} does not contain the generated .env and docker-compose.yml; refusing to claim success (check: kortix self-host status --instance ${SUNA_INSTANCE})."
  exit 1
fi
chmod 0600 "${SUNA_INSTANCE_DIR}/.env"

# The bootstrap's start already pulled and started the stack; also
# require the frontend to answer before claiming success. In domain
# mode (the only mode this installer creates) the generated compose
# publishes no frontend host port at all: Caddy publishes 80/443 and
# fronts the frontend (verified against the pinned CLI's generated
# compose), so probe https://${SUNA_DOMAIN} through Caddy on loopback
# with the domain pinned via --resolve instead of relying on public
# DNS hairpinning back into the container. Certificate verification
# is skipped because the ACME certificate may still be issuing when
# the stack first starts; whether the public URL resolves and
# validates from the internet additionally depends on the operator's
# DNS and NAT/port-forwarding, which cannot be probed honestly from
# inside the container.
msg_info "Waiting for Suna frontend"
frontend_ready=0
deadline=$(($(date +%s) + 300))
while (($(date +%s) < deadline)); do
  http_code="$(curl -sk --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' --resolve "${SUNA_DOMAIN}:443:127.0.0.1" "https://${SUNA_DOMAIN}/" 2>/dev/null || true)"
  if [[ "${http_code}" =~ ^[23] ]]; then
    frontend_ready=1
    break
  fi
  sleep 5
done
if [[ "${frontend_ready}" != "1" ]]; then
  msg_error "Suna frontend did not become ready at https://${SUNA_DOMAIN} via loopback Caddy (check: kortix self-host status --instance ${SUNA_INSTANCE}; kortix self-host doctor --instance ${SUNA_INSTANCE}; kortix self-host logs --instance ${SUNA_INSTANCE})."
  exit 1
fi
msg_ok "Suna frontend is ready"

msg_info "Next steps: open https://${SUNA_DOMAIN} and sign up first (that account becomes platform admin; until e-mail is configured sign-up stays open, so sign up immediately and then run: kortix self-host env set --instance ${SUNA_INSTANCE} EMAIL_URL=smtp://... and eventually DISABLE_SIGNUP=true), then set the Platinum sandbox key inside this container: kortix self-host env set --instance ${SUNA_INSTANCE} PLATINUM_API_KEY=<your-key>"

motd_ssh
customize
cleanup_lxc

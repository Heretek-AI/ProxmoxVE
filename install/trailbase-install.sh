#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://trailbase.io

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Pinned upstream release for the initial install. Re-verify the asset
# names before bumping: upstream publishes no checksum or signature
# assets for the Linux bundles (verified against the v0.37.7 asset list),
# so downloads are TLS-only from GitHub and the extracted binary is
# ELF-checked before it is installed. Operators can pin a different
# release at install/update time with var_trailbase_version=vX.Y.Z.
TRAILBASE_PINNED_VERSION="v0.37.7"
TRAILBASE_BIN="/opt/trailbase/trail"
TRAILBASE_HOME="/var/lib/trailbase"
TRAILBASE_DEPOT="${TRAILBASE_HOME}/traildepot"
TRAILBASE_PASSWORD_FILE="/opt/trailbase/admin-password.txt"

# Dedicated system user for the server (no login shell).
msg_info "Creating User"
if ! id trailbase >/dev/null 2>&1; then
  $STD useradd --system --user-group --home-dir "$TRAILBASE_HOME" --shell /usr/sbin/nologin trailbase
fi
msg_ok "Created User"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  file \
  openssl \
  unzip
msg_ok "Installed Dependencies"

# Admin credentials. Read the var first and prompt only when unset, then
# fall back to a default/generated value, so unattended installs (E2E
# runs with stdin from /dev/null) never block on a prompt.
if [[ -z "${var_admin_email:-}" ]]; then
  read -r -p "${TAB3}Admin email [admin@localhost]: " var_admin_email || true
fi
var_admin_email="${var_admin_email:-admin@localhost}"
if [[ ! "$var_admin_email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]]; then
  msg_error "Invalid admin email: ${var_admin_email}"
  exit 1
fi

# Only a generated password is written to disk (0600, below); a password
# supplied via VAR_ADMIN_PASSWORD is used once for the offline
# change-password and never stored by this script.
admin_password_generated=0
if [[ -z "${VAR_ADMIN_PASSWORD:-}" ]]; then
  read -r -s -p "${TAB3}Admin password (blank to generate one): " VAR_ADMIN_PASSWORD || true
  printf '\n'
fi
if [[ -z "${VAR_ADMIN_PASSWORD:-}" ]]; then
  VAR_ADMIN_PASSWORD="$(openssl rand -hex 24)"
  admin_password_generated=1
fi
export VAR_ADMIN_PASSWORD
if [[ "${#VAR_ADMIN_PASSWORD}" -lt 8 ]]; then
  msg_error "Admin password must be at least 8 characters; refusing to continue."
  exit 1
fi

# Optional public URL used for auth emails and OAuth2 redirects. Behind a
# TLS reverse proxy this should be the external https:// URL.
TRAILBASE_PUBLIC_URL="${var_public_url:-}"
if [[ -n "$TRAILBASE_PUBLIC_URL" ]]; then
  while [[ "$TRAILBASE_PUBLIC_URL" == */ ]]; do TRAILBASE_PUBLIC_URL="${TRAILBASE_PUBLIC_URL%/}"; done
  case "$TRAILBASE_PUBLIC_URL" in
  http://* | https://*) ;;
  *)
    msg_error "Invalid public URL '${TRAILBASE_PUBLIC_URL}': must start with http:// or https://."
    exit 1
    ;;
  esac
fi

case "$(uname -m)" in
x86_64) TRAILBASE_ARCH="x86_64" ;;
aarch64 | arm64) TRAILBASE_ARCH="aarch64" ;;
*)
  msg_error "Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

# Requested release: var_trailbase_version wins (latest or vX.Y.Z), the
# pinned verified release is the default.
requested_version="${var_trailbase_version:-latest}"
if [[ "$requested_version" == "latest" ]]; then
  image_tag="$TRAILBASE_PINNED_VERSION"
else
  image_tag="v${requested_version#v}"
fi
if [[ ! "$image_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid TrailBase release tag: ${image_tag}"
  exit 1
fi
TRAILBASE_ASSET="trailbase_${image_tag}_${TRAILBASE_ARCH}_linux.zip"
TRAILBASE_RELEASE="https://github.com/trailbaseio/trailbase/releases/download/${image_tag}"

msg_info "Creating Directories"
install -d -m 0755 /opt/trailbase
install -d -m 0750 -o trailbase -g trailbase "$TRAILBASE_HOME"
install -d -m 0750 -o trailbase -g trailbase "$TRAILBASE_DEPOT"
msg_ok "Created Directories"

msg_info "Downloading TrailBase ${image_tag}"
workdir="$(mktemp -d)"
# catch_errors (above) installed the core on_exit as the EXIT trap; it
# writes the host-visible install markers and must keep running. Chain
# workdir cleanup in front of it instead of replacing the trap,
# preserving the exit status on_exit reads on entry ($?): save it, clean
# up with errexit off (a failing subshell exit would otherwise abort the
# handler), restore it as $? via the subshell, then call on_exit.
_trailbase_install_exit() {
  local _rc=$?
  set +e
  rm -rf "${workdir}"
  (exit "$_rc")
  on_exit
}
trap _trailbase_install_exit EXIT
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${workdir}/${TRAILBASE_ASSET}" \
  "${TRAILBASE_RELEASE}/${TRAILBASE_ASSET}"
$STD unzip -q -o "${workdir}/${TRAILBASE_ASSET}" -d "${workdir}"
if [[ ! -f "${workdir}/trail" ]] || ! file "${workdir}/trail" | grep -q "ELF"; then
  msg_error "Downloaded trail binary is not an ELF binary; refusing to install."
  exit 1
fi
install -m 0755 "${workdir}/trail" "${TRAILBASE_BIN}"
chown root:trailbase "$TRAILBASE_BIN"
msg_ok "Installed TrailBase"

# Updater used by update_script in ct/trailbase.sh. Resolves the latest
# release tag from the GitHub redirect, downloads the matching Linux
# archive, ELF-checks the binary, stages it on the destination
# filesystem and backs up the current binary before stopping the
# service, then swaps and restarts it. The whole sequence runs under
# a non-blocking exclusive flock so overlapping update runs cannot
# leave the disk and the running service on different binaries.
# Readiness (HTTP probe, Type=simple reports active early) gates
# deleting the backup; on failure the previous binary is restored and
# its readiness checked too. On stop/swap/start/readiness failure the
# previous binary is restored and the service restarted where possible
# (a kept backup is reported if even that fails). Restoring the binary
# does not roll back any database migrations a new version may already
# have applied.
msg_info "Creating TrailBase Updater"
cat >/usr/local/bin/trailbase-update <<'UPDATEEOF'
#!/usr/bin/env sh
set -eu
BIN="/opt/trailbase/trail"
REPO="https://github.com/trailbaseio/trailbase"

case "$(uname -m)" in
  x86_64) ARCH="x86_64" ;;
  aarch64 | arm64) ARCH="aarch64" ;;
  *) printf 'Unsupported architecture: %s\n' "$(uname -m)" >&2; exit 1 ;;
esac

requested="${1:-latest}"
if [ "${requested}" = "latest" ]; then
  latest_url="$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL -o /dev/null -w '%{url_effective}' "${REPO}/releases/latest")"
  tag="${latest_url##*/}"
else
  tag="v${requested#v}"
fi
case "${tag}" in
  v[0-9]*.[0-9]*.[0-9]*) ;;
  *)
    printf 'Unexpected TrailBase release tag: %s\n' "${tag}" >&2
    exit 1
    ;;
esac

ASSET="trailbase_${tag}_${ARCH}_linux.zip"
workdir="$(mktemp -d)"
# Staged/backup live next to BIN so the swap is a same-filesystem rename.
# The EXIT trap removes the workdir and any unswapped staged binary; a
# backup is removed only once the new binary is running or the old one
# is back in place, and is kept (with a diagnostic) if recovery fails.
staged="${BIN}.tmp.$$"
backup="${BIN}.bak.$$"
cleanup() {
  rm -rf "${workdir}"
  rm -f "${staged}"
}
trap cleanup EXIT

# Serialize overlapping update runs (pattern from install/kyojin-install.sh):
# a second run must bail out before it stops the service, otherwise both
# runs could stop/swap/start against each other and leave the running
# service on the first binary while the disk holds the second.
# No stderr redirection on the exec: with no command it would redirect
# stderr for the whole updater, hiding the lock-refusal message below
# and every recovery diagnostic after it.
exec 9>/var/lock/trailbase-update.lock || exec 9>/tmp/trailbase-update.lock
if ! flock -n 9; then
  printf 'Another trailbase-update is already running; aborting.\n' >&2
  exit 1
fi

# Bounded readiness probe: Type=simple reports active before TrailBase
# finishes initialization, so a successful systemctl start job alone
# does not prove the new binary works. --max-time is always >= 1 (0
# disables curl's timeout); the budget is rechecked before each probe.
wait_ready() {
  _ready_deadline=$(( $(date +%s) + 30 ))
  while [ "$(date +%s)" -lt "${_ready_deadline}" ]; do
    _remaining=$(( _ready_deadline - $(date +%s) ))
    if [ "${_remaining}" -le 0 ]; then
      break
    fi
    _poll_timeout=3
    if [ "${_remaining}" -lt "${_poll_timeout}" ]; then
      _poll_timeout="${_remaining}"
    fi
    if systemctl is-active --quiet trailbase && curl -fs --connect-timeout 2 --max-time "${_poll_timeout}" http://127.0.0.1:4000/api/healthcheck >/dev/null 2>&1; then
      return 0
    fi
    _remaining=$(( _ready_deadline - $(date +%s) ))
    if [ "${_remaining}" -le 0 ]; then
      break
    fi
    if [ "${_remaining}" -lt 2 ]; then
      sleep "${_remaining}"
    else
      sleep 2
    fi
  done
  return 1
}
printf 'Updating TrailBase to %s...\n' "${tag}"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${workdir}/${ASSET}" \
  "${REPO}/releases/download/${tag}/${ASSET}"
unzip -q -o "${workdir}/${ASSET}" -d "${workdir}"
if ! file "${workdir}/trail" | grep -q 'ELF'; then
  printf 'Downloaded trail binary is not an ELF binary; refusing to install.\n' >&2
  exit 1
fi

# Stage on the destination filesystem and retain the previous executable
# BEFORE stopping the service, so stop/swap/start failures are
# recoverable and a failed swap never truncates the running binary.
if ! install -m 0755 "${workdir}/trail" "${staged}"; then
  printf 'Failed to stage the new trail binary next to %s; aborting update.\n' "${BIN}" >&2
  exit 1
fi
have_backup=0
if [ -f "${BIN}" ]; then
  if ! cp -p "${BIN}" "${backup}"; then
    printf 'Failed to back up the current trail binary to %s; aborting update.\n' "${backup}" >&2
    rm -f "${backup}"
    exit 1
  fi
  have_backup=1
fi

if ! systemctl stop trailbase; then
  printf 'Failed to stop trailbase before update; previous binary left in place.\n' >&2
  rm -f "${backup}"
  if ! systemctl start trailbase; then
    printf 'Warning: trailbase did not restart after the failed stop; check journalctl -u trailbase.\n' >&2
  fi
  exit 1
fi

if ! mv "${staged}" "${BIN}"; then
  printf 'Failed to install the new trail binary; restarting the previous version.\n' >&2
  rm -f "${backup}"
  if ! systemctl start trailbase; then
    printf 'Warning: trailbase did not restart after the failed swap; check journalctl -u trailbase.\n' >&2
  fi
  exit 1
fi

if ! systemctl start trailbase || ! wait_ready; then
  printf 'Failed to start trailbase after update (or it never became ready); restoring the previous binary.\n' >&2
  systemctl stop trailbase || true
  if [ "${have_backup}" = "0" ]; then
    printf 'No previous binary was backed up, so nothing can be restored; backup retained where present. Check journalctl -u trailbase.\n' >&2
    exit 1
  fi
  if ! mv "${backup}" "${BIN}"; then
    printf 'Failed to restore the previous binary; backup kept at %s. Restoring a binary does not roll back database migrations. Check journalctl -u trailbase.\n' "${backup}" >&2
    exit 1
  fi
  have_backup=0
  if ! systemctl start trailbase || ! wait_ready; then
    printf 'Previous binary restored but trailbase failed to start; check journalctl -u trailbase. Note: restoring the binary does not roll back database migrations.\n' >&2
    exit 1
  fi
  printf 'Previous trailbase binary restored and service restarted. Note: restoring the binary does not roll back database migrations the new version may have applied; check journalctl -u trailbase.\n' >&2
  exit 1
fi

# New binary verified ready: only now is the rollback copy discarded.
rm -f "${backup}"
printf 'TrailBase updated to %s.\n' "${tag}"
UPDATEEOF
chmod 0755 /usr/local/bin/trailbase-update
msg_ok "Created TrailBase Updater"

# Admin bootstrap (offline, before the service starts). admin list on a
# fresh depot initializes the depot and creates the default
# admin@localhost user; change-email/change-password then set the
# operator credentials without needing the HTTP server. Verified against
# v0.37.7: user add is not used (it fails on a fresh depot because the
# default admin already exists by the time it runs).
msg_info "Bootstrapping Admin User"
runuser -u trailbase -- "$TRAILBASE_BIN" --depot="$TRAILBASE_DEPOT" admin list >/dev/null
# The double-dash terminates TrailBase (clap) option parsing: a leading-hyphen email
# or password (e.g. -admin@example.com, --example-password-123) would
# otherwise be parsed as an option and bootstrap would fail. The
# runuser double-dash above only terminates runuser's own option parsing.
if [[ "$var_admin_email" != "admin@localhost" ]]; then
  runuser -u trailbase -- "$TRAILBASE_BIN" --depot="$TRAILBASE_DEPOT" \
    user change-email -- admin@localhost "$var_admin_email" >/dev/null
fi
runuser -u trailbase -- "$TRAILBASE_BIN" --depot="$TRAILBASE_DEPOT" \
  user change-password -- "$var_admin_email" "$VAR_ADMIN_PASSWORD" >/dev/null
msg_ok "Bootstrapped Admin User"

if [[ "$admin_password_generated" -eq 1 ]]; then
  _old_umask="$(umask)"
  umask 077
  printf '%s\n' "$VAR_ADMIN_PASSWORD" >"$TRAILBASE_PASSWORD_FILE"
  umask "$_old_umask"
  chmod 0600 "$TRAILBASE_PASSWORD_FILE"
  chown root:trailbase "$TRAILBASE_PASSWORD_FILE"
  msg_info "Generated admin password stored in ${TRAILBASE_PASSWORD_FILE} (0600); retrieve it with: cat ${TRAILBASE_PASSWORD_FILE}"
fi
unset VAR_ADMIN_PASSWORD

msg_info "Creating Service"
{
  cat <<EOF
[Unit]
Description=TrailBase single-executable backend (SQLite)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=trailbase
Group=trailbase
WorkingDirectory=${TRAILBASE_HOME}
ExecStart=${TRAILBASE_BIN} --depot=${TRAILBASE_DEPOT} run --address=0.0.0.0:4000
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
CapabilityBoundingSet=
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
ReadWritePaths=${TRAILBASE_HOME}
EOF
  if [[ -n "$TRAILBASE_PUBLIC_URL" ]]; then
    # systemd expands % specifiers in Environment=; a literal % (e.g.
    # https://example.com/app%20name) makes the assignment fail and the
    # service silently loses PUBLIC_URL. Escape % as %% for the unit.
    _public_url_unit="${TRAILBASE_PUBLIC_URL//\%/%%}"
    printf 'Environment=PUBLIC_URL=%s\n' "$_public_url_unit"
  fi
  cat <<'EOF'

[Install]
WantedBy=multi-user.target
EOF
} >/etc/systemd/system/trailbase.service
$STD systemctl daemon-reload
$STD systemctl enable --now trailbase ||
  msg_warn "TrailBase service installed but failed to start; check journalctl -u trailbase."
msg_ok "Created Service"

msg_info "Waiting for TrailBase"
# Bounded overall budget (~30s): --max-time caps every request (and never
# exceeds the remaining budget), so a server that accepts a connection
# but never answers cannot hang the install before its final cleanup.
health_deadline=$((SECONDS + 30))
trailbase_responding=0
while ((SECONDS < health_deadline)); do
  remaining=$((health_deadline - SECONDS))
  # Clock may reach the deadline between the guard and this read:
  # remaining <= 0 must stop polling -- --max-time 0 disables curl's
  # transfer timeout and could hang a silent server indefinitely.
  if ((remaining <= 0)); then
    break
  fi
  poll_timeout=5
  if ((remaining < poll_timeout)); then
    poll_timeout=$remaining
  fi
  if curl -fs --connect-timeout 2 --max-time "$poll_timeout" http://127.0.0.1:4000/api/healthcheck >/dev/null 2>&1; then
    trailbase_responding=1
    break
  fi
  remaining=$((health_deadline - SECONDS))
  if ((remaining <= 0)); then
    break
  fi
  if ((remaining < 2)); then
    sleep "$remaining"
  else
    sleep 2
  fi
done
if ((trailbase_responding)); then
  msg_ok "TrailBase Is Responding"
else
  msg_warn "TrailBase did not answer on http://127.0.0.1:4000/api/healthcheck within ~30 seconds; check journalctl -u trailbase."
fi

motd_ssh
customize
cleanup_lxc

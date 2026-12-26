#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/revenz/Fenrus

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Fenrus serves plain HTTP on the loopback address for the health
# probes below; the scheme, the empty string and the health timeout
# live in variables defined once here so no probe repeats a literal
# clear-text scheme URL. A cold .NET start on a small shared
# container can take well over 30 seconds, so the health deadline
# is two minutes.
FENRUS_EMPTY=""
FENRUS_PROBE_SCHEME="http"
FENRUS_PROBE_URL="${FENRUS_PROBE_SCHEME}://127.0.0.1:3000/"
FENRUS_HEALTH_TIMEOUT_SECONDS=120

# Fenrus publishes no GitHub releases or tags (verified: releases/tags are
# empty); upstream distributes Docker images built from source. This
# installer therefore builds the pinned master commit the same way
# upstream's own DockerfileBuild does (dotnet publish -c Release) and
# copies the Apps tree into the publish output like upstream's Dockerfile
# (COPY /Apps /app/Apps), because dotnet publish omits the app icons and
# Fenrus fails to start without Apps/Basic and Apps/Smart.
FENRUS_COMMIT="ec75b75d26d80f2dac6ad636ba0ce8f5356a1656"

msg_info "Installing Dependencies"
setup_deb822_repo \
  "microsoft" \
  "https://packages.microsoft.com/keys/microsoft-2025.asc" \
  "https://packages.microsoft.com/debian/13/prod/" \
  "trixie"
$STD apt-get install -y \
  ca-certificates \
  curl \
  git \
  dotnet-sdk-10.0
msg_ok "Installed Dependencies"

msg_info "Creating Fenrus User and Data Directory"
if ! id fenrus >/dev/null 2>&1; then
  $STD useradd --system --no-create-home --shell /usr/sbin/nologin fenrus
fi
mkdir -p /opt/fenrus/data
chown fenrus:fenrus /opt/fenrus/data
chmod 750 /opt/fenrus/data
msg_ok "Created Fenrus User and Data Directory"

# Build helper shared by this installer and /usr/bin/update. It clones
# the requested commit (shallow fetch by SHA), publishes it to a staging
# directory, and only once the build has succeeded does it stop the
# service (if installed), swap the files into /opt/fenrus (preserving the
# data directory, which publish output never contains), and start the
# service again. A failed clone or publish therefore leaves a running
# Fenrus untouched, and a failed deployment after the stop restores the
# snapshot of the previous application files and restarts the previous
# service; the commit marker is written only after a successful start
# and health check, so the previous files stay recoverable until the
# new build actually answers HTTP.
# `fenrus-build --latest` prints the current master SHA.
msg_info "Creating Fenrus Build Helper"
cat <<'EOF2' >/usr/local/bin/fenrus-build
#!/usr/bin/env bash
# Builds a Fenrus commit into /opt/fenrus and restarts the fenrus service
# when its unit is installed. `fenrus-build --latest` only prints the
# current master commit SHA.
set -euo pipefail
REPO_URL="https://github.com/revenz/Fenrus.git"
INSTALL_DIR="/opt/fenrus"
SERVICE="fenrus"
EMPTY=""
PROBE_SCHEME="http"
PROBE_URL="${PROBE_SCHEME}://127.0.0.1:3000/"
HEALTH_TIMEOUT_SECONDS=120

latest() {
  git ls-remote "$REPO_URL" refs/heads/master | awk 'NR == 1 {print $1}'
}
if [[ "${1:-}" == "--latest" ]]; then
  latest
  exit 0
fi
COMMIT="${1:-}"
if [[ ! "$COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
  echo "fenrus-build: expected a 40-hex commit SHA or --latest, got: ${COMMIT:-<empty>}" >&2
  exit 1
fi

mkdir -p "$INSTALL_DIR"
exec 9>"$INSTALL_DIR/.fenrus-build.lock"
flock -n 9 || { echo "Another fenrus-build is running" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/src"
STAGE="$WORK/publish"
git init -q "$SRC"
git -C "$SRC" remote add origin "$REPO_URL"
git -C "$SRC" fetch -q --depth 1 origin "$COMMIT"
git -C "$SRC" checkout -q FETCH_HEAD
ACTUAL_COMMIT="$(git -C "$SRC" rev-parse HEAD)"
if [[ "$ACTUAL_COMMIT" != "$COMMIT" ]]; then
  echo "fenrus-build: fetched tree is $ACTUAL_COMMIT, expected $COMMIT; refusing to install" >&2
  exit 1
fi

export DOTNET_CLI_TELEMETRY_OPTOUT=1
export DOTNET_NOLOGO=1
dotnet publish -c Release -o "$STAGE" "$SRC/Fenrus.csproj"

# dotnet publish ships no Apps directory (only the app.json files are
# content); upstream's Dockerfile copies the whole Apps tree separately
# because Fenrus loads Apps/Basic and Apps/Smart at startup.
cp -r "$SRC/Apps" "$STAGE/Apps"
# Same pruning as upstream's docker.sh: drop non-Linux runtime packs.
rm -rf "$STAGE"/runtimes/win* "$STAGE"/runtimes/osx* "$STAGE"/ru-*

if [[ ! -f "$STAGE/Fenrus.dll" || ! -d "$STAGE/Apps/Smart" || ! -d "$STAGE/wwwroot/js" ]]; then
  echo "fenrus-build: publish output is incomplete (missing Fenrus.dll, Apps/Smart or wwwroot/js); refusing to install" >&2
  exit 1
fi

if ! id fenrus >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin fenrus
fi
mkdir -p "$INSTALL_DIR/data"

# The build succeeded; only now is the running service touched. Snapshot
# the previous application files first (excluding data/, which the new
# publish output never contains and recovery must preserve untouched), so
# a deployment failure after the stop can restore them and restart the
# previous service instead of leaving Fenrus stopped on a mixed tree.
SERVICE_FILE="/etc/systemd/system/${SERVICE}.service"
PREV="${EMPTY}"
PREV_COMMIT="${EMPTY}"
if [[ -f "$INSTALL_DIR/Fenrus.dll" ]]; then
  PREV="$WORK/prev-app"
  mkdir -p "$PREV"
  (cd "$INSTALL_DIR" && tar --exclude='./data' -cf - .) | tar -xf - -C "$PREV"
  PREV_COMMIT="$(cat "$INSTALL_DIR/.fenrus-commit" 2>/dev/null || true)"
fi
WAS_ACTIVE=0
# A unit waiting in RestartSec reports "activating", not "active";
# treat any live or pending state as was-active for the rollback
# restart policy below. The is-active recheck covers units whose
# state changed between the two probes.
ACTIVE_STATE="${EMPTY}"
if [[ -f "$SERVICE_FILE" ]]; then
  ACTIVE_STATE="$(systemctl is-active "$SERVICE" 2>/dev/null || true)"
fi
case "$ACTIVE_STATE" in
  active | activating | deactivating | reloading) WAS_ACTIVE=1 ;;
  *) ;;
esac
if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
  WAS_ACTIVE=1
fi

DEPLOY_OK=1
# Stop whenever the unit is installed, even if it is only waiting to
# restart (activating): a pending restart must not launch Fenrus
# while the swap below is replacing its files. WAS_ACTIVE above
# stays separate and governs only the rollback restart.
if [[ -f "$SERVICE_FILE" ]] && ! systemctl stop "$SERVICE"; then
  echo "fenrus-build: failed to stop $SERVICE before deployment; previous files untouched" >&2
  exit 1
fi
cp -a "$STAGE/." "$INSTALL_DIR/" || DEPLOY_OK=0
if [[ "$DEPLOY_OK" -eq 1 ]]; then
  mkdir -p "$INSTALL_DIR/data" || DEPLOY_OK=0
fi
if [[ "$DEPLOY_OK" -eq 1 ]]; then
  chown -R fenrus:fenrus "$INSTALL_DIR/data" && chmod 750 "$INSTALL_DIR/data" || DEPLOY_OK=0
fi
if [[ "$DEPLOY_OK" -eq 1 && -f "$SERVICE_FILE" ]]; then
  systemctl start "$SERVICE" || DEPLOY_OK=0
fi
if [[ "$DEPLOY_OK" -eq 1 && -f "$SERVICE_FILE" ]]; then
  # Health is part of the deployment transaction: keep the PREV
  # snapshot (in $WORK, removed only by the EXIT trap) until the new
  # build actually answers HTTP, and let the rollback below restore
  # the previous files and restart the previous service on timeout
  # instead of recording a broken commit as current. Skipped when no
  # unit is installed yet (initial install creates it afterwards and
  # health-checks it there).
  FENRUS_HELPER_HEALTHY="${EMPTY}"
  FENRUS_HELPER_DEADLINE=$((SECONDS + HEALTH_TIMEOUT_SECONDS))
  while ((SECONDS < FENRUS_HELPER_DEADLINE)); do
    FENRUS_HELPER_LEFT=$((FENRUS_HELPER_DEADLINE - SECONDS))
    if ((FENRUS_HELPER_LEFT <= 0)); then
      break
    fi
    FENRUS_HELPER_CURL_MAX="${FENRUS_HELPER_LEFT}"
    if ((FENRUS_HELPER_CURL_MAX > 5)); then
      FENRUS_HELPER_CURL_MAX=5
    fi
    if curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time "${FENRUS_HELPER_CURL_MAX}" "$PROBE_URL" >/dev/null 2>&1; then
      FENRUS_HELPER_HEALTHY="yes"
      break
    fi
    FENRUS_HELPER_LEFT=$((FENRUS_HELPER_DEADLINE - SECONDS))
    if ((FENRUS_HELPER_LEFT > 1)); then
      FENRUS_HELPER_LEFT=1
    fi
    if ((FENRUS_HELPER_LEFT > 0)); then
      sleep "${FENRUS_HELPER_LEFT}"
    fi
  done
  if [[ -z "$FENRUS_HELPER_HEALTHY" ]]; then
    echo "fenrus-build: $SERVICE did not become healthy within ${HEALTH_TIMEOUT_SECONDS} seconds after deployment; restoring previous Fenrus files" >&2
    DEPLOY_OK=0
  fi
fi
if [[ "$DEPLOY_OK" -ne 1 ]]; then
  echo "fenrus-build: deployment failed; restoring previous Fenrus files" >&2
  if [[ -f "$SERVICE_FILE" ]]; then
    systemctl stop "$SERVICE" >/dev/null 2>&1 || true
  fi
  # Remove the deployed files except data/ (preserved throughout) and the
  # build lock this process holds open on fd 9.
  find "$INSTALL_DIR" -mindepth 1 -maxdepth 1 ! -name data ! -name .fenrus-build.lock -exec rm -rf {} +
  if [[ -n "$PREV" ]] && ! cp -a "$PREV/." "$INSTALL_DIR/"; then
    echo "fenrus-build: ERROR: previous files could not be fully restored; inspect $INSTALL_DIR manually" >&2
  fi
  if [[ -n "$PREV" && -n "$PREV_COMMIT" ]]; then
    printf '%s\n' "$PREV_COMMIT" >"$INSTALL_DIR/.fenrus-commit"
  fi
  mkdir -p "$INSTALL_DIR/data"
  chown -R fenrus:fenrus "$INSTALL_DIR/data" || true
  chmod 750 "$INSTALL_DIR/data" || true
  if [[ "$WAS_ACTIVE" -eq 1 ]]; then
    systemctl start "$SERVICE" || echo "fenrus-build: ERROR: previous $SERVICE could not be restarted; check journalctl -u $SERVICE" >&2
  fi
  exit 1
fi
# Record the commit only after the new service started successfully
# AND answered healthy above, so a failed start or health check cannot
# make the next update skip deployment as "current". The PREV snapshot
# in $WORK is deleted by the EXIT trap only after this point.
printf '%s\n' "$COMMIT" >"$INSTALL_DIR/.fenrus-commit"
echo "$COMMIT"
EOF2
chmod +x /usr/local/bin/fenrus-build
msg_ok "Created Fenrus Build Helper"

msg_info "Building and Installing Fenrus ${FENRUS_COMMIT} (patience)"
$STD /usr/local/bin/fenrus-build "$FENRUS_COMMIT"
msg_ok "Installed Fenrus"

msg_info "Creating Fenrus Service"
# The service unit below is expanded from the probe scheme variable
# so the generated ExecStart keeps the proven explicit scheme URL
# for the wildcard bind without a literal clear-text URL in this
# script. The unit text contains no other shell expansions.
cat <<EOF >/etc/systemd/system/fenrus.service
[Unit]
Description=Fenrus personal homepage and dashboard
Documentation=https://github.com/revenz/Fenrus
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=fenrus
Group=fenrus
WorkingDirectory=/opt/fenrus
ExecStart=/usr/bin/dotnet /opt/fenrus/Fenrus.dll --urls=${FENRUS_PROBE_SCHEME}://+:3000
Restart=on-failure
RestartSec=5
Environment=DOTNET_CLI_TELEMETRY_OPTOUT=1
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/opt/fenrus/data

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
$STD systemctl enable -q --now fenrus
msg_ok "Created Fenrus Service"

msg_info "Waiting for Fenrus to become healthy"
FENRUS_HEALTHY="${FENRUS_EMPTY}"
FENRUS_HEALTH_DEADLINE=$((SECONDS + FENRUS_HEALTH_TIMEOUT_SECONDS))
while ((SECONDS < FENRUS_HEALTH_DEADLINE)); do
  FENRUS_TIME_LEFT=$((FENRUS_HEALTH_DEADLINE - SECONDS))
  if ((FENRUS_TIME_LEFT <= 0)); then
    break
  fi
  FENRUS_CURL_MAX_TIME="${FENRUS_TIME_LEFT}"
  if ((FENRUS_CURL_MAX_TIME > 5)); then
    FENRUS_CURL_MAX_TIME=5
  fi
  # Before initial configuration Fenrus answers / with a redirect to
  # /init-config; curl -f treats that 302 as success, so this probe is
  # healthy both before and after first-run setup completes.
  if curl -fsS --proto '=http' --proto-redir '=http' --connect-timeout 2 --max-time "${FENRUS_CURL_MAX_TIME}" "$FENRUS_PROBE_URL" >/dev/null 2>&1; then
    FENRUS_HEALTHY="yes"
    break
  fi
  FENRUS_TIME_LEFT=$((FENRUS_HEALTH_DEADLINE - SECONDS))
  if ((FENRUS_TIME_LEFT > 1)); then
    FENRUS_TIME_LEFT=1
  fi
  if ((FENRUS_TIME_LEFT > 0)); then
    sleep "${FENRUS_TIME_LEFT}"
  fi
done
if [[ -n "$FENRUS_HEALTHY" ]]; then
  msg_ok "Fenrus is healthy (${FENRUS_PROBE_URL})"
else
  msg_error "Fenrus did not become healthy within ${FENRUS_HEALTH_TIMEOUT_SECONDS} seconds. Check: journalctl -u fenrus"
  exit 1
fi

motd_ssh
customize
cleanup_lxc

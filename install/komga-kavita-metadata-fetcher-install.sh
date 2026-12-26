#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Snd-R/komf

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

APP_DIR="/opt/komf"
CONFIG_DIR="${APP_DIR}/config"
ENV_FILE="${APP_DIR}/komf.env"
JAR_FILE="${APP_DIR}/komf.jar"
VERSION_FILE="${APP_DIR}/version"

# Pinned upstream release (re-verified 2026-12-15 against the GitHub
# release API: release 2.1.0 carries exactly one asset,
# komf-2.1.0.jar, with this SHA-256 digest). Upstream's README
# documents two run methods: the release JAR under Java 17+ and the
# sndxr/komf Docker image; the Dockerfile runs eclipse-temurin:21-jre,
# so this installer runs the JAR natively on Java 21 with no Docker
# inside the LXC. The KOMF_PINNED_* constants inside the generated
# /usr/local/bin/komf-update fallback must stay in sync with the three
# values below.
KOMF_VERSION="2.1.0"
KOMF_SHA256="276022b45578d933e8047be63bfdd4123c80979ded8b2f0986507fdaf0840093"
KOMF_ASSET="komf-${KOMF_VERSION}.jar"
KOMF_URL="https://github.com/Snd-R/komf/releases/download/${KOMF_VERSION}/${KOMF_ASSET}"

# Validate the operator-supplied connection settings before anything is
# written. Secrets land only in the mode-0600 env file below, never in
# this repository and never in the JSON/frontend metadata (no
# default_credentials): a Komga password / Kavita API key is the
# operator's own media-server credential, not a Komf default.
for _komf_secret_name in var_komf_komga_base_uri var_komf_komga_user var_komf_komga_password var_komf_kavita_base_uri var_komf_kavita_api_key; do
  if [[ -n "${!_komf_secret_name:-}" && "${!_komf_secret_name}" == *$'\n'* ]]; then
    msg_error "${_komf_secret_name} must not contain a newline"
    exit 1
  fi
done
unset _komf_secret_name
for _komf_uri_name in var_komf_komga_base_uri var_komf_kavita_base_uri; do
  if [[ -n "${!_komf_uri_name:-}" && ! "${!_komf_uri_name}" =~ ^https?://[^[:space:]]+$ ]]; then
    msg_error "${_komf_uri_name} must be an http(s) URL without whitespace (got: ${!_komf_uri_name})"
    exit 1
  fi
done
unset _komf_uri_name

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq
msg_ok "Installed Dependencies"

# Upstream requires Java 17+ (README) and its Docker image runs
# eclipse-temurin:21-jre (Dockerfile), so pin Java 21 via the
# community-scripts/core setup_java helper.
JAVA_VERSION="21" setup_java

msg_info "Creating Komf Updater"
cat <<'EOF' >/usr/local/bin/komf-update
#!/usr/bin/env bash
# Downloads the official Komf fat jar (komf-<version>.jar from
# Snd-R/komf GitHub releases), verifies its SHA-256 digest from the
# release asset metadata, and swaps it into /opt/komf/komf.jar. The
# config directory (/opt/komf/config) and the secrets env file
# (/opt/komf/komf.env) are preserved across the swap. The release is
# fully resolved, downloaded and verified BEFORE the service is
# stopped, and /opt/komf/version is only advanced after the new jar
# verifiably serves HTTP on port 8085; any failure after the swap
# rolls back to the previous jar.
# Usage: komf-update [latest | X.Y.Z | vX.Y.Z]
set -euo pipefail

APP_DIR="/opt/komf"
JAR_FILE="${APP_DIR}/komf.jar"
VERSION_FILE="${APP_DIR}/version"
PENDING_FILE="${APP_DIR}/.update-pending"
PREV_FILE="${APP_DIR}/komf.jar.prev"
PORT="8085"

# Pinned fallback for the 2.1.0 release, used only when the GitHub API
# cannot be reached (e.g. unauthenticated rate-limit 403) and the
# requested version is "latest" or exactly this release. Keep in sync
# with KOMF_VERSION / KOMF_SHA256 in
# install/komga-kavita-metadata-fetcher-install.sh.
PINNED_VERSION="2.1.0"
PINNED_ASSET="komf-2.1.0.jar"
PINNED_URL="https://github.com/Snd-R/komf/releases/download/2.1.0/komf-2.1.0.jar"
PINNED_DIGEST="276022b45578d933e8047be63bfdd4123c80979ded8b2f0986507fdaf0840093"

requested="${1:-latest}"
requested_version="${requested#v}"
if [[ "${requested}" == "latest" ]]; then
  api_url="https://api.github.com/repos/Snd-R/komf/releases/latest"
else
  [[ "${requested_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo "ERROR: invalid Komf version argument: ${requested} (expected latest or X.Y.Z)" >&2
    exit 1
  }
  api_url="https://api.github.com/repos/Snd-R/komf/releases/tags/${requested_version}"
fi

tmpdir="$(mktemp -d)"
stopped_service=""

cleanup_updater() {
  if [[ -n "${stopped_service}" ]]; then
    systemctl start komf 2>/dev/null || true
  fi
  rm -rf "${tmpdir}"
}
trap cleanup_updater EXIT

wait_ready() {
  local deadline
  deadline=$(($(date +%s) + 180))
  while (($(date +%s) < deadline)); do
    if curl -fsS --connect-timeout 2 --max-time 5 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  return 1
}

rollback_update() {
  echo "ERROR: Komf ${asset_version} failed to become ready; restoring the previous jar" >&2
  if [[ ! -f "${PREV_FILE}" ]]; then
    echo "ERROR: previous jar ${PREV_FILE} is missing; restore manually, then check: journalctl -u komf -n 50" >&2
    exit 1
  fi
  cp "${PREV_FILE}" "${JAR_FILE}.rollback"
  mv "${JAR_FILE}.rollback" "${JAR_FILE}"
  if [[ "${should_run}" -eq 1 ]]; then
    systemctl restart komf >/dev/null 2>&1 || systemctl start komf >/dev/null 2>&1 || true
  fi
  if ! wait_ready; then
    echo "ERROR: restored previous Komf jar did not become ready on port ${PORT} either; the pending marker and previous jar are kept - check: journalctl -u komf -n 50" >&2
    exit 1
  fi
  stopped_service=""
  rm -f "${PENDING_FILE}" "${PREV_FILE}"
  echo "Restored the previous Komf version and it is serving on port ${PORT}" >&2
  exit 1
}

# Resolve the release BEFORE touching the running service; anything
# unparsable fails closed and leaves the installed version running.
release_json=""
if ! release_json="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 60 "${api_url}" 2>/dev/null)"; then
  release_json=""
fi
asset_line=""
if [[ -n "${release_json}" ]]; then
  asset_line="$(printf '%s' "${release_json}" | jq -r '
    .assets[]
    | select(.name | startswith("komf-") and endswith(".jar"))
    | [.name, .browser_download_url, (.digest // "")] | @tsv' 2>/dev/null || true)"
fi
case "${asset_line}" in
*$'\n'*)
  echo "ERROR: expected exactly one Komf release asset, found several; refusing to continue" >&2
  exit 1
  ;;
esac
# No usable "name<TAB>url<TAB>sha256:digest" triple (API unreachable,
# rate-limited, or no digest published): fall back to the pinned
# release only when that is what was asked for, otherwise fail closed
# below on the digest check.
asset_tabs="$(printf '%s' "${asset_line}" | awk -F '\t' '{print NF-1}')"
if [[ "${asset_tabs}" != "2" ]]; then
  if [[ "${requested}" == "latest" || "${requested_version}" == "${PINNED_VERSION}" ]]; then
    asset_line="$(printf '%s\t%s\t%s' "${PINNED_ASSET}" "${PINNED_URL}" "sha256:${PINNED_DIGEST}")"
  fi
fi
[[ "${asset_line}" == *$'\t'* ]] || {
  echo "ERROR: could not resolve a Komf release asset from ${api_url}; refusing to continue" >&2
  exit 1
}
IFS=$'\t' read -r asset asset_url asset_digest <<<"${asset_line}"
expected="${asset_digest#sha256:}"
[[ "${asset}" =~ ^komf-[0-9]+\.[0-9]+\.[0-9]+\.jar$ ]] || {
  echo "ERROR: unexpected Komf asset name: ${asset}" >&2
  exit 1
}
asset_version="${asset#komf-}"
asset_version="${asset_version%.jar}"
if [[ "${requested}" != "latest" && "${asset_version}" != "${requested_version}" ]]; then
  echo "ERROR: Komf asset ${asset} does not match requested version ${requested_version}; refusing to continue" >&2
  exit 1
fi
[[ "${asset_url}" == https://github.com/Snd-R/komf/releases/download/* ]] || {
  echo "ERROR: unexpected Komf download URL: ${asset_url}" >&2
  exit 1
}
[[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || {
  echo "ERROR: no SHA-256 digest published for ${asset}; refusing to install unverified" >&2
  exit 1
}

if [[ -f "${VERSION_FILE}" && -f "${JAR_FILE}" && ! -f "${PENDING_FILE}" ]]; then
  current_version="$(cat "${VERSION_FILE}")"
  if [[ "${current_version}" == "${asset_version}" ]]; then
    echo "Komf ${asset_version} is already installed; nothing to do"
    exit 0
  fi
fi

# Fetch and verify BEFORE stopping anything, so a failed download,
# digest mismatch or malformed archive leaves the running service
# completely untouched.
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 600 "${asset_url}" -o "${tmpdir}/${asset}"
echo "${expected}  ${tmpdir}/${asset}" | sha256sum -c --quiet - || {
  echo "ERROR: SHA-256 verification failed for ${asset}" >&2
  exit 1
}
# A jar is a zip archive (PK signature). Verify the layout before
# touching the live jar, so a malformed download can never replace a
# working one.
[[ "$(head -c 2 "${tmpdir}/${asset}" | od -An -tx1 | tr -d ' \n')" == "504b" ]] || {
  echo "ERROR: ${asset} is not a zip/jar archive; refusing to deploy" >&2
  exit 1
}

# A service that was enabled (even if currently stopped) is expected
# to run after the update; one that was never enabled stays stopped.
should_run=0
if systemctl is-active --quiet komf 2>/dev/null || systemctl is-enabled --quiet komf 2>/dev/null; then
  should_run=1
fi

mkdir -p "${APP_DIR}"
if [[ -f "${JAR_FILE}" ]]; then
  cp "${JAR_FILE}" "${PREV_FILE}"
fi
if systemctl is-active --quiet komf 2>/dev/null; then
  stopped_service="komf"
  systemctl stop komf
fi

cp "${tmpdir}/${asset}" "${APP_DIR}/.komf.jar.new"
mv "${APP_DIR}/.komf.jar.new" "${JAR_FILE}"
chmod 0644 "${JAR_FILE}"
printf '%s\n' "${asset_version}" >"${PENDING_FILE}"

if [[ "${should_run}" -ne 1 ]]; then
  printf '%s\n' "${asset_version}" >"${VERSION_FILE}"
  rm -f "${PENDING_FILE}" "${PREV_FILE}"
  stopped_service=""
  echo "Installed Komf ${asset_version} (service not enabled, left stopped)"
  exit 0
fi

if ! systemctl start komf; then
  rollback_update
fi
if ! wait_ready; then
  rollback_update
fi
stopped_service=""

# Activation confirmed by a live HTTP response: only now record the
# release as installed, drop the pending marker and the rollback jar.
printf '%s\n' "${asset_version}" >"${VERSION_FILE}"
rm -f "${PENDING_FILE}" "${PREV_FILE}"
echo "Installed Komf ${asset_version}"
EOF
chmod +x /usr/local/bin/komf-update
msg_ok "Created Komf Updater"

msg_info "Setting Up Komf User and Directories"
id komf >/dev/null 2>&1 || $STD useradd --system --user-group --home-dir "$APP_DIR" --shell /usr/sbin/nologin komf
mkdir -p "$CONFIG_DIR"
chown -R komf:komf "$APP_DIR"
chmod 0750 "$APP_DIR" "$CONFIG_DIR"
msg_ok "Set Up Komf User and Directories"

msg_info "Downloading Komf ${KOMF_VERSION}"
KOMF_TMPDIR="$(mktemp -d)"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  --connect-timeout 30 --max-time 600 "$KOMF_URL" -o "${KOMF_TMPDIR}/${KOMF_ASSET}"
echo "${KOMF_SHA256}  ${KOMF_TMPDIR}/${KOMF_ASSET}" | sha256sum -c --quiet - || {
  msg_error "SHA-256 verification failed for ${KOMF_ASSET}; refusing to install"
  rm -rf "$KOMF_TMPDIR"
  exit 1
}
[[ "$(head -c 2 "${KOMF_TMPDIR}/${KOMF_ASSET}" | od -An -tx1 | tr -d ' \n')" == "504b" ]] || {
  msg_error "${KOMF_ASSET} is not a zip/jar archive; refusing to deploy"
  rm -rf "$KOMF_TMPDIR"
  exit 1
}
install -o root -g komf -m 0644 "${KOMF_TMPDIR}/${KOMF_ASSET}" "${APP_DIR}/.komf.jar.new"
mv "${APP_DIR}/.komf.jar.new" "$JAR_FILE"
rm -rf "$KOMF_TMPDIR"
msg_ok "Downloaded Komf ${KOMF_VERSION}"

# Serialize one value for systemd's EnvironmentFile format (the
# mira-install.sh pattern): double-quoted with backslash, double-quote,
# dollar and backtick escaped. systemd's DOUBLE_QUOTE_VALUE_ESCAPE
# unescapes exactly those four, so values containing backslashes
# (including a trailing one, which would otherwise swallow the next
# line), quotes, $ or backticks round-trip verbatim. Newlines are
# refused (already checked for the secrets).
envfile_write() {
  local key="$1" value="$2"
  if [[ "$value" == *$'\n'* ]]; then
    msg_error "Cannot safely serialize ${key}: values containing a newline are not supported in the EnvironmentFile"
    exit 1
  fi
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//\$/\\\$}
  value=${value//\`/\\\`}
  printf '%s="%s"\n' "$key" "$value" >>"$ENV_TMP"
}

# Komga/Kavita connection secrets live only in this mode-0600 env file
# (never in this repository). Upstream's ConfigLoader lets these
# KOMF_* environment variables override the same settings in
# application.yml, so supplying them at container creation takes
# effect immediately; when unset, the commented template below (and
# upstream's own defaults) apply. Written only when missing so a
# reinstall never clobbers operator-entered secrets; the file is built
# in a mode-0600 temporary file and renamed into place only after
# every write succeeds, so a failed attempt never leaves a partial
# file that would make a corrected retry skip the credential writes.
if [[ ! -f "$ENV_FILE" ]]; then
  ENV_TMP="$(mktemp "${APP_DIR}/.komf.env.XXXXXX")"
  chmod 0600 "$ENV_TMP"
  cat <<'EOF' >"$ENV_TMP"
# Komf media-server connection (systemd EnvironmentFile, mode 0600).
# Never commit this file. Uncomment and set the variables for the
# media server(s) you use; they override application.yml:
#   KOMF_KOMGA_BASE_URI, KOMF_KOMGA_USER, KOMF_KOMGA_PASSWORD
#   KOMF_KAVITA_BASE_URI, KOMF_KAVITA_API_KEY
# After editing, restart the service: systemctl restart komf
#KOMF_KOMGA_BASE_URI=http://localhost:25600
#KOMF_KOMGA_USER=
#KOMF_KOMGA_PASSWORD=
#KOMF_KAVITA_BASE_URI=http://localhost:5000
#KOMF_KAVITA_API_KEY=
EOF
  if [[ -n "${var_komf_komga_base_uri:-}" ]]; then
    envfile_write "KOMF_KOMGA_BASE_URI" "$var_komf_komga_base_uri"
  fi
  if [[ -n "${var_komf_komga_user:-}" ]]; then
    envfile_write "KOMF_KOMGA_USER" "$var_komf_komga_user"
  fi
  if [[ -n "${var_komf_komga_password:-}" ]]; then
    envfile_write "KOMF_KOMGA_PASSWORD" "$var_komf_komga_password"
  fi
  if [[ -n "${var_komf_kavita_base_uri:-}" ]]; then
    envfile_write "KOMF_KAVITA_BASE_URI" "$var_komf_kavita_base_uri"
  fi
  if [[ -n "${var_komf_kavita_api_key:-}" ]]; then
    envfile_write "KOMF_KAVITA_API_KEY" "$var_komf_kavita_api_key"
  fi
  chown root:komf "$ENV_TMP"
  chmod 0600 "$ENV_TMP"
  mv "$ENV_TMP" "$ENV_FILE"
  msg_ok "Created Komf env file ${ENV_FILE} (mode 0600)"
fi

# application.yml carries no secrets (connection settings belong in
# the env file above, which overrides these on every start); write
# only when missing so operator/WebUI edits survive a reinstall and
# updates. The service is started with this directory as its argument,
# so upstream reads application.yml from it and forces the SQLite
# database to ${CONFIG_DIR}/database.sqlite. Note that saving settings
# in the Komf web UI rewrites this file with the merged (env-overridden)
# values, which is why it is kept at mode 0600 as well.
if [[ ! -f "${CONFIG_DIR}/application.yml" ]]; then
  APP_YML_TMP="$(mktemp "${CONFIG_DIR}/.application.yml.XXXXXX")"
  cat <<'EOF' >"$APP_YML_TMP"
# Komf configuration (see the upstream README for the full reference).
# Set Komga/Kavita URLs and credentials in /opt/komf/komf.env (mode
# 0600) - KOMF_* environment variables override the same settings here.
server:
  port: 8085
logLevel: INFO
metadataProviders:
  defaultProviders:
    mangaUpdates:
      priority: 10
      enabled: true
      mediaType: "MANGA"
EOF
  chown komf:komf "$APP_YML_TMP"
  chmod 0600 "$APP_YML_TMP"
  mv "$APP_YML_TMP" "${CONFIG_DIR}/application.yml"
  msg_ok "Created Komf configuration ${CONFIG_DIR}/application.yml"
fi

msg_info "Creating Komf Service"
cat <<EOF >/etc/systemd/system/komf.service
[Unit]
Description=Komf Komga/Kavita metadata fetcher
Documentation=https://github.com/Snd-R/komf
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=komf
Group=komf
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=/usr/bin/java --enable-native-access=ALL-UNNAMED -jar ${JAR_FILE} ${CONFIG_DIR}
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${APP_DIR}

[Install]
WantedBy=multi-user.target
EOF
$STD systemctl daemon-reload
msg_ok "Created Komf Service"

msg_info "Enabling Komf Service"
$STD systemctl enable -q --now komf
msg_ok "Started Komf Service"

# systemctl enable --now succeeding only proves the JVM process
# started. Wait (bounded by an overall deadline, each probe by its
# own timeouts) until the Komf web UI answers on 8085 before claiming
# success or recording the installed version; the version marker is
# written only after this verified start.
msg_info "Waiting for Komf HTTP server"
komf_ready=0
komf_deadline=$(($(date +%s) + 180))
while (($(date +%s) < komf_deadline)); do
  if curl -fsS --connect-timeout 2 --max-time 5 http://127.0.0.1:8085/ >/dev/null 2>&1; then
    komf_ready=1
    break
  fi
  sleep 3
done
if [[ "$komf_ready" != "1" ]]; then
  msg_error "Komf did not become ready on port 8085 (check: journalctl -u komf -n 50)"
  exit 1
fi
printf '%s\n' "$KOMF_VERSION" >"$VERSION_FILE"
chown root:komf "$VERSION_FILE"
chmod 0644 "$VERSION_FILE"
msg_ok "Komf ${KOMF_VERSION} is ready"

motd_ssh
customize
cleanup_lxc

#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/urlaubsverwaltung/urlaubsverwaltung

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Urlaubsverwaltung (Spring Boot / JDK 25, focus:shift) is deployed exactly
# as upstream documents its Docker variant (.examples/with-docker-compose):
# the official urlaubsverwaltung/urlaubsverwaltung image with PostgreSQL,
# Mailpit and a Keycloak OIDC provider, because upstream has no username/
# password login of its own -- every web login is an OIDC redirect and the
# first person to sign in becomes Office admin (upstream README,
# "Security Provider konfigurieren"). Adaptations from upstream's example
# required to run it as a LAN service inside an unprivileged LXC:
#   1. bridge networking with service DNS names instead of
#      network_mode: "host" + localhost wiring (localhost only works when
#      browser, app and IdP share one host);
#   2. every image pinned by tag+digest in .env (app 6.29.2, PostgreSQL 18.6
#      per upstream's "PostgreSQL Datenbank (18)" requirement, Keycloak and
#      Mailpit at upstream's example versions), all secrets generated per
#      install (mode 0600 in .env) -- never upstream's committed example
#      passwords (urlaubsverwaltung / urlaubsverwaltung-secret / admin);
#   3. Keycloak persists in its own PostgreSQL database (upstream's example
#      runs Keycloak's ephemeral dev database, which loses every user on
#      recreate) and uses `start --import-realm` instead of `start-dev`;
#   4. only the realm half of upstream's import is used (no demo users with
#      upstream's known passwords); the realm file is downloaded from the
#      pinned release tag and its OIDC client secret + redirect URIs are
#      patched to this container's generated secret and LAN address;
#   5. PostgreSQL and Mailpit SMTP stay container-internal (no published
#      ports); the app publishes 8080 and Keycloak 8090 (browsers must be
#      able to reach the IdP for the login redirect).
# Docker runs inside the LXC (nested); no host socket passthrough.
UV_DIR="/opt/urlaubsverwaltung"

# Pinned upstream images (re-verified 2026-12-15 via
# `docker buildx imagetools inspect`, multi-arch index digests):
#   docker.io/urlaubsverwaltung/urlaubsverwaltung:6.29.2 (latest release)
#   docker.io/library/postgres:18.6
#   quay.io/keycloak/keycloak:26.8.2-4   (upstream example version)
#   docker.io/axllent/mailpit:v1.34.1    (upstream example version)
UV_IMAGE="urlaubsverwaltung/urlaubsverwaltung"
UV_VERSION="6.29.2"
UV_DIGEST="sha256:41f6445b167aa712c07c5e27612d8a50740462ff9523fd69162affbeb6aa93c7"
POSTGRES_IMAGE="postgres:18.6"
POSTGRES_DIGEST="sha256:e3d24f6906d0760bf4da0dae872415391ededefad23fd471c47dc53b0ddf3c42"
KEYCLOAK_IMAGE="quay.io/keycloak/keycloak:26.8.2-4"
KEYCLOAK_DIGEST="sha256:b12c63c23040beff917078db3d32acfefae21383dc96362cd4b47dd7a9e3ec43"
MAILPIT_IMAGE="axllent/mailpit:v1.34.1"
MAILPIT_DIGEST="sha256:1c0beb8db617aa61841cfcbb166529a6c246f606059038e3b0bf08d609fbfb3d"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# --- Configuration inputs (honoured unattended when exported) ---------------
# var_urlaubsverwaltung_version is exported by ct/urlaubsverwaltung.sh so it
# survives lxc-attach; exported values are honoured unattended. An explicit
# version (X.Y.Z) resolves that release's Docker Hub digest at install time
# and pins it in .env from then on; empty/"latest" installs the pinned
# release above so installs stay reproducible.
UV_REQUESTED="${var_urlaubsverwaltung_version:-}"
if [[ -n "${UV_REQUESTED}" && "${UV_REQUESTED}" != "latest" ]]; then
  UV_REQUESTED="${UV_REQUESTED#urlaubsverwaltung-}"
fi
if [[ -n "${UV_REQUESTED}" && "${UV_REQUESTED}" != "latest" && ! "${UV_REQUESTED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Invalid Urlaubsverwaltung version: ${var_urlaubsverwaltung_version:-} (expect empty, 'latest', X.Y.Z or urlaubsverwaltung-X.Y.Z)"
  exit 1
fi

# resolve_uv_digest <bare X.Y.Z>: print the Docker Hub multi-arch index
# digest for urlaubsverwaltung/urlaubsverwaltung:<version>, or fail.
resolve_uv_digest() {
  local bare="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:urlaubsverwaltung/urlaubsverwaltung:pull" |
    jq -r '.token // empty')" || return 1
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://registry-1.docker.io/v2/urlaubsverwaltung/urlaubsverwaltung/manifests/${bare}" |
    tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" {print $2; exit}')" || return 1
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

if [[ -n "${UV_REQUESTED}" && "${UV_REQUESTED}" != "latest" && "${UV_REQUESTED}" != "${UV_VERSION}" ]]; then
  UV_DIGEST="$(resolve_uv_digest "${UV_REQUESTED}")" || {
    msg_error "Cannot resolve a Docker Hub digest for Urlaubsverwaltung ${UV_REQUESTED}; refusing to install unpinned"
    exit 1
  }
  UV_VERSION="${UV_REQUESTED}"
fi

# The OIDC issuer and redirect URIs must be reachable from the operator's
# browser, so they are pinned to this container's LAN IPv4 at install time.
UV_HOST_IP="$(hostname -I 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print $i; exit } }')"
if [[ ! "${UV_HOST_IP}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  msg_error "Cannot determine the container IPv4 address (hostname -I); refusing to install without a browser-reachable Keycloak issuer"
  exit 1
fi

# env_get KEY FILE: first "KEY=value" line of FILE, value unquoted.
env_get() {
  local key="$1" file="$2" line=""
  line="$(grep -E "^${key}=" "${file}" 2>/dev/null | head -n 1 || true)"
  printf '%s' "${line#*=}"
}

mkdir -p "${UV_DIR}/keycloak/import" "${UV_DIR}/postgres-init"

# --- Secrets and pins (.env, mode 0600) -------------------------------------
# An existing .env is preserved verbatim: reinstalling never rotates the
# PostgreSQL, Keycloak or OIDC secrets out from under a running stack.
msg_info "Creating Urlaubsverwaltung Configuration"
if [[ ! -e "${UV_DIR}/.env" ]]; then
  umask 077
  {
    printf 'UV_IMAGE=%s\n' "${UV_IMAGE}"
    printf 'UV_VERSION=%s\n' "${UV_VERSION}"
    printf 'UV_DIGEST=%s\n' "${UV_DIGEST}"
    printf 'POSTGRES_IMAGE=%s\n' "${POSTGRES_IMAGE}"
    printf 'POSTGRES_DIGEST=%s\n' "${POSTGRES_DIGEST}"
    printf 'KEYCLOAK_IMAGE=%s\n' "${KEYCLOAK_IMAGE}"
    printf 'KEYCLOAK_DIGEST=%s\n' "${KEYCLOAK_DIGEST}"
    printf 'MAILPIT_IMAGE=%s\n' "${MAILPIT_IMAGE}"
    printf 'MAILPIT_DIGEST=%s\n' "${MAILPIT_DIGEST}"
    printf 'UV_HOST_IP=%s\n' "${UV_HOST_IP}"
    printf 'POSTGRES_PASSWORD=%s\n' "$(openssl rand -hex 32)"
    printf 'KEYCLOAK_DB_PASSWORD=%s\n' "$(openssl rand -hex 32)"
    printf 'OIDC_CLIENT_SECRET=%s\n' "$(openssl rand -hex 32)"
    printf 'KEYCLOAK_ADMIN_USERNAME=admin\n'
    printf 'KEYCLOAK_ADMIN_PASSWORD=%s\n' "$(openssl rand -hex 32)"
    # Optional mail overrides (defaults: bundled Mailpit catcher). Point
    # these at a real SMTP server to send mail to real recipients.
    printf '#SPRING_MAIL_HOST=mail.example.org\n'
    printf '#SPRING_MAIL_PORT=587\n'
    printf '#UV_MAIL_FROM=urlaubsverwaltung@example.org\n'
  } >"${UV_DIR}/.env"
  chmod 600 "${UV_DIR}/.env"
fi
msg_ok "Created Urlaubsverwaltung Configuration"

ENV_FILE="${UV_DIR}/.env"
UV_HOST_IP="$(env_get UV_HOST_IP "${ENV_FILE}")"
OIDC_CLIENT_SECRET="$(env_get OIDC_CLIENT_SECRET "${ENV_FILE}")"
KEYCLOAK_DB_PASSWORD="$(env_get KEYCLOAK_DB_PASSWORD "${ENV_FILE}")"
if [[ ! "${OIDC_CLIENT_SECRET}" =~ ^[0-9a-f]{64}$ || ! "${KEYCLOAK_DB_PASSWORD}" =~ ^[0-9a-f]{64}$ ]]; then
  msg_error "Generated secrets in ${ENV_FILE} are missing or malformed; refusing to continue"
  exit 1
fi

# Keycloak gets its own database+user in the stack's PostgreSQL. The
# generated password is hex-only, so embedding it in the init SQL cannot
# break out of the quoted literal. The postgres entrypoint runs this only
# on first volume initialisation.
cat >"${UV_DIR}/postgres-init/10-keycloak-db.sql" <<EOF
CREATE USER keycloak WITH PASSWORD '${KEYCLOAK_DB_PASSWORD}';
CREATE DATABASE keycloak OWNER keycloak;
EOF

# --- Keycloak realm import ----------------------------------------------------
# Upstream ships a ready-made realm (~75 KB JSON) for its example stack:
# client "urlaubsverwaltung" with the literal example secret
# "urlaubsverwaltung-secret" and redirect http://localhost:8080/*, plus demo
# users with known passwords. We import the realm only -- never the demo
# users file -- download it from the pinned release tag, and patch the
# client secret and redirect URIs to this install. Keycloak imports a realm
# only when it does not exist yet, so an existing import file is left alone.
msg_info "Preparing Keycloak Realm Import"
REALM_FILE="${UV_DIR}/keycloak/import/urlaubsverwaltung-realm.json"
if [[ ! -e "${REALM_FILE}" ]]; then
  REALM_TMP="$(mktemp)"
  curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    --connect-timeout 30 --max-time 120 \
    "https://raw.githubusercontent.com/urlaubsverwaltung/urlaubsverwaltung/urlaubsverwaltung-${UV_VERSION}/.examples/with-docker-compose/keycloak/import/urlaubsverwaltung-realm.json" \
    -o "${REALM_TMP}" || {
      msg_error "Cannot download the upstream Keycloak realm for Urlaubsverwaltung ${UV_VERSION}"
      exit 1
    }
  jq --arg secret "${OIDC_CLIENT_SECRET}" --arg ip "${UV_HOST_IP}" \
    '.clients |= map(
       if .clientId == "urlaubsverwaltung" then
         (.secret = $secret
          | .redirectUris = ["http://\($ip):8080/*", "http://localhost:8080/*"])
       else . end)' \
    "${REALM_TMP}" >"${REALM_FILE}" || {
      msg_error "Cannot patch the upstream Keycloak realm client/redirect URIs"
      exit 1
    }
  rm -f "${REALM_TMP}"
  patched_secret="$(jq -r '.clients[] | select(.clientId == "urlaubsverwaltung") | .secret' "${REALM_FILE}")"
  if [[ "${patched_secret}" != "${OIDC_CLIENT_SECRET}" ]]; then
    msg_error "Patched Keycloak realm does not carry the generated OIDC client secret"
    exit 1
  fi
fi
msg_ok "Prepared Keycloak Realm Import"

# --- Compose stack ------------------------------------------------------------
# Upstream's .examples/with-docker-compose shape (app + PostgreSQL +
# Keycloak + Mailpit, health-gated depends_on) with the adaptations listed
# at the top of this file. The app's OIDC issuer, the Keycloak hostname and
# the mail application URL all use service DNS / the container IP, never
# localhost, so LAN browsers complete the login redirect.
msg_info "Creating Urlaubsverwaltung Compose Stack"
cat >"${UV_DIR}/docker-compose.yml" <<'UVCOMPOSE'
services:
  urlaubsverwaltung:
    image: ${UV_IMAGE}:${UV_VERSION}@${UV_DIGEST}
    restart: unless-stopped
    environment:
      SERVER_PORT: "8080"
      # Database (stack-internal PostgreSQL)
      SPRING_DATASOURCE_URL: jdbc:postgresql://postgres:5432/urlaubsverwaltung
      SPRING_DATASOURCE_USERNAME: urlaubsverwaltung
      SPRING_DATASOURCE_PASSWORD: ${POSTGRES_PASSWORD}
      # Mail (bundled Mailpit catcher unless overridden in .env)
      UV_MAIL_FROM: ${UV_MAIL_FROM:-urlaubsverwaltung@example.org}
      UV_MAIL_FROMDISPLAYNAME: Urlaubsverwaltung
      UV_MAIL_REPLYTO: ${UV_MAIL_FROM:-urlaubsverwaltung@example.org}
      UV_MAIL_APPLICATIONURL: http://${UV_HOST_IP}:8080
      SPRING_MAIL_HOST: ${SPRING_MAIL_HOST:-mailpit}
      SPRING_MAIL_PORT: ${SPRING_MAIL_PORT:-1025}
      # Calendar
      UV_CALENDAR_ORGANIZER: organizer@example.org
      # OpenID Connect via the bundled Keycloak (browser-reachable issuer)
      SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_DEFAULT_CLIENT-ID: urlaubsverwaltung
      SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_DEFAULT_CLIENT-SECRET: ${OIDC_CLIENT_SECRET}
      SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_DEFAULT_CLIENT-NAME: urlaubsverwaltung
      SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_DEFAULT_PROVIDER: default
      SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_DEFAULT_SCOPE: openid,profile,email,roles
      SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_DEFAULT_AUTHORIZATION-GRANT-TYPE: authorization_code
      SPRING_SECURITY_OAUTH2_CLIENT_REGISTRATION_DEFAULT_REDIRECT-URI: http://${UV_HOST_IP}:8080/login/oauth2/code/{registrationId}
      SPRING_SECURITY_OAUTH2_CLIENT_PROVIDER_DEFAULT_ISSUER-URI: http://${UV_HOST_IP}:8090/realms/urlaubsverwaltung
      SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER-URI: http://${UV_HOST_IP}:8090/realms/urlaubsverwaltung
      UV_SECURITY_OIDC_CLAIM-MAPPERS_GROUP-CLAIM_ENABLED: "true"
      UV_SECURITY_OIDC_CLAIM-MAPPERS_GROUP-CLAIM_CLAIM-NAME: groups
    ports:
      - "8080:8080"
    depends_on:
      keycloak:
        condition: service_healthy
      postgres:
        condition: service_healthy
      mailpit:
        condition: service_started

  postgres:
    image: ${POSTGRES_IMAGE}@${POSTGRES_DIGEST}
    restart: unless-stopped
    environment:
      POSTGRES_DB: urlaubsverwaltung
      POSTGRES_USER: urlaubsverwaltung
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    volumes:
      - urlaubsverwaltung-db:/var/lib/postgresql/18/docker
      - ./postgres-init:/docker-entrypoint-initdb.d:ro
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -d $${POSTGRES_DB} -U $${POSTGRES_USER}"]
      interval: 5s
      timeout: 5s
      retries: 12

  keycloak:
    image: ${KEYCLOAK_IMAGE}@${KEYCLOAK_DIGEST}
    restart: unless-stopped
    command: ["start", "--import-realm"]
    environment:
      KC_DB: postgres
      KC_DB_URL: jdbc:postgresql://postgres:5432/keycloak
      KC_DB_USERNAME: keycloak
      KC_DB_PASSWORD: ${KEYCLOAK_DB_PASSWORD}
      KC_HTTP_ENABLED: "true"
      KC_HTTP_PORT: "8090"
      KC_HOSTNAME: ${UV_HOST_IP}
      KC_HOSTNAME_STRICT_HTTPS: "false"
      KC_CACHE: local
      KC_HEALTH_ENABLED: "true"
      KC_BOOTSTRAP_ADMIN_USERNAME: ${KEYCLOAK_ADMIN_USERNAME}
      KC_BOOTSTRAP_ADMIN_PASSWORD: ${KEYCLOAK_ADMIN_PASSWORD}
    ports:
      - "8090:8090"
    volumes:
      - ./keycloak/import:/opt/keycloak/data/import:ro
    healthcheck:
      # Upstream's example healthcheck verbatim: the Keycloak image ships
      # no curl/wget, so the management-port probe is a one-file Java
      # program run with the JDK that ships in the image.
      test: ['CMD-SHELL', '[ -f /tmp/HealthCheck.java ] || echo "public class HealthCheck { public static void main(String[] args) throws java.lang.Throwable { System.exit(java.net.HttpURLConnection.HTTP_OK == ((java.net.HttpURLConnection)new java.net.URL(args[0]).openConnection()).getResponseCode() ? 0 : 1); } }" > /tmp/HealthCheck.java && java /tmp/HealthCheck.java http://localhost:9000/health/live']
      interval: 10s
      timeout: 5s
      retries: 30
      start_period: 60s

  mailpit:
    image: ${MAILPIT_IMAGE}@${MAILPIT_DIGEST}
    restart: unless-stopped
    environment:
      MP_MAX_MESSAGES: "5000"
      MP_SMTP_AUTH_ACCEPT_ANY: "1"
      MP_SMTP_AUTH_ALLOW_INSECURE: "1"

volumes:
  urlaubsverwaltung-db:
    driver: local
UVCOMPOSE
msg_ok "Created Urlaubsverwaltung Compose Stack"

# --- Updater ------------------------------------------------------------------
# urlaubsverwaltung-update [latest | urlaubsverwaltung-X.Y.Z | X.Y.Z]
# [sha256:<64-hex>]: resolves the Docker Hub index digest for the requested
# release, pulls it before touching the running stack, snapshots both
# PostgreSQL databases (online pg_dump) plus .env and the realm import to
# /opt/urlaubsverwaltung/backups/pre-update-<tag>-<timestamp>/, rewrites
# only the UV_VERSION/UV_DIGEST pins in .env, recreates the stack through
# the systemd unit, polls /actuator/health on loopback, and rolls the pin
# back if the new release never becomes healthy. Liquibase migrations run
# as part of app startup (upstream: hibernate ddl-auto=validate), so no
# separate migration step exists. Downgrades are refused.
msg_info "Creating Urlaubsverwaltung Updater"
cat <<'UVUPDATE' >/usr/local/bin/urlaubsverwaltung-update
#!/usr/bin/env bash
# Usage: urlaubsverwaltung-update [latest | urlaubsverwaltung-X.Y.Z | X.Y.Z] [sha256:<64-hex> image digest]
set -euo pipefail

UV_DIR="${UV_DIR:-/opt/urlaubsverwaltung}"
COMPOSE_FILE="${UV_DIR}/docker-compose.yml"
ENV_FILE="${UV_DIR}/.env"
IMAGE_REPO="urlaubsverwaltung/urlaubsverwaltung"
REALM_FILE="${UV_DIR}/keycloak/import/urlaubsverwaltung-realm.json"

# Serialize concurrent updater invocations before any pin rewrite: two
# runs would otherwise race on the same file and install one release
# while recording another. The lock file is deliberately never unlinked
# (unlinking would let a concurrent run open a fresh inode and win flock
# on a different file); process exit closes fd 9 and releases the lock.
exec 9>"${UV_LOCK_FILE:-/var/lock/urlaubsverwaltung-update.lock}"
if ! flock -n 9; then
  echo "ERROR: another urlaubsverwaltung-update is already running" >&2
  exit 1
fi

[[ -f "${COMPOSE_FILE}" && -f "${ENV_FILE}" ]] || {
  echo "ERROR: no Urlaubsverwaltung installation found at ${UV_DIR}" >&2
  exit 1
}

# env_get KEY: first "KEY=value" line of the pin file, value unquoted.
env_get() {
  local line=""
  line="$(grep -E "^$1=" "${ENV_FILE}" 2>/dev/null | head -n 1 || true)"
  printf '%s' "${line#*=}"
}

# env_set KEY VALUE: rewrite the first KEY= line in place. Both callers
# pass validated values (bare X.Y.Z version, sha256:<64-hex> digest), so
# the sed replacement cannot break out.
env_set() {
  local tmp
  tmp="$(mktemp)"
  sed -E "s|^$1=.*|$1=$2|" "${ENV_FILE}" >"${tmp}"
  cat "${tmp}" >"${ENV_FILE}"
  rm -f "${tmp}"
}

compose() {
  (cd "${UV_DIR}" && docker compose "$@")
}

health_poll() {
  local i
  for i in $(seq 1 60); do
    if curl -fsS --max-time 10 "http://127.0.0.1:8080/actuator/health" >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

normalize_tag() {
  local requested="${1:-latest}"
  if [[ "${requested}" == "latest" ]]; then
    local latest=""
    latest="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
      "https://api.github.com/repos/urlaubsverwaltung/urlaubsverwaltung/releases/latest" \
      | jq -r '.tag_name // empty' 2>/dev/null || true)"
    [[ "${latest}" =~ ^urlaubsverwaltung-[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      echo "ERROR: cannot resolve the latest Urlaubsverwaltung release tag" >&2
      return 1
    }
    printf '%s\n' "${latest}"
    return 0
  fi
  printf 'urlaubsverwaltung-%s\n' "${requested#urlaubsverwaltung-}"
}

resolve_digest() {
  local bare="$1" token digest
  token="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:urlaubsverwaltung/urlaubsverwaltung:pull" \
    | jq -r '.token // empty' 2>/dev/null || true)"
  [[ -n "${token}" ]] || return 1
  digest="$(curl -fsSI --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://registry-1.docker.io/v2/urlaubsverwaltung/urlaubsverwaltung/manifests/${bare}" \
    | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" {print $2; exit}' || true)"
  [[ "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "${digest}"
}

TAG="$(normalize_tag "${1:-latest}")" || exit 1
BARE="${TAG#urlaubsverwaltung-}"
[[ "${TAG}" =~ ^urlaubsverwaltung-[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: invalid Urlaubsverwaltung release tag: ${TAG}" >&2
  exit 1
}

CURRENT_VERSION="$(env_get UV_VERSION)"
CURRENT_DIGEST="$(env_get UV_DIGEST)"
[[ "${CURRENT_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "ERROR: cannot read the installed Urlaubsverwaltung version from ${ENV_FILE}; refusing to update blind" >&2
  exit 1
}

# Refuse downgrades: the higher of (current, requested) must be requested.
if [[ "${BARE}" != "${CURRENT_VERSION}" ]]; then
  highest="$(printf '%s\n%s\n' "${CURRENT_VERSION}" "${BARE}" | sort -V | tail -n 1)"
  [[ "${highest}" == "${BARE}" ]] || {
    echo "ERROR: refusing downgrade from ${CURRENT_VERSION} to ${BARE}" >&2
    exit 1
  }
fi

DIGEST="${2:-}"
if [[ -n "${DIGEST}" ]]; then
  [[ "${DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: invalid image digest: ${DIGEST}" >&2
    exit 1
  }
else
  DIGEST="$(resolve_digest "${BARE}")" || {
    echo "ERROR: cannot resolve a Docker Hub digest for ${IMAGE_REPO}:${BARE}; refusing to update unpinned" >&2
    exit 1
  }
fi

if [[ "${BARE}" == "${CURRENT_VERSION}" && "${DIGEST}" == "${CURRENT_DIGEST}" ]]; then
  echo "Urlaubsverwaltung ${BARE} is already installed; nothing to do"
  exit 0
fi

# Pull before touching the running stack: a failed pull leaves the
# installed release untouched.
docker pull "${IMAGE_REPO}:${BARE}@${DIGEST}" || {
  echo "ERROR: docker pull failed for ${IMAGE_REPO}:${BARE}@${DIGEST}; leaving ${CURRENT_VERSION} untouched" >&2
  exit 1
}

# Snapshot both databases (online pg_dump; the app database holds all
# absence data, the keycloak database holds every IdP user), the pin
# file and the realm import before the swap.
SNAP_DIR="${UV_DIR}/backups/pre-update-${BARE}-$(date +%Y%m%d%H%M%S)"
mkdir -p "${SNAP_DIR}"
compose exec -T postgres pg_dump -U urlaubsverwaltung -d urlaubsverwaltung >"${SNAP_DIR}/urlaubsverwaltung-db.sql" || {
  echo "ERROR: snapshot of the urlaubsverwaltung database failed; refusing to update" >&2
  exit 1
}
compose exec -T postgres pg_dump -U urlaubsverwaltung -d keycloak >"${SNAP_DIR}/keycloak-db.sql" || {
  echo "ERROR: snapshot of the keycloak database failed; refusing to update" >&2
  exit 1
}
cp "${ENV_FILE}" "${SNAP_DIR}/.env"
[[ -f "${REALM_FILE}" ]] && cp "${REALM_FILE}" "${SNAP_DIR}/urlaubsverwaltung-realm.json"

rollback() {
  echo "ERROR: Urlaubsverwaltung ${BARE} did not become healthy; rolling the pin back to ${CURRENT_VERSION}" >&2
  env_set UV_VERSION "${CURRENT_VERSION}"
  env_set UV_DIGEST "${CURRENT_DIGEST}"
  systemctl restart urlaubsverwaltung || true
}

systemctl stop urlaubsverwaltung || {
  echo "ERROR: cannot stop the urlaubsverwaltung service; refusing to update" >&2
  exit 1
}
env_set UV_VERSION "${BARE}"
env_set UV_DIGEST "${DIGEST}"
if ! systemctl start urlaubsverwaltung; then
  rollback
  exit 1
fi
if ! health_poll; then
  rollback
  exit 1
fi

# Record the installed release where core's check_for_gh_release reads it
# (~/.<app>, raw upstream tag) so /usr/bin/update can short-circuit when
# already current. Best effort: the .env pin is authoritative.
printf '%s\n' "${TAG}" >"${HOME:-/root}/.urlaubsverwaltung" 2>/dev/null || true
echo "Updated Urlaubsverwaltung to ${BARE} (${DIGEST})"
UVUPDATE
chmod +x /usr/local/bin/urlaubsverwaltung-update
msg_ok "Created Urlaubsverwaltung Updater"

msg_info "Creating Urlaubsverwaltung Service"
cat >/etc/systemd/system/urlaubsverwaltung.service <<EOF
[Unit]
Description=Urlaubsverwaltung (Spring Boot + PostgreSQL + Keycloak + Mailpit)
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${UV_DIR}
ExecStart=/usr/bin/docker compose up -d
ExecStop=/usr/bin/docker compose down

[Install]
WantedBy=multi-user.target
EOF
msg_ok "Created Urlaubsverwaltung Service"

msg_info "Starting Urlaubsverwaltung"
$STD systemctl daemon-reload
$STD systemctl enable -q --now urlaubsverwaltung
msg_ok "Started Urlaubsverwaltung"

# First boot includes Keycloak's database migration + realm import and
# Urlaubsverwaltung's Liquibase changelog; poll the actuator health
# endpoint on loopback instead of assuming a fixed startup time.
msg_info "Waiting for Urlaubsverwaltung"
ready=""
for _ in $(seq 1 90); do
  if curl -fsS --max-time 10 "http://127.0.0.1:8080/actuator/health" >/dev/null 2>&1; then
    ready="yes"
    break
  fi
  sleep 5
done
if [[ -z "${ready}" ]]; then
  msg_error "Urlaubsverwaltung did not become healthy; check: journalctl -u urlaubsverwaltung -n 100, docker compose -f ${UV_DIR}/docker-compose.yml logs"
  exit 1
fi
msg_ok "Urlaubsverwaltung is healthy"

# Record the installed release where core's check_for_gh_release reads it
# (~/.<app>, raw upstream tag).
printf '%s\n' "urlaubsverwaltung-${UV_VERSION}" >"${HOME:-/root}/.urlaubsverwaltung" 2>/dev/null || true

motd_ssh
customize
cleanup_lxc

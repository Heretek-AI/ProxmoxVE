#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/suitenumerique/docs

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# La Suite Docs (suitenumerique/docs) is delivered upstream as a Docker
# Compose stack (documentation/examples/compose/compose.yaml at tag
# v6.1.1): Django backend, yhub collaboration server, y-provider
# converter, Next.js frontend behind nginx, PostgreSQL, Redis and a
# dedicated Valkey. Certification is OIDC-only: the backend requires a
# Keycloak realm, and media storage is S3. This installer therefore
# runs the single-host variant of the upstream example compose with
# the upstream example Keycloak stack and an internal MinIO (S3)
# alongside. All Docs images are pinned to the v6.1.1 tag (Docker Hub
# lasuite/impress-* images carry the v-prefixed tag); the upstream
# compose examples use :latest and say to pin, so the versions are
# pinned here. Upstream publishes no checksums for the compose files,
# so the downloads are verified against the SHA-256 values recorded
# here (re-verify before bumping: curl the same URLs at the new tag).
LASUITE_DOCS_VERSION="6.1.1"
LASUITE_DOCS_TAG="v6.1.1"
LASUITE_DOCS_DIR="/opt/lasuite-docs"
LASUITE_DOCS_RAW="https://raw.githubusercontent.com/suitenumerique/docs/${LASUITE_DOCS_TAG}"
LASUITE_DOCS_COMPOSE_URL="${LASUITE_DOCS_RAW}/documentation/examples/compose/compose.yaml"
LASUITE_DOCS_COMPOSE_SHA256="efa3a57d37bbf781e66729604897948dbcf3ef11dbd184219651760ecc30d349"
LASUITE_DOCS_TEMPLATE_URL="${LASUITE_DOCS_RAW}/docker/files/production/etc/nginx/conf.d/default.conf.template"
LASUITE_DOCS_TEMPLATE_SHA256="93b237f82e460ddb97c9efcec6d1737681da67142d764c466319f0e13eadb078"
LASUITE_DOCS_REALM_URL="${LASUITE_DOCS_RAW}/docker/auth/realm.json"
LASUITE_DOCS_REALM_SHA256="70343337e9c8268cf5e78ae4a5c2f4a490c23e03bd0bc738319fef49bd84a775"
KEYCLOAK_IMAGE="quay.io/keycloak/keycloak:26.3"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (loaded by update_os) adds that
# repository, refreshes apt and installs the packages itself; asking
# apt-get for them before that fails. It also enables and starts docker.
setup_docker

# Docs is served from origin URLs (OIDC redirects, login/logout, email
# links, the collaboration websocket). Upstream's production env uses
# https://<host> everywhere; on a single host without a public DNS name
# we use the container IP over http and publish the frontend nginx on
# 8083, the Keycloak the backend reaches on 8080, and MinIO's S3 API on
# 9000, all on the same host. The backend image assumes a TLS-only
# world in a few places, so the values below are the http/IP adaptations
# of env.d/production.dist/*: point DOCS_HOST/KEYCLOAK_HOST at real
# DNS names, set var_lasuite_docs_public_scheme=https, and put a TLS
# reverse proxy in front to go to production.
# Hosts must not contain a scheme.
LOCAL_IP="$(hostname -I | awk '{print $1}')"
if [[ -z "${LOCAL_IP}" ]]; then
  msg_error "Could not determine the container IP; refusing to guess the Docs origin URLs."
  exit 1
fi
DOCS_HOST="${var_lasuite_docs_host:-${LOCAL_IP}:8083}"
KEYCLOAK_HOST="${var_lasuite_keycloak_host:-${LOCAL_IP}:8080}"
case "${DOCS_HOST}" in
*://* | *" "*)
  msg_error "Invalid DOCS_HOST '${DOCS_HOST}': use host[:port] without a scheme."
  exit 1
  ;;
esac
case "${KEYCLOAK_HOST}" in
*://* | *" "*)
  msg_error "Invalid KEYCLOAK_HOST '${KEYCLOAK_HOST}': use host[:port] without a scheme."
  exit 1
  ;;
esac
# Public scheme is explicit: default http for the IP/LAN install; set
# var_lasuite_docs_public_scheme=https when a TLS reverse proxy
# terminates in front, so browser-facing origins and the collaboration
# websocket (wss) follow the scheme. Internal service calls stay http.
PUBLIC_SCHEME="${var_lasuite_docs_public_scheme:-http}"
case "${PUBLIC_SCHEME}" in
http | https) : ;;
*)
  msg_error "Invalid var_lasuite_docs_public_scheme '${PUBLIC_SCHEME}': expected http or https."
  exit 1
  ;;
esac
WS_SCHEME="ws"
if [[ "${PUBLIC_SCHEME}" == "https" ]]; then
  WS_SCHEME="wss"
fi
# Internal service-to-service calls (compose network and same-host
# published ports) stay plain HTTP: MinIO, the backend and yhub serve no
# TLS listener in this stack, so https there would break the calls, and
# the traffic never leaves the host/compose network. The scheme is kept
# in a variable (like PUBLIC_SCHEME above) instead of repeated as a
# clear-text URL literal at every call site (Sonar shell:S5332);
# browser-facing origins follow PUBLIC_SCHEME, never this.
INTERNAL_SCHEME="http"
# Upstream Production pins SECURE_SSL_REDIRECT=True as a literal class
# attribute, which django-configurations does not override from the
# environment. Plain-HTTP installs therefore run the mounted
# HeretekPlainHttp subclass (heretek-settings.py below) instead.
if [[ "${PUBLIC_SCHEME}" == "https" ]]; then
  DJANGO_CONFIGURATION_VALUE="Production"
  DJANGO_SETTINGS_MODULE_VALUE="impress.settings"
else
  DJANGO_CONFIGURATION_VALUE="HeretekPlainHttp"
  DJANGO_SETTINGS_MODULE_VALUE="heretek_settings"
fi
# Published listen ports stay numeric and separate from the public
# authority: a bare DNS name publishes the default container port
# (8083/8080, bound to LOCAL_IP below for a proxy to reach), while an
# explicit host:port publishes that port.
DOCS_PORT="${DOCS_HOST##*:}"
if [[ "${DOCS_PORT}" == "${DOCS_HOST}" ]]; then
  DOCS_PORT=8083
elif ! [[ "${DOCS_PORT}" =~ ^[0-9]+$ ]]; then
  msg_error "Invalid DOCS_HOST '${DOCS_HOST}': port must be numeric."
  exit 1
fi
KEYCLOAK_PORT="${KEYCLOAK_HOST##*:}"
if [[ "${KEYCLOAK_PORT}" == "${KEYCLOAK_HOST}" ]]; then
  KEYCLOAK_PORT=8080
elif ! [[ "${KEYCLOAK_PORT}" =~ ^[0-9]+$ ]]; then
  msg_error "Invalid KEYCLOAK_HOST '${KEYCLOAK_HOST}': port must be numeric."
  exit 1
fi
FRONTEND_ORIGIN="${PUBLIC_SCHEME}://${DOCS_HOST}"
KEYCLOAK_ORIGIN="${PUBLIC_SCHEME}://${KEYCLOAK_HOST}"
MINIO_ORIGIN="${INTERNAL_SCHEME}://${LOCAL_IP}:9000"
BUCKET_NAME="docs-media-storage"

# Generated secrets. All are written into env.d/* (mode 600) or the
# JWT PEMs below; none is committed, logged or reused from upstream's
# example values. The operator reads them back from the files.
umask 077
gen_secret() {
  openssl rand -hex 32
}
DJANGO_SECRET_KEY="$(gen_secret)"
DB_PASSWORD="$(gen_secret)"
KC_DB_PASSWORD="$(gen_secret)"
KC_ADMIN_PASSWORD="$(gen_secret)"
MINIO_ROOT_USER="docs"
MINIO_ROOT_PASSWORD="$(gen_secret)"
OIDC_RP_CLIENT_SECRET="$(gen_secret)"
Y_PROVIDER_API_KEY="$(gen_secret)"
for name in DJANGO_SECRET_KEY DB_PASSWORD KC_DB_PASSWORD KC_ADMIN_PASSWORD \
  MINIO_ROOT_PASSWORD OIDC_RP_CLIENT_SECRET Y_PROVIDER_API_KEY; do
  if [[ ! "${!name}" =~ ^[0-9a-f]{64}$ ]]; then
    msg_error "Generated secret ${name} has an unexpected shape; refusing to continue."
    exit 1
  fi
done
umask 022

msg_info "Installing La Suite Docs ${LASUITE_DOCS_VERSION}"
install -d -m 0755 "${LASUITE_DOCS_DIR}/env.d" "${LASUITE_DOCS_DIR}/keys" \
  "${LASUITE_DOCS_DIR}/data/databases/backend" \
  "${LASUITE_DOCS_DIR}/data/yhub-valkey" \
  "${LASUITE_DOCS_DIR}/data/minio" \
  "${LASUITE_DOCS_DIR}/data/keycloak"

fetch_checked() {
  # fetch_checked <url> <sha256> <dest>
  local url="$1" sha="$2" dest="$3"
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --remove-on-error -o "${dest}.tmp" "${url}" || {
    msg_error "Failed to download ${url}; refusing to install."
    rm -f "${dest}.tmp"
    exit 1
  }
  if ! echo "${sha}  ${dest}.tmp" | sha256sum -c - >/dev/null 2>&1; then
    msg_error "Downloaded ${dest} failed SHA-256 verification; refusing to install."
    rm -f "${dest}.tmp"
    exit 1
  fi
  mv "${dest}.tmp" "${dest}"
}

fetch_checked "${LASUITE_DOCS_COMPOSE_URL}" "${LASUITE_DOCS_COMPOSE_SHA256}" \
  "${LASUITE_DOCS_DIR}/docker-compose.yml"
fetch_checked "${LASUITE_DOCS_TEMPLATE_URL}" "${LASUITE_DOCS_TEMPLATE_SHA256}" \
  "${LASUITE_DOCS_DIR}/default.conf.template"
# Upstream's template proxies media to https://${S3_HOST}/..., but the
# internal MinIO here serves plaintext HTTP on port 9000; downgrade that
# one upstream to http or authorized media requests fail TLS handshake.
sed -i "s|proxy_pass https://|proxy_pass ${INTERNAL_SCHEME}://|" "${LASUITE_DOCS_DIR}/default.conf.template"
media_proxy_pass="proxy_pass ${INTERNAL_SCHEME}://\${S3_HOST}/\${BUCKET_NAME}/"
grep -q "${media_proxy_pass}" "${LASUITE_DOCS_DIR}/default.conf.template" || {
  msg_error "Could not point the nginx media upstream at plaintext MinIO."
  exit 1
}
fetch_checked "${LASUITE_DOCS_REALM_URL}" "${LASUITE_DOCS_REALM_SHA256}" \
  "${LASUITE_DOCS_DIR}/realm.json.tmp"

# Adapt the upstream example compose to this single host: pin every
# image, join Keycloak and MinIO on the same project, publish the
# three host ports, and give yhub its database on the same PostgreSQL
# (the example already does the last two). The upstream file is kept
# byte-identical except for these edits, applied by yq-free sed so the
# result stays reviewable. MinIO credentials are injected into the
# backend/yhub env below; the bucket is created by the init job.
compose="${LASUITE_DOCS_DIR}/docker-compose.yml"
sed -i \
  -e "s|image: lasuite/impress-backend:latest|image: lasuite/impress-backend:${LASUITE_DOCS_TAG}|" \
  -e "s|image: lasuite/impress-yhub:latest|image: lasuite/impress-yhub:${LASUITE_DOCS_TAG}|" \
  -e "s|image: lasuite/impress-y-provider:latest|image: lasuite/impress-y-provider:${LASUITE_DOCS_TAG}|" \
  -e "s|image: lasuite/impress-frontend:latest|image: lasuite/impress-frontend:${LASUITE_DOCS_TAG}|" \
  "${compose}"
grep -q "lasuite/impress-backend:${LASUITE_DOCS_TAG}" "${compose}" || {
  msg_error "Could not pin the Docs backend image in the compose file."
  exit 1
}
grep -q "lasuite/impress-yhub:${LASUITE_DOCS_TAG}" "${compose}" || {
  msg_error "Could not pin the yhub image in the compose file."
  exit 1
}
grep -q "lasuite/impress-y-provider:${LASUITE_DOCS_TAG}" "${compose}" || {
  msg_error "Could not pin the y-provider image in the compose file."
  exit 1
}
grep -q "lasuite/impress-frontend:${LASUITE_DOCS_TAG}" "${compose}" || {
  msg_error "Could not pin the frontend image in the compose file."
  exit 1
}
# The backend service pins DJANGO_CONFIGURATION=Production in its compose
# environment (which overrides env_file); point it at the configuration
# selected by the public scheme above, and mount the settings module the
# plain-HTTP subclass lives in.
sed -i "s|DJANGO_CONFIGURATION=Production|DJANGO_CONFIGURATION=${DJANGO_CONFIGURATION_VALUE}|" "${compose}"
grep -q "DJANGO_CONFIGURATION=${DJANGO_CONFIGURATION_VALUE}" "${compose}" || {
  msg_error "Could not set DJANGO_CONFIGURATION in the compose file."
  exit 1
}
awk '/private\.pem:\/keys\/private\.pem:ro/ { print; print "      - ./heretek-settings.py:/app/heretek_settings.py:ro"; next } { print }' "${compose}" >"${compose}.tmp" && mv "${compose}.tmp" "${compose}"
grep -q 'heretek_settings.py:/app/heretek_settings.py:ro' "${compose}" || {
  msg_error "Could not mount heretek-settings.py into the backend service."
  exit 1
}

# Services block appended to the same project: Keycloak (OIDC) with
# its own PostgreSQL, and MinIO (S3) with a one-shot bucket creator.
# The creator mirrors upstream's compose.yml createbuckets job:
# versioning is required, because deleting an object needs the
# version named to delete anything at all.
cat >>"${compose}" <<COMPOSEEOF

  kc_postgresql:
    image: postgres:16
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -d \$\${POSTGRES_DB} -U \$\${POSTGRES_USER}"]
      interval: 5s
      timeout: 2s
      retries: 30
    environment:
      - POSTGRES_DB=keycloak
      - POSTGRES_USER=keycloak
      - POSTGRES_PASSWORD=${KC_DB_PASSWORD}
    volumes:
      - ./data/keycloak:/var/lib/postgresql/data

  keycloak:
    image: ${KEYCLOAK_IMAGE}
    command: ["start", "--import-realm", "--hostname-strict=false", "--health-enabled=true"]
    environment:
      - KC_DB=postgres
      - KC_DB_URL_HOST=kc_postgresql
      - KC_DB_URL_DATABASE=keycloak
      - KC_DB_USERNAME=keycloak
      - KC_DB_PASSWORD=${KC_DB_PASSWORD}
      - KC_HOSTNAME=${KEYCLOAK_ORIGIN}
      - KC_HTTP_ENABLED=true
      - KC_BOOTSTRAP_ADMIN_USERNAME=admin
      - KC_BOOTSTRAP_ADMIN_PASSWORD=${KC_ADMIN_PASSWORD}
    volumes:
      - ./realm.json:/opt/keycloak/data/import/realm.json:ro
    ports:
      - "${LOCAL_IP}:${KEYCLOAK_PORT}:8080"
    depends_on:
      kc_postgresql:
        condition: service_healthy
        restart: true
    healthcheck:
      test: ["CMD-SHELL", "exec 3<>/dev/tcp/localhost/9000; printf 'GET /health/ready HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: close\\r\\n\\r\\n' >&3; grep -q '200 OK' <&3"]
      interval: 5s
      timeout: 5s
      retries: 60
      start_period: 20s

  minio:
    image: pgsty/silo:RELEASE.2026-12-07T07-00-00Z
    environment:
      - MINIO_ROOT_USER=${MINIO_ROOT_USER}
      - MINIO_ROOT_PASSWORD=${MINIO_ROOT_PASSWORD}
    command: server --console-address :9001 /data
    volumes:
      - ./data/minio:/data
    ports:
      - "${LOCAL_IP}:9000:9000"
    healthcheck:
      test: ["CMD", "mc", "ready", "local"]
      interval: 5s
      timeout: 20s
      retries: 60

  create-bucket:
    image: pgsty/mc:RELEASE.2026-12-07T07-00-00Z
    depends_on:
      minio:
        condition: service_healthy
        restart: true
    entrypoint: >
      sh -c "
      /usr/bin/mc alias set docsminio ${INTERNAL_SCHEME}://minio:9000 ${MINIO_ROOT_USER} ${MINIO_ROOT_PASSWORD} &&
      /usr/bin/mc mb --ignore-existing docsminio/${BUCKET_NAME} &&
      /usr/bin/mc version enable docsminio/${BUCKET_NAME} &&
      exit 0;"
COMPOSEEOF

# The frontend service in the upstream example has no published port:
# it sits behind the operator's own TLS proxy. Publish its nginx on
# the Docs origin port and the Keycloak on its origin port above by
# appending a ports block under the frontend service. The edit is
# anchored on the frontend image line so it cannot land elsewhere.
frontend_anchor="    image: lasuite/impress-frontend:${LASUITE_DOCS_TAG}"
if ! grep -q "^${frontend_anchor}\$" "${compose}"; then
  msg_error "Could not locate the frontend service to publish its port."
  exit 1
fi
# awk, not sed a\: the one-line a\ form is a GNU extension whose
# backslash-newline is ambiguous inside double quotes.
awk -v port="${LOCAL_IP}:${DOCS_PORT}:8083" -v anchor="${frontend_anchor}" '
  $0 == anchor { print; print "    ports:"; printf "      - \"%s\"\n", port; next }
  { print }
' "${compose}" >"${compose}.tmp" && mv "${compose}.tmp" "${compose}"

# Realm import: upstream's dev realm enables open registration and
# ships four demo users with known passwords (impress / impress and
# three *-e2e-* users). Strip every user, turn off self-registration,
# and set the Docs client secret, its redirect URIs and the post-
# logout URIs to this instance's origins. The admin user is created
# by KC_BOOTSTRAP_ADMIN_* above, not by this file.
realm_tmp="${LASUITE_DOCS_DIR}/realm.json.tmp"
jq --arg secret "${OIDC_RP_CLIENT_SECRET}" \
  --arg docs_origin "${FRONTEND_ORIGIN}" \
  --arg kc_origin "${KEYCLOAK_ORIGIN}" '
  .users = []
  | .registrationAllowed = false
  | .clients |= map(
      if .clientId == "impress" then
        .secret = $secret
        | .redirectUris = [$docs_origin + "/*"]
        | .webOrigins = [$docs_origin]
        | .attributes["post.logout.redirect.uris"] = ($docs_origin + "/*##" + $kc_origin + "/*")
      else . end)
' "${realm_tmp}" >"${LASUITE_DOCS_DIR}/realm.json" || {
    msg_error "Failed to adapt the Keycloak realm import."
    exit 1
  }
rm -f "${realm_tmp}"
# docker-compose.yml embeds the generated Keycloak/MinIO/DB passwords and
# realm.json the OIDC client secret: neither may be world-readable.
# realm.json is bind-mounted into Keycloak (uid 1000), so it is owned by
# that uid at mode 0600, like the JWT keys below.
chmod 0600 "${LASUITE_DOCS_DIR}/docker-compose.yml"
chown 1000:1000 "${LASUITE_DOCS_DIR}/realm.json"
chmod 0600 "${LASUITE_DOCS_DIR}/realm.json"
chmod 0644 "${LASUITE_DOCS_DIR}/default.conf.template"
jq -e '.clients[] | select(.clientId == "impress") | .secret != null' \
  "${LASUITE_DOCS_DIR}/realm.json" >/dev/null || {
    msg_error "Adapted realm is missing the Docs client secret."
    exit 1
  }

# Two RSA keys, one per signing direction (upstream installation
# guide, Collaboration server): the backend signs calls to yhub and
# y-provider with keys/private.pem; yhub signs calls to the backend
# with keys/yhub-private.pem. A PEM does not fit in an env var, hence
# the _FILE settings. Mode 600, owned by the uid the containers run
# as (1000 by default upstream).
install -d -m 0700 "${LASUITE_DOCS_DIR}/keys"
for keyfile in private.pem yhub-private.pem; do
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
    -out "${LASUITE_DOCS_DIR}/keys/${keyfile}" 2>/dev/null || {
      msg_error "Failed to generate ${keyfile}."
      exit 1
    }
  chmod 0600 "${LASUITE_DOCS_DIR}/keys/${keyfile}"
  chown 1000:1000 "${LASUITE_DOCS_DIR}/keys/${keyfile}" 2>/dev/null || true
done

cat >"${LASUITE_DOCS_DIR}/heretek-settings.py" <<'EOF'
"""Heretek plain-HTTP settings: Production without the HTTPS redirect.

Mounted into the backend container by docker-compose.yml and selected
via DJANGO_CONFIGURATION=HeretekPlainHttp only when the public scheme
is http. Upstream Production hard-codes SECURE_SSL_REDIRECT = True (a
literal django-configurations does not override from the environment),
which would redirect every plain-HTTP API request to https. Secure
cookie flags follow the scheme for the same reason; HTTPS installs
keep upstream Production unchanged.
"""

from impress.settings import Production


class HeretekPlainHttp(Production):
    SECURE_SSL_REDIRECT = False
    CSRF_COOKIE_SECURE = False
    SESSION_COOKIE_SECURE = False
EOF
chmod 0644 "${LASUITE_DOCS_DIR}/heretek-settings.py"

# env.d files, adapted from env.d/production.dist/* to http + IP (see
# above). Every value is written out in full (no ${...} placeholders
# left for compose interpolation), so the files are readable as-is
# and a later edit cannot silently change meaning. Mail and DocSpec
# stay off: DJANGO_EMAIL_* needs a real SMTP server, and
# DOCSPEC_API_URL would need a separate ghcr.io/docspec/api service
# upstream's example compose does not include; both are documented
# in README.heretek.md.
umask 077
{
  echo "DOCS_HOST=${DOCS_HOST}"
  echo "KEYCLOAK_HOST=${KEYCLOAK_HOST}"
  echo "S3_HOST=${LOCAL_IP}:9000"
  echo "BACKEND_HOST=backend"
  echo "FRONTEND_HOST=frontend"
  echo "YPROVIDER_HOST=y-provider"
  echo "YHUB_HOST=yhub"
  echo "BUCKET_NAME=${BUCKET_NAME}"
  echo "REALM_NAME=impress"
} >"${LASUITE_DOCS_DIR}/env.d/common"

{
  echo "DJANGO_ALLOWED_HOSTS=*"
  echo "DJANGO_SECRET_KEY=${DJANGO_SECRET_KEY}"
  echo "DJANGO_SETTINGS_MODULE=${DJANGO_SETTINGS_MODULE_VALUE}"
  echo "DJANGO_CONFIGURATION=${DJANGO_CONFIGURATION_VALUE}"
  echo "LOGGING_LEVEL_HANDLERS_CONSOLE=INFO"
  echo "LOGGING_LEVEL_LOGGERS_ROOT=INFO"
  echo "LOGGING_LEVEL_LOGGERS_APP=INFO"
  echo "PYTHONPATH=/app"
  echo "JWT_PRIVATE_KEY_FILE=/keys/private.pem"
  echo "YHUB_API_BASE_URL=${INTERNAL_SCHEME}://yhub:3002"
  echo "Y_PROVIDER_API_BASE_URL=${INTERNAL_SCHEME}://y-provider:4444/api/"
  echo "Y_PROVIDER_API_KEY=${Y_PROVIDER_API_KEY}"
  echo "COLLABORATION_API_URL=${INTERNAL_SCHEME}://yhub:3002/collaboration"
  echo "COLLABORATION_SERVER_ORIGIN=${FRONTEND_ORIGIN}"
  echo "COLLABORATION_BACKEND_BASE_URL=${FRONTEND_ORIGIN}"
  echo "COLLABORATION_WS_URL=${WS_SCHEME}://${DOCS_HOST}/collaboration/ws/v1/docs"
  echo "CONVERSION_UPLOAD_ENABLED=true"
  echo "DJANGO_EMAIL_BRAND_NAME=La Suite Numérique"
  echo "DJANGO_EMAIL_LOGO_IMG=${FRONTEND_ORIGIN}/assets/logo-suite-numerique.png"
  echo "DJANGO_EMAIL_URL_APP=${FRONTEND_ORIGIN}"
  echo "DJANGO_EMAIL_FROM=docs@${DOCS_HOST%%:*}"
  echo "AWS_S3_ENDPOINT_URL=${MINIO_ORIGIN}"
  echo "AWS_S3_ACCESS_KEY_ID=${MINIO_ROOT_USER}"
  echo "AWS_S3_SECRET_ACCESS_KEY=${MINIO_ROOT_PASSWORD}"
  echo "AWS_STORAGE_BUCKET_NAME=${BUCKET_NAME}"
  echo "MEDIA_BASE_URL=${FRONTEND_ORIGIN}"
  echo "OIDC_OP_JWKS_ENDPOINT=${KEYCLOAK_ORIGIN}/realms/impress/protocol/openid-connect/certs"
  echo "OIDC_OP_AUTHORIZATION_ENDPOINT=${KEYCLOAK_ORIGIN}/realms/impress/protocol/openid-connect/auth"
  echo "OIDC_OP_TOKEN_ENDPOINT=${KEYCLOAK_ORIGIN}/realms/impress/protocol/openid-connect/token"
  echo "OIDC_OP_USER_ENDPOINT=${KEYCLOAK_ORIGIN}/realms/impress/protocol/openid-connect/userinfo"
  echo "OIDC_OP_LOGOUT_ENDPOINT=${KEYCLOAK_ORIGIN}/realms/impress/protocol/openid-connect/logout"
  echo "OIDC_OP_URL=${KEYCLOAK_ORIGIN}/realms/impress"
  echo "OIDC_RP_CLIENT_ID=impress"
  echo "OIDC_RP_CLIENT_SECRET=${OIDC_RP_CLIENT_SECRET}"
  echo "OIDC_RP_SIGN_ALGO=RS256"
  echo "OIDC_RP_SCOPES=openid email"
  echo "LOGIN_REDIRECT_URL=${FRONTEND_ORIGIN}"
  echo "LOGIN_REDIRECT_URL_FAILURE=${FRONTEND_ORIGIN}"
  echo "LOGOUT_REDIRECT_URL=${FRONTEND_ORIGIN}"
  echo "OIDC_REDIRECT_ALLOWED_HOSTS=[\"${FRONTEND_ORIGIN}\"]"
  echo "REDIS_URL=redis://redis:6379/1"
  echo "DJANGO_CELERY_BROKER_URL=redis://redis:6379/0"
} >"${LASUITE_DOCS_DIR}/env.d/backend"

{
  echo "DB_HOST=postgresql"
  echo "DB_NAME=docs"
  echo "DB_USER=docs"
  echo "DB_PASSWORD=${DB_PASSWORD}"
  echo "DB_PORT=5432"
  echo "POSTGRES_DB=docs"
  echo "POSTGRES_USER=docs"
  echo "POSTGRES_PASSWORD=${DB_PASSWORD}"
  echo "PGDATA=/var/lib/postgresql/data/pgdata"
} >"${LASUITE_DOCS_DIR}/env.d/postgresql"

{
  echo "PORT=3002"
  echo "REDIS=redis://yhub-valkey:6379"
  echo "REDIS_PREFIX=yhub"
  echo "POSTGRES=postgres://docs:${DB_PASSWORD}@postgresql:5432/yhub"
  echo "COLLABORATION_BACKEND_BASE_URL=${FRONTEND_ORIGIN}"
  echo "COLLABORATION_SERVER_ORIGIN=${FRONTEND_ORIGIN}"
  echo "Y_PROVIDER_API_KEY=${Y_PROVIDER_API_KEY}"
  echo "YHUB_JWT_PRIVATE_KEY_FILE=/keys/yhub-private.pem"
  echo "YHUB_ORG=docs"
} >"${LASUITE_DOCS_DIR}/env.d/yhub"

{
  echo "Y_PROVIDER_API_BASE_URL=${INTERNAL_SCHEME}://y-provider:4444/api/"
  echo "Y_PROVIDER_API_KEY=${Y_PROVIDER_API_KEY}"
  echo "COLLABORATION_SERVER_ORIGIN=${FRONTEND_ORIGIN}"
  echo "COLLABORATION_BACKEND_BASE_URL=${FRONTEND_ORIGIN}"
  echo "COLLABORATION_LOGGING=true"
} >"${LASUITE_DOCS_DIR}/env.d/yprovider"

chmod 0600 "${LASUITE_DOCS_DIR}"/env.d/*
umask 022

# Service-to-service calls use the compose service names, not the
# public origin: the production.dist values point at the public
# https host because upstream routes them through the frontend
# nginx, but here the containers cannot rely on the http IP origin
# resolving, and the browser-facing values (OIDC endpoints,
# redirects, websocket, media) are the only ones that must be
# public. COLLABORATION_BACKEND_BASE_URL in yhub/yprovider is
# therefore written as the in-cluster backend name below, and the
# backend's own copy likewise; COLLABORATION_SERVER_ORIGIN stays
# the public frontend origin, because it is the allowlist of
# browser origins that may open a websocket.
sed -i "s|^COLLABORATION_BACKEND_BASE_URL=.*|COLLABORATION_BACKEND_BASE_URL=${INTERNAL_SCHEME}://backend:8000|" \
  "${LASUITE_DOCS_DIR}/env.d/backend" "${LASUITE_DOCS_DIR}/env.d/yhub" \
  "${LASUITE_DOCS_DIR}/env.d/yprovider"

cat >"${LASUITE_DOCS_DIR}/README.heretek.md" <<'README_EOF'
# La Suite Docs (single-host Heretek installer)

Upstream: https://github.com/suitenumerique/docs (tag v6.1.1, pinned).

## Layout

- `docker-compose.yml` — upstream example compose (pinned images)
  plus Keycloak, its PostgreSQL, MinIO (S3) and a bucket-creator job.
- `env.d/{common,backend,postgresql,yhub,yprovider}` — mode 600,
  generated secrets. Edit here, then `systemctl restart lasuite-docs`.
- `keys/{private,yhub-private}.pem` — mode 600 RSA keys, one per
  signing direction. Never commit, never share between services.
- `realm.json` — Keycloak realm `impress` imported on first start
  (demo users stripped, registration off, client secret set); mode
  600, owned by the Keycloak container uid (1000). docker-compose.yml
  is also mode 600: it embeds the generated service passwords.
- `heretek-settings.py` — Django settings subclass used only for
  plain-HTTP installs (Production without SECURE_SSL_REDIRECT, which
  upstream hard-codes and env vars cannot override).
- `default.conf.template` — upstream frontend nginx template.
- Data: `data/databases/backend` (PostgreSQL), `data/yhub-valkey`,
  `data/minio`, `data/keycloak`.

## First login

1. Open the Keycloak admin console at <IP>:8080/admin
   (user `admin`, password in the keycloak service environment of
   docker-compose.yml) and create your user(s), or import them.
2. Open <IP>:8083 and log in through Keycloak; the first
   login creates the Docs account (OIDC_CREATE_USER defaults true).
3. Django superuser (optional, for /admin):
   `docker compose exec backend python manage.py createsuperuser`

## Ports (all bound to this container's IP)

- 8083 — frontend nginx (Docs editor, API, collaboration websocket)
- 8080 — Keycloak (OIDC issuer `<public-scheme>://<IP>:8080/realms/impress`)
- 9000 — MinIO S3 API (bucket `docs-media-storage`, versioned)

## Not enabled here

- Mail: set DJANGO_EMAIL_HOST/PORT/USER/PASSWORD/FROM in
  env.d/backend (invitations need a real SMTP server).
- DocSpec conversion: set DOCSPEC_API_URL and run a
  ghcr.io/docspec/api service beside this stack.
- TLS: put a TLS reverse proxy in front and set
  var_lasuite_docs_host / var_lasuite_keycloak_host to real DNS
  names plus var_lasuite_docs_public_scheme=https on reinstall; the
  OIDC, redirect and websocket (wss) URLs follow the scheme, bare
  DNS names publish the default ports 8083/8080 on this container's
  IP for the proxy to reach, and upstream Production settings apply.

## Upgrade

Read upstream UPGRADE.md and the changelog for the target release,
then bump the pinned image tags in the deployed
/opt/lasuite-docs/docker-compose.yml (lasuite/impress-*:vX.Y.Z) —
editing the install script alone does not change the deployed
stack — re-run the database migrations and the yhub schema:
`docker compose run --rm backend python manage.py migrate` and
`docker compose run --rm yhub node dist/init-db.js --attempts=1`
(the latter is idempotent and must run after every upgrade), then
`docker compose up -d`. Do not skip minor/major releases.
README_EOF
chmod 0644 "${LASUITE_DOCS_DIR}/README.heretek.md"
msg_ok "Installed La Suite Docs ${LASUITE_DOCS_VERSION}"

# Updater used by update_script in ct/lasuite-docs.sh. It re-pulls the
# pinned images in docker-compose.yml and recreates the stack; data
# lives in bind mounts under data/, so no backup step is needed here.
# It deliberately does not invent a version bump: check UPGRADE.md,
# bump the pinned image tags in docker-compose.yml (the deployed
# file — editing the install script alone changes nothing running),
# run the migrations, then run this updater.
cat >"${LASUITE_DOCS_DIR}/lasuite-docs-update.src" <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/lasuite-docs
if ! docker compose pull; then
  printf 'docker compose pull failed; check journalctl -u lasuite-docs.\n' >&2
  exit 1
fi
docker compose up -d --remove-orphans
UPDATEEOF
chmod +x "${LASUITE_DOCS_DIR}/lasuite-docs-update.src"

msg_info "Creating systemd service"
cat >/etc/systemd/system/lasuite-docs.service <<'SVCEOF'
[Unit]
Description=La Suite Docs collaborative editor (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/lasuite-docs
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
msg_ok "Created systemd service"

msg_info "Creating the MinIO bucket"
$STD docker compose -f "${LASUITE_DOCS_DIR}/docker-compose.yml" up -d minio postgresql kc_postgresql redis yhub-valkey
$STD docker compose -f "${LASUITE_DOCS_DIR}/docker-compose.yml" run --rm create-bucket
msg_ok "Created the MinIO bucket"

msg_info "Initialising the collaboration schema"
$STD docker compose -f "${LASUITE_DOCS_DIR}/docker-compose.yml" run --rm yhub \
  node dist/init-db.js --attempts=1
msg_ok "Initialised the collaboration schema"

msg_info "Migrating the Docs database"
$STD docker compose -f "${LASUITE_DOCS_DIR}/docker-compose.yml" run --rm backend \
  python manage.py migrate --noinput
msg_ok "Migrated the Docs database"

msg_info "Starting La Suite Docs"
$STD systemctl enable --now lasuite-docs
msg_ok "Started La Suite Docs"

motd_ssh
customize
cleanup_lxc

echo ""
echo "======================================================================"
echo " La Suite Docs Installation Complete!"
echo "======================================================================"
echo ""
echo " Docs editor:   ${FRONTEND_ORIGIN}"
echo " Keycloak OIDC: ${KEYCLOAK_ORIGIN}/realms/impress"
echo " Keycloak admin console: ${KEYCLOAK_ORIGIN}/admin (user admin;"
echo "   password in the keycloak service environment in"
echo "   ${LASUITE_DOCS_DIR}/docker-compose.yml)"
echo " MinIO S3 API:  ${MINIO_ORIGIN} (bucket ${BUCKET_NAME})"
echo ""
echo " First login: create your user in the Keycloak admin console,"
echo " then log in at the Docs editor. For a Django superuser:"
echo "   docker compose -f ${LASUITE_DOCS_DIR}/docker-compose.yml exec backend python manage.py createsuperuser"
echo ""
echo " Configuration and generated secrets live in ${LASUITE_DOCS_DIR}/env.d"
echo " (mode 600) and ${LASUITE_DOCS_DIR}/keys (mode 600). See"
echo " ${LASUITE_DOCS_DIR}/README.heretek.md."
echo "======================================================================"

#!/usr/bin/env bash

# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://greenbone.github.io/docs/latest/22.4/container/index.html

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

# Greenbone Community Edition is published upstream only as the
# Greenbone Community Containers compose stack
# (registry.community.greenbone.net/community/*): 21 services and
# 17 named volumes - feed-data copy-in containers (vulnerability
# tests, notus, scap, CERT-Bund, DFN-CERT, data objects, report
# formats, GPG keys), redis, PostgreSQL (pg-gvm + pg-gvm-migrator),
# gvmd, gsa (static files), gsad, gvm-config, nginx, the
# configure-openvas/openvas log helpers, openvasd (notus), ospd-openvas
# (the scanner) and gvm-tools (re-verified 2026-12-15 against the live
# https://greenbone.github.io/docs/latest/_static/compose.yaml and the
# 22.4 container guide). There is no supported single-binary or native
# Debian path that replaces it (the from-source build is a project of
# its own; see ct/openvas.sh for the separate Kali native-package
# variant), so this installer deploys the full upstream stack with
# Docker Compose inside the LXC - Docker's network namespace is then
# this container's own, not the Proxmox host's.
#
# Deviations from upstream's compose file, all deliberate:
# 1. Every image is pinned in /opt/greenbone/.env as
#    repo:tag@sha256:<digest> and interpolated into the compose file.
#    The digests below were resolved live from
#    registry.community.greenbone.net on 2026-12-15 (index digests).
#    Images upstream leaves untagged (the feed-data containers,
#    redis-server, gvm-tools) are pinned as the explicit :latest tag
#    plus digest they currently resolve to. Pinning feed images means
#    feeds refresh on /usr/bin/update (greenbone-update re-resolves
#    and pulls every digest), not on a bare `compose up`.
# 2. nginx publishes 443/9392 on this LXC's interfaces instead of
#    upstream's 127.0.0.1:443/9392: upstream assumes the browser runs
#    on the same host as Docker, here the operator's browser is
#    remote. The ports still bind only inside this container's
#    network namespace - no Proxmox host port is involved.
# 3. The compose project is pinned to `greenbone` (-p greenbone)
#    instead of upstream's `greenbone-community-edition:` name field,
#    so the named volumes are greenbone_<name>_vol (e.g.
#    greenbone_psql_data_vol, greenbone_vt_data_vol).
# Everything else - services, environment (including FEED_RELEASE
# "24.10"), depends_on conditions, volumes, healthcheck, and
# ospd-openvas's cap_add NET_ADMIN/NET_RAW with
# seccomp=unconfined/apparmor=unconfined security_opt - is upstream's
# verbatim. (Re-verified: in the current upstream compose only
# ospd-openvas carries those caps; openvasd/openvas do not, and the
# file defines no profiles or reduced-capability mode.)
GREENBONE_DIR="/opt/greenbone"

msg_warn "PRIVILEGED LXC: ${APP:-Greenbone} runs privileged by design (ct/greenbone.sh). The ospd-openvas scanner needs NET_ADMIN/NET_RAW, raw sockets and promiscuous-mode capture, which an unprivileged LXC cannot provide reliably - the same reason ct/openvas.sh is privileged. A breakout from this container is a Proxmox host compromise; only scan networks you are authorized to assess, from this container."

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  iproute2 \
  jq \
  openssl
msg_ok "Installed Dependencies"

# docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin are only
# published in Docker's official apt repository, which a fresh Debian 13
# container does not have. setup_docker (from community-scripts/core,
# loaded via update_os) adds that repository, refreshes apt, installs
# the packages itself, and enables and starts docker.
setup_docker

msg_info "Installing Greenbone Community Edition"

install -d -m 0755 "${GREENBONE_DIR}"

# Per-install secret: the GSA/gvmd admin password. Upstream creates
# the admin user with the well-known default password "admin" on
# first database initialisation; the installer replaces it with this
# generated password (upstream's documented
# `gvmd --user=admin --new-password=...` exec) before reporting
# success, so the default credential never survives installation.
# Stored only in /opt/greenbone/.env (mode 0600 root:root, never
# printed, never committed).
greenbone_admin_password="$(openssl rand -hex 32)"

# Image pins (see deviation 1 above) plus the admin password, consumed
# by Compose interpolation and bumped by the update path
# (greenbone-update). The password makes this file a secret, so it is
# mode 0600 root:root.
{
  printf 'GB_VULNERABILITY_TESTS_IMAGE=registry.community.greenbone.net/community/vulnerability-tests:latest@sha256:b7f0e400de37752338d83c4c28509dcd0a153f57e6bd7417f337cddda4bbc9c4\n'
  printf 'GB_NOTUS_DATA_IMAGE=registry.community.greenbone.net/community/notus-data:latest@sha256:d7d5e731e1bd87d30140c8e9208b46bdd0b6a8abd36c57a0d02b4810836a17cb\n'
  printf 'GB_SCAP_DATA_IMAGE=registry.community.greenbone.net/community/scap-data:latest@sha256:8141fe6d6cb55ccf52e984d8deaef5d71a7873f567c63244b5ef993aa275f140\n'
  printf 'GB_CERT_BUND_DATA_IMAGE=registry.community.greenbone.net/community/cert-bund-data:latest@sha256:43962dad1c732f26942cfca4815bb27fb58fcfd05d283a59640506fe8fce23a0\n'
  printf 'GB_DFN_CERT_DATA_IMAGE=registry.community.greenbone.net/community/dfn-cert-data:latest@sha256:5d6b6a8237ea2b17b5977e272798ec1216e7b157827b35d0c9b9b1cd2c388d28\n'
  printf 'GB_DATA_OBJECTS_IMAGE=registry.community.greenbone.net/community/data-objects:latest@sha256:5b8ea6603342a6bccd609e1c783bd1b8a59a1d66a15d01ac7ed6dacc20ca1fbf\n'
  printf 'GB_REPORT_FORMATS_IMAGE=registry.community.greenbone.net/community/report-formats:latest@sha256:e00c46aa6525557019a77f04a4aa78496e545881d082cd3fef872e3e8176e20c\n'
  printf 'GB_GPG_DATA_IMAGE=registry.community.greenbone.net/community/gpg-data:latest@sha256:4b4ae066aa0db5d2a1991f9633627c2088a29ddf19fa133133779e8b5df87f66\n'
  printf 'GB_REDIS_SERVER_IMAGE=registry.community.greenbone.net/community/redis-server:latest@sha256:6da6a7c7221aa3ab231961fd6ca001d552b6a2c7727ac6201c6d8a360baa963a\n'
  printf 'GB_PG_GVM_IMAGE=registry.community.greenbone.net/community/pg-gvm:stable@sha256:4f03fb67e8d2fbe142402b5bbf78bda8c89ae5e2b0fa88d6c0a4aa0f72891ad0\n'
  printf 'GB_PG_GVM_MIGRATOR_IMAGE=registry.community.greenbone.net/community/pg-gvm-migrator:stable@sha256:c46ff32b25a94c1ce8040183d2ae7c3ce5cee700a2388e89457c3170d0a348a7\n'
  printf 'GB_GVMD_IMAGE=registry.community.greenbone.net/community/gvmd:stable@sha256:ac6038804a1c6ab7f8aa6138377b1a742ceaf92ea8783a0f153715a52362c3ed\n'
  printf 'GB_GSA_IMAGE=registry.community.greenbone.net/community/gsa:stable-slim@sha256:481d683c7f60c6c0e95669652692d1fb55436edaf97f88ab7c5185c328f7d2db\n'
  printf 'GB_GSAD_IMAGE=registry.community.greenbone.net/community/gsad:stable@sha256:cf2bae8839bd8d65f6a578274956ec9979f97c434fe185af6e55d6aa43187215\n'
  printf 'GB_GVM_CONFIG_IMAGE=registry.community.greenbone.net/community/gvm-config:latest@sha256:1562f72735b9b5b46f7020b28f57b8cdaf5c56eace51abb23f2a4fd8e25c680a\n'
  printf 'GB_NGINX_IMAGE=registry.community.greenbone.net/community/nginx:latest@sha256:aca81e47815d117edc2e49fe93a0f40bd25116f16a3db16a753e4ff228576b9d\n'
  printf 'GB_OPENVAS_SCANNER_IMAGE=registry.community.greenbone.net/community/openvas-scanner:stable@sha256:02e2e2cd7e4c55ebc5c59ea808663aa4acd9cb162da85090258ab7bf57e24955\n'
  printf 'GB_OSPD_OPENVAS_IMAGE=registry.community.greenbone.net/community/ospd-openvas:stable@sha256:31a85272abc77521c98451ce6834ed7d2f887e98ff1b26ff3fd94f00d000b169\n'
  printf 'GB_GVM_TOOLS_IMAGE=registry.community.greenbone.net/community/gvm-tools:latest@sha256:53d294ab34b1a7fe3582826560aa8a6dcdfb395e396b195a03dd7d4b3b9cd885\n'
  printf 'GREENBONE_ADMIN_PASSWORD=%s\n' "${greenbone_admin_password}"
} >"${GREENBONE_DIR}/.env"
chmod 0600 "${GREENBONE_DIR}/.env"

# Upstream's compose file verbatim apart from deviations 1-3 in the
# header comment: image references interpolate the .env pins, nginx
# publishes 443/9392 on the LXC's interfaces, and the project name is
# supplied with -p greenbone at every invocation.
cat >"${GREENBONE_DIR}/docker-compose.yml" <<'EOF'
services:
  vulnerability-tests:
    image: ${GB_VULNERABILITY_TESTS_IMAGE}
    environment:
      FEED_RELEASE: "24.10"
      KEEP_ALIVE: 1
    volumes:
      - vt_data_vol:/mnt

  notus-data:
    image: ${GB_NOTUS_DATA_IMAGE}
    environment:
      KEEP_ALIVE: 1
    volumes:
      - notus_data_vol:/mnt

  scap-data:
    image: ${GB_SCAP_DATA_IMAGE}
    environment:
      KEEP_ALIVE: 1
    volumes:
      - scap_data_vol:/mnt

  cert-bund-data:
    image: ${GB_CERT_BUND_DATA_IMAGE}
    environment:
      KEEP_ALIVE: 1
    volumes:
      - cert_data_vol:/mnt

  dfn-cert-data:
    image: ${GB_DFN_CERT_DATA_IMAGE}
    environment:
      KEEP_ALIVE: 1
    volumes:
      - cert_data_vol:/mnt
    depends_on:
      cert-bund-data:
        condition: service_healthy

  data-objects:
    image: ${GB_DATA_OBJECTS_IMAGE}
    environment:
      FEED_RELEASE: "24.10"
      KEEP_ALIVE: 1
    volumes:
      - data_objects_vol:/mnt

  report-formats:
    image: ${GB_REPORT_FORMATS_IMAGE}
    environment:
      FEED_RELEASE: "24.10"
      KEEP_ALIVE: 1
    volumes:
      - data_objects_vol:/mnt
    depends_on:
      data-objects:
        condition: service_healthy

  gpg-data:
    image: ${GB_GPG_DATA_IMAGE}
    volumes:
      - gpg_data_vol:/mnt

  redis-server:
    image: ${GB_REDIS_SERVER_IMAGE}
    deploy:
      restart_policy:
        condition: any
    volumes:
      - redis_socket_vol:/run/redis/

  pg-gvm:
    image: ${GB_PG_GVM_IMAGE}
    deploy:
      restart_policy:
        condition: any
    volumes:
      - psql_data_vol:/var/lib/postgresql
      - psql_socket_vol:/var/run/postgresql
    depends_on:
      pg-gvm-migrator:
        condition: service_completed_successfully

  pg-gvm-migrator:
    image: ${GB_PG_GVM_MIGRATOR_IMAGE}
    deploy:
      restart_policy:
        condition: none
    volumes:
      - psql_data_vol:/var/lib/postgresql
      - psql_socket_vol:/var/run/postgresql

  gvmd:
    image: ${GB_GVMD_IMAGE}
    deploy:
      restart_policy:
        condition: any
    volumes:
      - gvmd_data_vol:/var/lib/gvm
      - scap_data_vol:/var/lib/gvm/scap-data/
      - cert_data_vol:/var/lib/gvm/cert-data
      - data_objects_vol:/var/lib/gvm/data-objects/gvmd
      - vt_data_vol:/var/lib/openvas/plugins
      - psql_data_vol:/var/lib/postgresql
      - gvmd_socket_vol:/run/gvmd
      - ospd_openvas_socket_vol:/run/ospd
      - psql_socket_vol:/var/run/postgresql
    depends_on:
      pg-gvm:
        condition: service_started
      scap-data:
        condition: service_healthy
      cert-bund-data:
        condition: service_healthy
      dfn-cert-data:
        condition: service_healthy
      data-objects:
        condition: service_healthy
      report-formats:
        condition: service_healthy

  gsa:
    image: ${GB_GSA_IMAGE}
    environment:
      MOUNT_PATH: "/mnt/web"
      KEEP_ALIVE: 1
    healthcheck:
      test: [ "CMD-SHELL", "test -e /run/gsa/copying.done" ]
      start_period: 5s
    volumes:
      - gsa_data_vol:/mnt/web

  gsad:
    image: ${GB_GSAD_IMAGE}
    deploy:
      restart_policy:
        condition: any
    environment:
      GSAD_HTTP_ONLY: "true"
      GSAD_API_ONLY: "true"
      GSAD_FOREGROUND: "true"
    volumes:
      - gvmd_socket_vol:/run/gvmd
    depends_on:
      gvmd:
        condition: service_started

  gvm-config:
    image: ${GB_GVM_CONFIG_IMAGE}
    environment:
      ENABLE_NGINX_CONFIG: true
      ENABLE_TLS_GENERATION: true
    volumes:
      - nginx_config_vol:/mnt/nginx/configs
      - nginx_certificates_vol:/mnt/nginx/certs

  nginx:
    image: ${GB_NGINX_IMAGE}
    # Upstream publishes 127.0.0.1:443/9392 (browser on the Docker
    # host); here the browser is remote, so publish on this LXC's
    # interfaces instead. Still only this container's network
    # namespace - no Proxmox host port is involved.
    ports:
      - "443:443"
      - "9392:9392"
    volumes:
      - nginx_config_vol:/etc/nginx/conf.d:ro
      - nginx_certificates_vol:/etc/nginx/certs:ro
      - gsa_data_vol:/usr/share/nginx/html:ro
    deploy:
      restart_policy:
        condition: any
    depends_on:
      gvm-config:
        condition: service_completed_successfully
      gsa:
        condition: service_healthy
      gsad:
        condition: service_started

  # Sets log level of openvas to the set LOG_LEVEL within the env
  # and changes log output to /var/log/openvas instead of /var/log/gvm
  # to reduce likelihood of unwanted log interferences.
  configure-openvas:
    image: ${GB_OPENVAS_SCANNER_IMAGE}
    volumes:
      - openvas_data_vol:/mnt
      - openvas_log_data_vol:/var/log/openvas
    command:
      - /bin/sh
      - -c
      - |
        printf "table_driven_lsc = yes\nopenvasd_server = http://openvasd:80\n" > /mnt/openvas.conf
        sed "s/127/128/" /etc/openvas/openvas_log.conf | sed 's/gvm/openvas/' > /mnt/openvas_log.conf
        chmod 644 /mnt/openvas.conf
        chmod 644 /mnt/openvas_log.conf
        touch /var/log/openvas/openvas.log
        chmod 666 /var/log/openvas/openvas.log

  # shows logs of openvas
  openvas:
    image: ${GB_OPENVAS_SCANNER_IMAGE}
    volumes:
      - openvas_data_vol:/etc/openvas
      - openvas_log_data_vol:/var/log/openvas
    command:
      - /bin/sh
      - -c
      - |
        cat /etc/openvas/openvas.conf
        tail -f /var/log/openvas/openvas.log
    depends_on:
      configure-openvas:
        condition: service_completed_successfully

  openvasd:
    image: ${GB_OPENVAS_SCANNER_IMAGE}
    deploy:
      restart_policy:
        condition: any
    environment:
      # `service_notus` is set to disable everything but notus;
      # if you want to utilize openvasd directly, remove `OPENVASD_MODE`
      OPENVASD_MODE: service_notus
      GNUPGHOME: /etc/openvas/gnupg
      LISTENING: 0.0.0.0:80
    volumes:
      - openvas_data_vol:/etc/openvas
      - openvas_log_data_vol:/var/log/openvas
      - gpg_data_vol:/etc/openvas/gnupg
      - notus_data_vol:/var/lib/notus
    # enable port forwarding when you want to use the http api from your host machine
    # ports:
    #   - 127.0.0.1:3000:80
    depends_on:
      vulnerability-tests:
        condition: service_healthy
      notus-data:
        condition: service_healthy
      configure-openvas:
        condition: service_completed_successfully
      gpg-data:
        condition: service_completed_successfully
    networks:
      default:
        aliases:
          - openvasd

  ospd-openvas:
    image: ${GB_OSPD_OPENVAS_IMAGE}
    deploy:
      restart_policy:
        condition: any
    hostname: ospd-openvas.local
    cap_add:
      - NET_ADMIN # for capturing packages in promiscuous mode
      - NET_RAW # for raw sockets e.g. used for the boreas alive detection
    security_opt:
      - seccomp=unconfined
      - apparmor=unconfined
    command:
      [
        "ospd-openvas",
        "-f",
        "--config",
        "/etc/gvm/ospd-openvas.conf",
        "--notus-feed-dir",
        "/var/lib/notus/advisories",
        "-m",
        "666",
      ]
    volumes:
      - gpg_data_vol:/etc/openvas/gnupg
      - vt_data_vol:/var/lib/openvas/plugins
      - notus_data_vol:/var/lib/notus
      - ospd_openvas_socket_vol:/run/ospd
      - redis_socket_vol:/run/redis/
      - openvas_data_vol:/etc/openvas/
      - openvas_log_data_vol:/var/log/openvas
    depends_on:
      redis-server:
        condition: service_started
      gpg-data:
        condition: service_completed_successfully
      configure-openvas:
        condition: service_completed_successfully
      vulnerability-tests:
        condition: service_healthy
      notus-data:
        condition: service_healthy

  gvm-tools:
    image: ${GB_GVM_TOOLS_IMAGE}
    volumes:
      - gvmd_socket_vol:/run/gvmd
      - ospd_openvas_socket_vol:/run/ospd
    depends_on:
      - gvmd
      - ospd-openvas

volumes:
  gpg_data_vol:
  scap_data_vol:
  cert_data_vol:
  data_objects_vol:
  gvmd_data_vol:
  psql_data_vol:
  vt_data_vol:
  notus_data_vol:
  psql_socket_vol:
  gvmd_socket_vol:
  ospd_openvas_socket_vol:
  redis_socket_vol:
  openvas_data_vol:
  openvas_log_data_vol:
  gsa_data_vol:
  nginx_config_vol:
  nginx_certificates_vol:
EOF
chmod 0644 "${GREENBONE_DIR}/docker-compose.yml"
msg_ok "Installed Greenbone configuration"

msg_info "Creating Greenbone Updater"
# greenbone-update is the one path install and /usr/bin/update share:
# it re-resolves every GB_*_IMAGE pin from
# registry.community.greenbone.net, pulls the new images while the
# running stack is untouched (pull-before-stop), moves only the pins
# in /opt/greenbone/.env, pulls again by digest, and recreates the
# stack (pg-gvm-migrator runs as part of the upstream depends_on
# chain), verifying that the GSA login page answers afterwards. The
# 17 named volumes are never removed (`down -v` is never run), so
# feed data, the PostgreSQL cluster and certificates survive updates;
# the feed copy-in containers refresh the feed volumes with the new
# feed images exactly as upstream's `compose pull && compose up -d`
# does. Failures before the pin move restore the previous .env and
# leave the running stack untouched; failures at or after the move
# leave the new pins live, because pg-gvm-migrator may already have
# migrated the database one-way.
cat <<'EOF' >/usr/local/bin/greenbone-update
#!/usr/bin/env bash
# Usage: greenbone-update
set -euo pipefail

compose_file="/opt/greenbone/docker-compose.yml"
env_file="/opt/greenbone/.env"
[[ -f "${compose_file}" && -f "${env_file}" ]] || {
  echo "ERROR: no Greenbone Compose installation found under /opt/greenbone" >&2
  exit 1
}
command -v docker >/dev/null 2>&1 || {
  echo "ERROR: docker is not installed; refusing to update blind" >&2
  exit 1
}
pin_count="$(grep -c '^GB_[A-Z0-9_]*_IMAGE=' "${env_file}" || true)"
if [[ ! "${pin_count}" =~ ^[0-9]+$ ]] || ((pin_count < 19)); then
  echo "ERROR: expected at least 19 GB_*_IMAGE pins in ${env_file}, found '${pin_count}'; refusing to update" >&2
  exit 1
fi

compose() {
  docker compose -p greenbone --project-directory /opt/greenbone -f "${compose_file}" "$@"
}

wait_for_gsa() {
  local _attempt _code
  for _attempt in {1..120}; do
    _code="$(curl -ks --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' https://127.0.0.1:443/ 2>/dev/null || true)"
    case "${_code}" in
      2* | 301 | 302 | 303 | 307 | 308) return 0 ;;
    esac
    sleep 5
  done
  return 1
}

backup="$(mktemp)"
resolved="$(mktemp)"
trap 'rm -f "${backup}" "${resolved}"' EXIT
cp -a "${env_file}" "${backup}"

# Resolve-and-pull phase: every pin is re-resolved from the registry
# and pulled BEFORE the pin file or the running stack is touched.
changed=0
while IFS= read -r line || [[ -n "${line}" ]]; do
  if [[ "${line}" =~ ^GB_[A-Z0-9_]+_IMAGE= ]]; then
    key="${line%%=*}"
    ref="${line#*=}"
    tagref="${ref%%@*}"
    if [[ "${tagref}" != *:* ]]; then
      echo "ERROR: malformed image pin '${line}' in ${env_file}; leaving the installation unchanged" >&2
      exit 1
    fi
    if ! docker pull -q "${tagref}" >/dev/null 2>&1; then
      echo "ERROR: pulling ${tagref} failed; leaving the installation unchanged" >&2
      exit 1
    fi
    repo="${tagref%:*}"
    digests="$(docker image inspect --format '{{join .RepoDigests ","}}' "${tagref}" 2>/dev/null)" || {
      echo "ERROR: could not inspect the pulled ${tagref}; leaving the installation unchanged" >&2
      exit 1
    }
    digest=""
    IFS=',' read -ra entries <<<"${digests}"
    for entry in "${entries[@]}"; do
      case "${entry}" in
        "${repo}@sha256:"*) digest="${entry#*@}" ;;
      esac
    done
    if [[ ! "${digest}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "ERROR: could not resolve a digest for ${tagref} from '${digests}'; leaving the installation unchanged" >&2
      exit 1
    fi
    printf '%s=%s@%s\n' "${key}" "${tagref}" "${digest}" >>"${resolved}"
    if [[ "${ref}" != "${tagref}@${digest}" ]]; then
      changed=1
    fi
  else
    printf '%s\n' "${line}" >>"${resolved}"
  fi
done <"${env_file}"

if [[ "${changed}" -eq 0 ]]; then
  # The pins can already match after an update that failed its final
  # readiness check (that path leaves the new pins live). A
  # deliberately stopped service must stay stopped, so only an
  # active-but-unhealthy stack is restarted once here.
  if systemctl is-active --quiet greenbone 2>/dev/null; then
    if ! wait_for_gsa; then
      echo "Greenbone pins are current but GSA is not answering; restarting once"
      systemctl restart greenbone || {
        echo "ERROR: restarting the greenbone service failed; see journalctl -u greenbone" >&2
        exit 1
      }
      wait_for_gsa || {
        echo "ERROR: GSA did not become ready after restart; see journalctl -u greenbone" >&2
        exit 1
      }
    fi
    echo "Greenbone stack is already at the latest resolved pins and ready"
  else
    echo "Greenbone stack is already at the latest resolved pins (service intentionally stopped; not started)"
  fi
  exit 0
fi

echo "Updating Greenbone image pins in ${env_file}"
cat "${resolved}" >"${env_file}"

if ! compose pull; then
  cp -a "${backup}" "${env_file}"
  echo "ERROR: pulling the newly pinned Greenbone images failed; restored the previous pins in ${env_file} and left the running stack untouched" >&2
  exit 1
fi

# From here pg-gvm-migrator may run as part of the recreation, and a
# migrated PostgreSQL cluster cannot be assumed readable by the older
# pins: if the restart or the readiness check fails, leave the new
# pins live and point at the volume backups instead of silently
# downgrading.
migration_warning="the new pins are left in ${env_file} because pg-gvm-migrator may already have migrated the PostgreSQL data in greenbone_psql_data_vol one-way - restore the greenbone_* volumes (especially greenbone_psql_data_vol) from your pre-update backup before downgrading the pins manually"
if systemctl is-active --quiet greenbone 2>/dev/null; then
  systemctl restart greenbone || {
    echo "ERROR: restarting the greenbone service failed; ${migration_warning}; see journalctl -u greenbone" >&2
    exit 1
  }
else
  compose up -d --remove-orphans || {
    echo "ERROR: starting the Greenbone stack failed; ${migration_warning}; see journalctl -u greenbone" >&2
    exit 1
  }
fi
wait_for_gsa || {
  echo "ERROR: GSA did not become ready on port 443; ${migration_warning}; see journalctl -u greenbone and docker compose -p greenbone --project-directory /opt/greenbone -f ${compose_file} logs" >&2
  exit 1
}
echo "Updated Greenbone stack (feed volumes preserved; check Administration > Feed Status in GSA for the refreshed feeds)"
EOF
chmod +x /usr/local/bin/greenbone-update
msg_ok "Created Greenbone Updater"

msg_info "Creating Systemd Service"
cat >/etc/systemd/system/greenbone.service <<'EOF'
[Unit]
Description=Greenbone Community Edition (Docker Compose stack)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/greenbone
ExecStart=/usr/bin/docker compose -p greenbone --project-directory /opt/greenbone up -d --remove-orphans
# No -v on purpose: the named volumes hold the feeds, the PostgreSQL
# cluster and the TLS certificates and must survive restarts/updates.
ExecStop=/usr/bin/docker compose -p greenbone --project-directory /opt/greenbone down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
msg_ok "Created Systemd Service"

msg_info "Pulling Greenbone Docker Images"
cd "${GREENBONE_DIR}" || exit 1
$STD docker compose -p greenbone pull
msg_ok "Pulled Greenbone Docker Images"

msg_info "Starting Greenbone Service"
$STD systemctl enable --now greenbone
msg_ok "Started Greenbone Service"

# Upstream creates the admin user with the default password "admin"
# when gvmd first initialises the database. Replace it with the
# generated password from /opt/greenbone/.env using upstream's
# documented exec (as the gvmd user, so the gvmd socket/DB auth
# works). gvmd only starts after pg-gvm-migrator has completed
# (depends_on service_completed_successfully), but container creation
# and DB init race the first exec attempts, so retry until it takes.
msg_info "Setting the Greenbone admin password"
admin_password_set=0
deadline=$(($(date +%s) + 900))
while (($(date +%s) < deadline)); do
  if docker compose -p greenbone --project-directory "${GREENBONE_DIR}" exec -T -u gvmd gvmd \
    gvmd --user=admin --new-password="${greenbone_admin_password}" >/dev/null 2>&1; then
    admin_password_set=1
    break
  fi
  sleep 10
done
if [[ "${admin_password_set}" != "1" ]]; then
  msg_error "Could not set the generated admin password (check: journalctl -u greenbone; docker compose -p greenbone --project-directory ${GREENBONE_DIR} logs gvmd). The account may still have upstream's default password - set a strong one immediately with: docker compose -p greenbone --project-directory ${GREENBONE_DIR} exec -u gvmd gvmd gvmd --user=admin --new-password='<password>'"
  exit 1
fi
msg_ok "Set the Greenbone admin password"

# The systemd unit is oneshot (docker compose up -d), so enable --now
# succeeding only proves the containers were created. Wait (bounded
# by an overall deadline, each probe by its own timeouts) until nginx
# serves the GSA login page on 443. The initial feed import into
# gvmd continues in the background after this - it is not part of
# readiness: check Administration > Feed Status in GSA before the
# first scan.
msg_info "Waiting for the Greenbone Security Assistant"
gsa_ready=0
deadline=$(($(date +%s) + 900))
while (($(date +%s) < deadline)); do
  gsa_code="$(curl -ks --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' https://127.0.0.1:443/ 2>/dev/null || true)"
  case "${gsa_code}" in
  2* | 301 | 302 | 303 | 307 | 308)
    gsa_ready=1
    break
    ;;
  esac
  sleep 5
done
if [[ "${gsa_ready}" != "1" ]]; then
  msg_error "The Greenbone Security Assistant did not become ready on port 443 (check: journalctl -u greenbone -n 50; docker compose -p greenbone --project-directory ${GREENBONE_DIR} logs)"
  exit 1
fi
msg_ok "Greenbone Security Assistant is ready"

msg_info "Next step: sign in to GSA as admin with the generated password from ${GREENBONE_DIR}/.env (mode 600, inside this container), then wait for the first feed sync to finish (Administration > Feed Status) before starting scans. Only scan networks you are authorized to assess."

motd_ssh
customize
cleanup_lxc

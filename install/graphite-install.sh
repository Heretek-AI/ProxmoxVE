#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://graphiteapp.org/

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# Full Graphite stack from Debian trixie apt packages: graphite-carbon
# (carbon-cache systemd unit; line receiver TCP 2003, pickle receiver
# TCP 2004, cache-query TCP 7002) writing Whisper files under
# /var/lib/graphite/whisper, plus graphite-web (Django) served by
# Apache mod_wsgi as the _graphite service user on port 80 with the
# package's SQLite web database. Upstream's pip documentation still
# describes the legacy /opt/graphite layout installed from unpinned
# master tarballs (PyPI graphite-web/carbon/whisper 1.1.10 dates from
# 2022), and the graphiteapp/graphite-statsd Docker image additionally
# bundles StatsD; the Debian packages are the maintained path and ship
# aligned /etc/carbon and /etc/graphite configuration, so versions are
# pinned to the exact apt candidates resolved below. Record whether
# an Apache site already existed BEFORE apt so a reinstall never
# clobbers an operator-edited site (the package conf is only copied
# when no site file was there first).
GRAPHITE_APACHE_SITE_PREEXISTED="0"
if [[ -f /etc/apache2/sites-available/graphite-web.conf ]]; then
  GRAPHITE_APACHE_SITE_PREEXISTED="1"
fi

msg_info "Installing Graphite"
web_candidate="$(apt-cache policy graphite-web 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
if [[ -z "${web_candidate}" || "${web_candidate}" == "(none)" ]]; then
  msg_error "No graphite-web candidate offered by the configured apt sources; refusing to continue."
  exit 1
fi
carbon_candidate="$(apt-cache policy graphite-carbon 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
if [[ -z "${carbon_candidate}" || "${carbon_candidate}" == "(none)" ]]; then
  msg_error "No graphite-carbon candidate offered by the configured apt sources; refusing to continue."
  exit 1
fi
DEBIAN_FRONTEND=noninteractive $STD apt-get install -y \
  "graphite-web=${web_candidate}" \
  "graphite-carbon=${carbon_candidate}" \
  apache2 \
  libapache2-mod-wsgi-py3 \
  fonts-dejavu-core \
  curl \
  openssl
printf '%s\n' "$(dpkg-query -W -f='${Version}' graphite-web 2>/dev/null || echo '')" >"$HOME/.graphite-web"
printf '%s\n' "$(dpkg-query -W -f='${Version}' graphite-carbon 2>/dev/null || echo '')" >"$HOME/.graphite-carbon"
msg_ok "Installed Graphite"

msg_info "Configuring Graphite"
if ! dpkg-query -W -f='${Status}' graphite-web 2>/dev/null | grep -q "install ok installed"; then
  msg_error "graphite-web package is not installed; aborting"
  exit 1
fi
if ! dpkg-query -W -f='${Status}' graphite-carbon 2>/dev/null | grep -q "install ok installed"; then
  msg_error "graphite-carbon package is not installed; aborting"
  exit 1
fi
if ! id _graphite >/dev/null 2>&1; then
  msg_error "Graphite service user _graphite was not created by the packages; aborting"
  exit 1
fi

# Seed a random Django SECRET_KEY when local_settings.py has no active
# assignment or still carries the documented unsafe default. Appending
# at the end of the file makes the seeded value the effective one, and
# an operator-set key is left untouched on reinstall.
graphite_local_settings="/etc/graphite/local_settings.py"
graphite_secret_line="$(grep -E '^[[:space:]]*SECRET_KEY[[:space:]]*=' "${graphite_local_settings}" 2>/dev/null | head -n 1 || true)"
if [[ -z "${graphite_secret_line}" || "${graphite_secret_line}" == *"UNSAFE_DEFAULT"* ]]; then
  graphite_secret="$(openssl rand -hex 32)"
  if [[ -z "${graphite_secret}" ]]; then
    msg_error "Failed to generate a random SECRET_KEY with openssl; aborting"
    exit 1
  fi
  printf '\n# Seeded by the Heretek-AI ProxmoxVE installer (random per-install secret).\nSECRET_KEY = %s\n' "'${graphite_secret}'" >>"${graphite_local_settings}"
  msg_ok "Seeded random SECRET_KEY in ${graphite_local_settings}"
fi

# The packages create these directories owned by _graphite; ensure the
# layout exists anyway (non-recursive ownership of the root dirs only,
# existing Whisper data files keep their owner).
mkdir -p /var/lib/graphite/whisper /var/log/graphite /var/log/carbon
chown _graphite:_graphite /var/lib/graphite /var/lib/graphite/whisper /var/log/graphite /var/log/carbon

if [[ "${GRAPHITE_APACHE_SITE_PREEXISTED}" != "1" ]]; then
  msg_info "Writing default Apache Graphite site"
  cp /usr/share/graphite-web/apache2-graphite.conf /etc/apache2/sites-available/graphite-web.conf
  msg_ok "Wrote default Apache Graphite site to /etc/apache2/sites-available/graphite-web.conf"
fi
$STD a2enmod wsgi
$STD a2ensite graphite-web
$STD a2dissite 000-default

msg_info "Initializing Graphite Database"
if ! su -s /bin/bash _graphite -c 'graphite-manage migrate --run-syncdb'; then
  msg_error "Django database migration failed. Re-run as _graphite: graphite-manage migrate --run-syncdb"
  exit 1
fi
if [[ -f /var/lib/graphite/graphite.db ]]; then
  chmod 0600 /var/lib/graphite/graphite.db
fi
msg_ok "Initialized Graphite Database"

msg_info "Starting Graphite Services"
$STD systemctl enable -q carbon-cache apache2
if ! $STD systemctl restart carbon-cache; then
  msg_error "Failed to start carbon-cache. Check: journalctl -u carbon-cache"
  exit 1
fi

# Bounded TCP readiness probe on the carbon line receiver, then leave
# one probe metric in Whisper so the install is visible in the UI
# (best effort: the probe metric itself is not asserted).
carbon_deadline=$((SECONDS + 30))
carbon_ready=0
while ((SECONDS < carbon_deadline)); do
  if (exec 3<>/dev/tcp/127.0.0.1/2003) 2>/dev/null; then
    carbon_ready=1
    break
  fi
  sleep 1
done
if [[ "${carbon_ready}" != "1" ]]; then
  msg_error "carbon-cache did not accept TCP on 127.0.0.1:2003 within 30 seconds. Check: journalctl -u carbon-cache"
  exit 1
fi
printf 'heretek.graphite.install_probe %s\n' "$(date +%s)" >/dev/tcp/127.0.0.1/2003 2>/dev/null || true
msg_ok "Started Carbon Service"

if ! $STD systemctl restart apache2; then
  msg_error "Failed to start apache2. Check: journalctl -u apache2"
  exit 1
fi

# Bounded HTTP readiness probe against the Graphite web UI.
http_deadline=$((SECONDS + 60))
http_ready=0
while ((SECONDS < http_deadline)); do
  if curl -fsSL --max-time 5 -o /dev/null http://127.0.0.1/ 2>/dev/null; then
    http_ready=1
    break
  fi
  sleep 1
done
if [[ "${http_ready}" != "1" ]]; then
  msg_error "Graphite web UI did not answer http://127.0.0.1/ within 60 seconds. Check: journalctl -u apache2"
  exit 1
fi
msg_ok "Graphite is healthy (${LOCAL_IP:-127.0.0.1}:80, carbon-cache on TCP 2003)"

motd_ssh
customize
cleanup_lxc

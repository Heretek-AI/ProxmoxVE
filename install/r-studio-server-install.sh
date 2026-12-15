#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://www.rstudio.com/products/rstudio/download-server/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

# RStudio Server upstream publishes amd64 .deb builds only: the
# "jammy" build is the supported package for Ubuntu 22/24/26 and
# Debian 13 (https://docs.posit.co/ide/user/download.html). There is
# no arm64 .deb, so fail fast instead of downloading a wrong-arch file.
case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
amd64 | x86_64) : ;;
*)
  msg_error "RStudio Server is available for amd64 only (upstream publishes no arm64 .deb). Unsupported architecture: $(uname -m)"
  exit 1
  ;;
esac

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  r-base
msg_ok "Installed Dependencies"

msg_info "Creating RStudio Server Updater"
cat <<'EOF' >/usr/local/bin/rstudio-server-update
#!/usr/bin/env bash
# Downloads the official RStudio Server .deb (the jammy/amd64 build,
# which Posit documents for Ubuntu 22/24/26 and Debian 13), sanity-
# checks that it is a well-formed Debian archive, and installs it
# with apt so the package dependencies resolve. Usage:
#   rstudio-server-update [latest | X.Y.Z-N]
# "latest" resolves the current revision from Posit's download docs;
# the package is installed only after the download and archive-format
# checks pass, so a failed update leaves the running service intact.
# NOTE: these are archive-format checks only -- dpkg-deb decompresses
# the payload and reads metadata; neither compares the file against an
# expected upstream digest or signature (Posit publishes none for this
# asset), so authenticity rests on the HTTPS download alone.
set -euo pipefail

requested="${1:-latest}"
rstudio_docs_url="https://docs.posit.co/ide/user/download.html"
rstudio_base_url="https://download2.rstudio.org/server/jammy/amd64"

if [[ "${requested}" == "latest" ]]; then
  revision="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 60 \
    "${rstudio_docs_url}" | grep -oE 'rstudio-server-[0-9][0-9A-Za-z.+-]*-amd64\.deb' | head -n 1 | sed -E 's/^rstudio-server-//; s/-amd64\.deb$//' || true)"
else
  revision="${requested}"
fi
[[ "${revision}" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] || {
  echo "ERROR: invalid RStudio Server revision: ${revision:-<unresolved>}" >&2
  exit 1
}

asset="rstudio-server-${revision}-amd64.deb"
tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 900 \
  "${rstudio_base_url}/${asset}" -o "${tmpdir}/${asset}"

# Archive-format checks (NOT digest/signature verification):
# --fsys-tarfile decompresses the payload archive and --info reads the
# package metadata. Neither compares the package against an expected
# digest or signature; see the header note above.
dpkg-deb --fsys-tarfile "${tmpdir}/${asset}" >/dev/null 2>&1 || {
  echo "ERROR: downloaded file is not a valid Debian package: ${asset}" >&2
  exit 1
}
dpkg-deb --info "${tmpdir}/${asset}" >/dev/null 2>&1 || {
  echo "ERROR: Debian package metadata check failed for ${asset}" >&2
  exit 1
}

# Nothing has been stopped yet. apt install of the local .deb resolves
# the rstudio-server dependencies and runs the package postinst,
# which (re)installs /etc/systemd/system/rstudio-server.service,
# enables it, and starts it via the rstudio-server admin script.
# --allow-downgrades: an explicitly requested older revision (pinning
# an older valid X.Y.Z-N) must apply even when a newer build is
# installed; apt otherwise rejects the downgrade under -y.
# Start the service whenever it is inactive after the package step
# (not only when it was active before): a retry with the same revision
# is skipped by apt as already-newest, so the postinst does not run
# and nothing else starts a service a previous run left inactive.
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades "${tmpdir}/${asset}"
apt-get install -yf
dpkg --configure -a
if ! systemctl is-active --quiet rstudio-server; then
  systemctl start rstudio-server
fi
if ! systemctl is-active --quiet rstudio-server; then
  echo "ERROR: rstudio-server service is not running after install" >&2
  exit 1
fi
echo "Installed RStudio Server ${revision}"
EOF
chmod +x /usr/local/bin/rstudio-server-update
msg_ok "Created RStudio Server Updater"

msg_info "Installing RStudio Server"
$STD /usr/local/bin/rstudio-server-update "${var_rstudio_version:-latest}"
msg_ok "Installed RStudio Server"

motd_ssh
customize
cleanup_lxc

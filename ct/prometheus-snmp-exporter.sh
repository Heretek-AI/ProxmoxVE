#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://prometheus.io/ | Github: https://github.com/prometheus/snmp_exporter

APP="Prometheus SNMP Exporter"
var_tags="${var_tags:-monitoring;prometheus;snmp}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-512}"
var_disk="${var_disk:-2}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-yes}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f /opt/prometheus-snmp-exporter/snmp_exporter ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "prometheus-snmp-exporter" "prometheus/snmp_exporter"; then
    # Fetch and verify the new release BEFORE stopping the service, so a
    # download or checksum failure leaves the running exporter untouched.
    SNMP_EXPORTER_VERSION="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://api.github.com/repos/prometheus/snmp_exporter/releases/latest |
      grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/')"
    [[ "$SNMP_EXPORTER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      msg_error "Could not resolve a valid SNMP Exporter version (got: '${SNMP_EXPORTER_VERSION}')"
      exit 1
    }
    SNMP_EXPORTER_REPO="https://github.com/prometheus/snmp_exporter/releases/download/v${SNMP_EXPORTER_VERSION}"

    case "$(dpkg --print-architecture 2>/dev/null || uname -m)" in
    amd64 | x86_64) SNMP_EXPORTER_ARCH="linux-amd64" ;;
    arm64 | aarch64) SNMP_EXPORTER_ARCH="linux-arm64" ;;
    *)
      msg_error "Unsupported architecture for SNMP Exporter: $(uname -m)"
      exit 1
      ;;
    esac
    SNMP_EXPORTER_TARBALL="snmp_exporter-${SNMP_EXPORTER_VERSION}.${SNMP_EXPORTER_ARCH}.tar.gz"

    msg_info "Downloading SNMP Exporter ${SNMP_EXPORTER_VERSION}"
    SNMP_EXPORTER_TMP="$(mktemp -d)" || {
      msg_error "Could not create a temporary directory; update aborted, service left running"
      exit 1
    }
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${SNMP_EXPORTER_REPO}/${SNMP_EXPORTER_TARBALL}" \
      -o "${SNMP_EXPORTER_TMP}/${SNMP_EXPORTER_TARBALL}" || {
        msg_error "Failed to download ${SNMP_EXPORTER_TARBALL}; update aborted, service left running"
        rm -rf "${SNMP_EXPORTER_TMP}"
        exit 1
      }
    curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 "${SNMP_EXPORTER_REPO}/sha256sums.txt" \
      -o "${SNMP_EXPORTER_TMP}/sha256sums.txt" || {
        msg_error "Failed to download sha256sums.txt; update aborted, service left running"
        rm -rf "${SNMP_EXPORTER_TMP}"
        exit 1
      }
    grep " ${SNMP_EXPORTER_TARBALL}\$" "${SNMP_EXPORTER_TMP}/sha256sums.txt" \
      >"${SNMP_EXPORTER_TMP}/expected.sha256"
    [[ -s "${SNMP_EXPORTER_TMP}/expected.sha256" ]] || {
      msg_error "No checksum entry found for ${SNMP_EXPORTER_TARBALL} in upstream sha256sums.txt; update aborted, service left running"
      rm -rf "${SNMP_EXPORTER_TMP}"
      exit 1
    }
    (cd "${SNMP_EXPORTER_TMP}" && sha256sum -c "expected.sha256" >/dev/null) || {
      msg_error "SHA256 verification failed for ${SNMP_EXPORTER_TARBALL}; update aborted, service left running"
      rm -rf "${SNMP_EXPORTER_TMP}"
      exit 1
    }
    msg_ok "Verified SNMP Exporter package checksum"

    # Preserve the previous binary before stopping/deploying. The operator
    # config (/etc/prometheus-snmp-exporter/snmp.yml) is outside /opt and
    # is not touched by the deploy.
    cp -a /opt/prometheus-snmp-exporter/snmp_exporter "${SNMP_EXPORTER_TMP}/snmp_exporter.previous" || {
      msg_error "Failed to preserve the previous ${APP} binary; update aborted, service left running"
      rm -rf "${SNMP_EXPORTER_TMP}"
      exit 1
    }

    msg_info "Stopping Service"
    systemctl stop prometheus-snmp-exporter
    msg_ok "Stopped Service"

    msg_info "Updating SNMP Exporter"
    if ! tar -xzf "${SNMP_EXPORTER_TMP}/${SNMP_EXPORTER_TARBALL}" -C /opt/prometheus-snmp-exporter --strip-components=1 ||
      [[ ! -x /opt/prometheus-snmp-exporter/snmp_exporter ]]; then
      msg_error "Failed to install update; restoring previous binary."
      if ! cp -a "${SNMP_EXPORTER_TMP}/snmp_exporter.previous" /opt/prometheus-snmp-exporter/snmp_exporter ||
        [[ ! -x /opt/prometheus-snmp-exporter/snmp_exporter ]]; then
        msg_error "Failed to restore previous binary; preserved copy kept at ${SNMP_EXPORTER_TMP}/snmp_exporter.previous (service left stopped)"
        exit 1
      fi
      rm -rf "${SNMP_EXPORTER_TMP}"
      msg_error "Previous binary restored; restarting service."
      systemctl start prometheus-snmp-exporter
      exit 1
    fi
    chmod 0755 /opt/prometheus-snmp-exporter/snmp_exporter
    msg_ok "Updated SNMP Exporter"

    msg_info "Starting Service"
    systemctl start prometheus-snmp-exporter
    msg_ok "Started Service"

    msg_info "Waiting for SNMP Exporter"
    # Bounded poll (~30s budget); each request is capped at 2s so a
    # socket that accepts but never answers cannot hang the update.
    snmp_ready=0
    snmp_deadline=$((SECONDS + 30))
    while ((SECONDS < snmp_deadline)); do
      if curl -fs --connect-timeout 2 --max-time 2 http://127.0.0.1:9116/ >/dev/null 2>&1; then
        snmp_ready=1
        break
      fi
      sleep 1
    done
    rm -rf "${SNMP_EXPORTER_TMP}"
    if [[ "$snmp_ready" != "1" ]]; then
      msg_error "SNMP Exporter did not become ready on port 9116 within ~30 seconds; check: journalctl -u prometheus-snmp-exporter"
      exit 1
    fi
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Prometheus metrics endpoint (not a web UI):${CL}"
echo -e "${TAB}${GATEWAY}${BGN}${IP}:9116/snmp${CL}"
echo -e "${INFO}${YW} Config (replace with snmp_generator output, then restart): /etc/prometheus-snmp-exporter/snmp.yml${CL}"
echo -e "${TAB}${BGN}systemctl restart prometheus-snmp-exporter${CL}"

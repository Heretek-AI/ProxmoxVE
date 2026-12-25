#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: Heretek-AI
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://requesttracker.com/

APP="Request Tracker"
var_tags="${var_tags:-ticketing;helpdesk;perl}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
# Guarantee the slug matches install/request-tracker-install.sh regardless of
# how variables() derives NSAPP/var_install from APP.
NSAPP="request-tracker"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -x /opt/rt6/sbin/rt-server.fcgi ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  RT_VERSION="6.0.4"
  RT_SHA256="0db34899b0462e63c15d0cb23308deac1fe0b84104c65c1e528fedeb52fc33e3"
  RT_TARBALL="rt-${RT_VERSION}.tar.gz"
  RT_URL="https://download.bestpractical.com/pub/rt/release/${RT_TARBALL}"
  RT_SRC_DIR="/usr/local/src/${RT_TARBALL%.tar.gz}"
  # Private scratch dir (0700, created atomically by mktemp): a fixed /tmp
  # path would let a local user plant files (e.g. a GNUmakefile) that root
  # would extract into and build.
  WORK_DIR="$(mktemp -d /tmp/rt-build.XXXXXX)"
  BUILD_DIR="${WORK_DIR}/src"

  msg_info "Downloading ${APP} ${RT_VERSION}"
  curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --remove-on-error -o "${WORK_DIR}/${RT_TARBALL}" "${RT_URL}"
  echo "${RT_SHA256}  ${WORK_DIR}/${RT_TARBALL}" | sha256sum -c - >/dev/null ||
    {
      msg_error "SHA-256 verification failed for downloaded ${APP} tarball; refusing to proceed."
      rm -f "${WORK_DIR}/${RT_TARBALL}"
      rm -rf "${WORK_DIR}" 2>/dev/null || true
      exit 1
    }
  msg_ok "Downloaded ${APP} ${RT_VERSION}"

  msg_info "Extracting ${APP}"
  extract_cleanup() { rm -rf "${WORK_DIR}" 2>/dev/null || true; }
  mkdir -p "${BUILD_DIR}"
  if ! tar -xzf "${WORK_DIR}/${RT_TARBALL}" --strip-components=1 -C "${BUILD_DIR}" || [[ ! -x ${BUILD_DIR}/configure ]]; then
    msg_error "Failed to extract ${APP} tarball."
    extract_cleanup
    exit 1
  fi
  msg_ok "Extracted ${APP}"

  pushd "${BUILD_DIR}" >/dev/null || exit 1
  # catch_errors installed the framework on_exit handler as the EXIT trap;
  # chain (do not replace) it: clean the workspace, then re-enter exit with
  # the original status so on_exit still sees and reports it.
  rt_exit_cleanup() {
    local _rc=$?
    popd >/dev/null 2>&1 || true
    extract_cleanup
    trap - EXIT
    if declare -f on_exit >/dev/null 2>&1; then
      # on_exit reads $? as the exit code, so restore it before calling:
      # a helper returning _rc sets $? without tripping set -e (condition
      # context), and both branches reach on_exit with $? == _rc. The
      # framework on_exit then exits with that code itself.
      _rt_set_rc() { return "$_rc"; }
      if _rt_set_rc; then
        on_exit
      else
        on_exit
      fi
    fi
    exit "$_rc"
  }
  trap 'rt_exit_cleanup' EXIT

  msg_info "Configuring ${APP}"
  if [[ ! -x ./configure ]]; then
    msg_error "Missing configure script in extracted ${APP} sources."
    exit 1
  fi
  if ! ./configure \
    --prefix=/opt/rt6 \
    --with-db-type=MariaDB \
    --with-web-handler=fastcgi \
    --with-web-user=www-data \
    --with-web-group=www-data \
    --with-rt-group=www-data \
    --with-db-database=rt6 \
    --with-db-rt-user=rt_user >/dev/null; then
    msg_error "Configuring ${APP} failed."
    exit 1
  fi
  msg_ok "Configured ${APP}"

  msg_info "Installing Perl Dependencies"
  # Same flags as the installer: plain make fixdeps/make testdeps pass
  # no flags, so rt-test-dependencies defaults to SQLite and never
  # installs/checks DBD::mysql. cpanminus (RT_FIX_DEPS_CMD=cpanm) honors
  # the DBD::mysql version range; the CPAN shell ignores ranges.
  if ! RT_FIX_DEPS_CMD=cpanm perl sbin/rt-test-dependencies --install --with-mariadb --with-fastcgi >/dev/null 2>&1; then
    msg_error "Installing Perl dependencies for ${APP} failed."
    exit 1
  fi
  perl sbin/rt-test-dependencies --with-mariadb --with-fastcgi >/dev/null || {
    msg_error "Perl dependency check for ${APP} still failing after fixdeps."
    exit 1
  }
  msg_ok "Installed Perl Dependencies"

  # Capture the installed RT version before make install replaces the
  # binaries: rt-setup-database selects migrations from the *starting*
  # version, so passing the target (6.0.4) made it report "up to date"
  # and skip every migration for an older database. Refuse to continue
  # when the version cannot be determined, before anything is replaced
  # (Apache is not stopped yet either).
  RT_PENDING_UPGRADE_FILE="/opt/rt6/etc/.pending-upgrade-from"
  RT_PENDING_RESUMED=0
  if [[ -f "$RT_PENDING_UPGRADE_FILE" ]]; then
    RT_PENDING_RESUMED=1
    # A previous attempt replaced the binaries but its database upgrade
    # did not finish: Generated.pm now reports the target version, so
    # trusting it would make rt-setup-database skip the missing
    # migrations and report success. Resume from the recorded version --
    # but only after the operator restores the pre-upgrade backup if the
    # earlier attempt got partway through: committed DDL cannot be
    # replayed (see the confirmation/failure guidance below).
    INSTALLED_RT_VERSION="$(cat "$RT_PENDING_UPGRADE_FILE" 2>/dev/null || true)"
    if [[ ! "$INSTALLED_RT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Pending ${APP} upgrade record at ${RT_PENDING_UPGRADE_FILE} is invalid ('${INSTALLED_RT_VERSION}'); refusing to update."
      exit 1
    fi
  else
    INSTALLED_RT_VERSION="$(sed -n "s/.*VERSION = '\([0-9.]*\)';.*/\1/p" /opt/rt6/lib/RT/Generated.pm 2>/dev/null | head -n 1)"
    if [[ ! "$INSTALLED_RT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      msg_error "Could not determine installed ${APP} version from /opt/rt6/lib/RT/Generated.pm; refusing to update."
      exit 1
    fi
    # Persist the starting version BEFORE make install replaces
    # Generated.pm (etc/ survives the install, like RT_SiteConfig.pm);
    # the record is removed only after the database upgrade succeeds.
    mkdir -p "$(dirname "$RT_PENDING_UPGRADE_FILE")"
    printf '%s\n' "$INSTALLED_RT_VERSION" >"$RT_PENDING_UPGRADE_FILE" ||
      {
        msg_error "Could not record pending ${APP} upgrade-from ${INSTALLED_RT_VERSION} at ${RT_PENDING_UPGRADE_FILE}; refusing to update."
        exit 1
      }
  fi

  msg_info "Updating ${APP} ${RT_VERSION}"
  # A real version change needs RT's backup confirmation: upstream asks
  # interactively unless --force is given, and </dev/null makes that
  # prompt fail. Obtain explicit operator confirmation FIRST, before
  # stopping Apache or replacing the binaries, so declining (or EOF)
  # leaves the existing installation intact. A same-version update
  # bypasses upstream's prompt entirely, so it needs no confirmation.
  # A pending record means a previous attempt already failed mid-upgrade:
  # its earlier migrations may have committed (MySQL/MariaDB DDL commits
  # implicitly), so replaying them --upgrade-from the recorded version
  # would fail on duplicate columns/tables. A retry there must restore
  # the pre-upgrade backup first; declining is also safe (binaries are
  # already replaced by that earlier attempt, but nothing new changes).
  if [[ "$INSTALLED_RT_VERSION" != "$RT_VERSION" ]]; then
    msg_warn "Upgrading the ${APP} database from ${INSTALLED_RT_VERSION} to ${RT_VERSION}. Back up the database first (for example mariadb-dump rt6 > /root/rt-backup.sql), then confirm."
    if [[ "$RT_PENDING_RESUMED" == "1" ]]; then
      msg_warn "A previous ${APP} upgrade attempt did not finish. If it failed during the database upgrade, some migrations may already have committed; restore the pre-upgrade database backup before retrying, or the retry will replay them and fail."
    fi
    RT_UPGRADE_CONFIRM=""
    read -r -p "Continue with the database upgrade? [y/N] " RT_UPGRADE_CONFIRM || RT_UPGRADE_CONFIRM=""
    case "$RT_UPGRADE_CONFIRM" in
    y | Y | yes | YES) ;;
    *)
      msg_error "${APP} update from ${INSTALLED_RT_VERSION} was not confirmed; aborting without changing the installation. The pending upgrade record at ${RT_PENDING_UPGRADE_FILE} is retained so a retry resumes the migration."
      exit 1
      ;;
    esac
  fi
  # Record whether Apache was running so a failure below restores exactly
  # that state: restart a running service, but never start one the
  # operator had deliberately stopped.
  APACHE_WAS_ACTIVE=0
  if systemctl is-active --quiet apache2; then
    APACHE_WAS_ACTIVE=1
  fi
  systemctl stop apache2 >/dev/null 2>&1 || true
  if ! make install >/dev/null 2>&1; then
    msg_error "Installing updated ${APP} failed."
    # The EXIT trap only runs popd/cleanup, so restore Apache here;
    # otherwise RT stays offline until an operator starts it by hand.
    if [[ "$APACHE_WAS_ACTIVE" == "1" ]]; then
      systemctl start apache2 >/dev/null 2>&1 || true
    fi
    exit 1
  fi
  msg_ok "Updated ${APP} binaries, preserving /opt/rt6/etc/RT_SiteConfig.pm"

  msg_info "Upgrading ${APP} Database"
  if ! /opt/rt6/sbin/rt-setup-database --action upgrade --upgrade-from "$INSTALLED_RT_VERSION" --dba-user root --force </dev/null >/dev/null 2>&1; then
    msg_error "Database upgrade for ${APP} from ${INSTALLED_RT_VERSION} failed. Do NOT simply re-run the upgrade: earlier migrations may already have committed (MySQL/MariaDB DDL commits implicitly) and replaying them fails on duplicate columns/tables. Restore the pre-upgrade database backup (for example mariadb-dump rt6 taken before this update), then re-run this update; the pending upgrade record at ${RT_PENDING_UPGRADE_FILE} is retained for that retry. If the failure happened before any database change, restoring is unnecessary and a plain retry is safe."
    if [[ "$APACHE_WAS_ACTIVE" == "1" ]]; then
      systemctl start apache2 >/dev/null 2>&1 || true
    fi
    exit 1
  fi
  rm -f "$RT_PENDING_UPGRADE_FILE"
  msg_ok "Upgraded ${APP} Database"

  msg_info "Restarting Apache"
  systemctl restart apache2 || {
    msg_error "Failed to restart apache2 after ${APP} update."
    exit 1
  }
  msg_ok "Restarted Apache"

  popd >/dev/null || true
  extract_cleanup
  msg_ok "Updated successfully!"
  exit
}

start
build_container
description

# The footer is built as one printf -v string (colour vars as %s
# args, reset hoisted into CL_RESET) and printed with a single echo,
# so no string literal is repeated per line (Sonar shell:S1192).
# RT serves plain HTTP, so the address is scheme-less (Sonar
# shell:S5332).
readonly CL_RESET="${CL}"
msg_ok "Completed Successfully!\n"
printf -v _cs_footer '%s%s%s setup has been successfully initialized!%s\n%s%s Access it using the following URL:%s\n%s%s%s%s\n%s%s The RT superuser is %s; its one-time password was printed during installation and stored in /root/.rt-root-password.%s' \
  "${CREATING}" "${GN}" "${APP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "${CL_RESET}" \
  "${TAB}" "${GATEWAY}" "${IP}" "${CL_RESET}" \
  "${INFO}" "${YW}" "'root'" "${CL_RESET}"
echo -e "${_cs_footer}"

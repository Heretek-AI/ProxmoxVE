#!/usr/bin/env bash
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
# shellcheck disable=SC1090
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/gufo-org/gufo

APP="Gufo"
var_tags="${var_tags:-ai;llm;inference;rocm}"
var_cpu="${var_cpu:-8}"
var_ram="${var_ram:-49152}"
var_disk="${var_disk:-120}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_gpu="${var_gpu:-yes}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage

  # Warn only when the GPU device nodes are missing inside the container.
  if [[ ! -e /dev/kfd ]]; then
    msg_warn "Warning: /dev/kfd is missing inside the container; Gufo needs GPU passthrough for ROCm"
  fi
  if ! ls /dev/dri/renderD* >/dev/null 2>&1; then
    msg_warn "Warning: no /dev/dri/renderD* node found inside the container; Gufo needs GPU passthrough for ROCm"
  fi

  # Legacy Homebrew installs (preserved from the #48 line): containers
  # provisioned via the brew bottle keep updating that way until they
  # are reinstalled tap-first. A failed brew update aborts without a
  # restart, exactly as on main. The resource gate below applies only
  # to the source-build path: prebuilt bottle/tap upgrades build
  # nothing, and the raised defaults must not block unattended updates
  # of LXCs provisioned smaller than the new defaults.
  # The Homebrew branch requires the brew bottle to be the ACTIVE binary:
  # a tap-first install leaves the formula installed and /usr/local/bin/gufo
  # pointing at the tap binary, so matching `brew list` alone would upgrade
  # the unused formula, restart the tap binary, and falsely report success.
  if [[ -x /home/linuxbrew/.linuxbrew/bin/brew ]] && su - linuxbrew -c "/home/linuxbrew/.linuxbrew/bin/brew list heretek-ai/tap/gufo" &>/dev/null && [[ -x /home/linuxbrew/.linuxbrew/bin/gufo && "$(readlink -f /usr/local/bin/gufo 2>/dev/null)" == "$(readlink -f /home/linuxbrew/.linuxbrew/bin/gufo 2>/dev/null)" ]]; then
    msg_info "Updating ${APP} via Homebrew"
    if ! su - linuxbrew -c "HOMEBREW_NO_AUTO_UPDATE=0 /home/linuxbrew/.linuxbrew/bin/brew update && /home/linuxbrew/.linuxbrew/bin/brew upgrade heretek-ai/tap/gufo"; then
      msg_error "Homebrew update/upgrade failed; not restarting ${APP}."
      exit 1
    fi
    if su - linuxbrew -c "/home/linuxbrew/.linuxbrew/bin/brew list heretek-ai/tap/gufo-ds41" &>/dev/null; then
      if ! su - linuxbrew -c "/home/linuxbrew/.linuxbrew/bin/brew upgrade heretek-ai/tap/gufo-ds41"; then
        msg_error "Homebrew upgrade of gufo-ds41 failed; not restarting ${APP}."
        exit 1
      fi
    fi
    msg_ok "Updated ${APP}"

    msg_info "Restarting Service"
    systemctl restart gufo
    msg_ok "Restarted Service"
    msg_ok "Updated successfully!"
    exit
  fi

  # Tap installs keep tap-pkg.func inside the container at install time.
  # A tap tree can remain after install rejected it (binary load check)
  # and selected Nix, so tree presence alone does not mean tap is the
  # active backend. The active backend is where /usr/local/bin/gufo --
  # the service ExecStart -- resolves: only take the tap update path
  # when it points at the tap binary.
  #
  # The tap prefix is the TAP_ROOT persisted by the installer (an
  # operator may install under e.g. TAP_ROOT=/srv/gufo-tap, which
  # creates no gufo-build, so defaulting to /opt/gufo-tap here would
  # miss the install entirely). Installs predating the persisted file
  # derive the prefix from the active symlink target. TAP_ROOT is set
  # before sourcing because tap-pkg.func defaults it to /opt.
  gufo_tap_root_file="/usr/local/lib/heretek/gufo-tap-root"
  if [[ -z "${TAP_ROOT:-}" && -s "$gufo_tap_root_file" ]]; then
    TAP_ROOT="$(cat "$gufo_tap_root_file" 2>/dev/null || true)"
  fi
  if [[ -z "${TAP_ROOT:-}" && -L /usr/local/bin/gufo ]]; then
    gufo_link_target="$(readlink /usr/local/bin/gufo 2>/dev/null || true)"
    if [[ "$gufo_link_target" == */gufo/current/bin/gufo ]]; then
      TAP_ROOT="${gufo_link_target%/gufo/current/bin/gufo}"
    fi
  fi
  export TAP_ROOT="${TAP_ROOT:-/opt/gufo-tap}"
  gufo_tap_bin="${TAP_ROOT}/gufo/current/bin/gufo"
  # Acquire the container-level update lock BEFORE inspecting the active
  # candidate: tap_pkg_update takes only per-package locks, and while
  # update A holds the container lock it may have switched `current` to a
  # checksum-valid package whose binary is not executable. A second run
  # checking `-x` before locking would then fail the check and never reach
  # flock, reporting "no installation" (or entering the Debian updater)
  # instead of failing fast. Fail fast instead of interleaving restores.
  gufo_tap_update_active=0
  if [[ -s /usr/local/lib/heretek/tap-pkg.func ]]; then
    exec 8>"${TAP_ROOT}/.gufo-update.lock"
    if ! flock -n 8; then
      msg_error "Another ${APP} tap update is already in progress; aborting"
      exit 1
    fi
    if [[ -x "$gufo_tap_bin" &&
      "$(readlink -f /usr/local/bin/gufo 2>/dev/null)" == "$(readlink -f "$gufo_tap_bin" 2>/dev/null)" ]]; then
      gufo_tap_update_active=1
    fi
  fi
  if [[ "$gufo_tap_update_active" == "1" ]]; then
    # shellcheck disable=SC1091
    source /usr/local/lib/heretek/tap-pkg.func
    msg_info "Updating ${APP} from the Heretek tap"
    # Snapshot the accepted targets before updating: tap_pkg_update
    # swaps `current` on checksum alone, so a candidate that cannot
    # load must roll both packages back to these targets (the service
    # keeps running on the old binary; no restart happens).
    gufo_saved_target=""
    gufo_saved_previous=""
    for gufo_saved_pkg in rocm-runtime gufo; do
      if [[ -L "${TAP_ROOT}/${gufo_saved_pkg}/current" ]]; then
        gufo_saved_target+="${gufo_saved_pkg}:$(readlink "${TAP_ROOT}/${gufo_saved_pkg}/current")"$'\n'
      else
        gufo_saved_target+="${gufo_saved_pkg}:"$'\n'
      fi
      if [[ -s "${TAP_ROOT}/${gufo_saved_pkg}/.previous" ]]; then
        gufo_saved_previous+="${gufo_saved_pkg}:$(cat "${TAP_ROOT}/${gufo_saved_pkg}/.previous")"$'\n'
      else
        gufo_saved_previous+="${gufo_saved_pkg}:"$'\n'
      fi
    done
    # Snapshot the accepted Gufo lib/ before the ROCm merge below mutates
    # it in place: when only ROCm changes, tap_pkg_update reuses the
    # accepted Gufo version directory, so restoring the `current` symlink
    # alone would leave the merged (rejected) libraries behind.
    gufo_saved_gufo_target=""
    while IFS=: read -r restore_name restore_value; do
      [[ "$restore_name" == "gufo" ]] && gufo_saved_gufo_target="$restore_value"
    done <<<"$gufo_saved_target"
    gufo_lib_backup_dir="$(mktemp -d --suffix=.deb "${TMPDIR:-/tmp}/gufo-lib-backup.XXXXXX")" || {
      msg_error "Could not snapshot the current Gufo libraries; aborting tap update"
      exit 1
    }
    gufo_lib_backup_had_lib=0
    if [[ -n "$gufo_saved_gufo_target" && -d "${TAP_ROOT}/gufo/${gufo_saved_gufo_target}/lib" ]]; then
      if cp -a "${TAP_ROOT}/gufo/${gufo_saved_gufo_target}/lib/." "$gufo_lib_backup_dir/"; then
        gufo_lib_backup_had_lib=1
      else
        rm -rf "$gufo_lib_backup_dir"
        msg_error "Could not snapshot the current Gufo libraries; aborting tap update"
        exit 1
      fi
    fi
    # Restore one package to its snapshotted target/.previous (see the
    # snapshot loop above). A swap overwrites .previous with the
    # outgoing target, so .previous is restored after `current`.
    gufo_tap_restore_previous() {
      local restore_pkg="$1" restore_target="" restore_name="" gufo_lib_dir="" gufo_restore_failed=0
      while IFS=: read -r restore_name restore_value; do
        [[ "$restore_name" == "$restore_pkg" ]] && restore_target="$restore_value"
      done <<<"$gufo_saved_target"
      if [[ -z "$restore_target" ]]; then
        rm -f "${TAP_ROOT}/${restore_pkg}/current"
      else
        rm -f "${TAP_ROOT}/${restore_pkg}/.current.new"
        ln -s "$restore_target" "${TAP_ROOT}/${restore_pkg}/.current.new"
        mv -Tf "${TAP_ROOT}/${restore_pkg}/.current.new" "${TAP_ROOT}/${restore_pkg}/current"
      fi
      while IFS=: read -r restore_name restore_value; do
        [[ "$restore_name" == "$restore_pkg" ]] && restore_target="$restore_value"
      done <<<"$gufo_saved_previous"
      if [[ -z "$restore_target" ]]; then
        rm -f "${TAP_ROOT}/${restore_pkg}/.previous"
      else
        printf '%s\n' "$restore_target" >"${TAP_ROOT}/${restore_pkg}/.previous"
      fi
      # Undo any in-place ROCm library merge into the accepted Gufo
      # version directory (see the lib snapshot above). A failed restore
      # copy can leave a partial library behind: record it so the caller
      # retains the backup for manual recovery instead of deleting it in
      # common cleanup (and never starts Gufo on the incomplete library
      # without saying so).
      if [[ "$restore_pkg" == "gufo" && -n "${gufo_saved_gufo_target:-}" ]]; then
        gufo_lib_dir="${TAP_ROOT}/gufo/${gufo_saved_gufo_target}/lib"
        if [[ "${gufo_lib_backup_had_lib:-0}" == "1" ]]; then
          mkdir -p "$gufo_lib_dir" || gufo_restore_failed=1
          if [[ "$gufo_restore_failed" != "1" ]]; then
            cp -a "$gufo_lib_backup_dir/." "$gufo_lib_dir/" || gufo_restore_failed=1
          fi
        else
          rm -rf "$gufo_lib_dir" || gufo_restore_failed=1
        fi
      fi
      return "$gufo_restore_failed"
    }
    # Rollback helper for every rejection below: restore both packages,
    # remembering a failed lib restore so the backup is retained.
    gufo_restore_failed_any=0
    gufo_tap_rollback_both() {
      gufo_tap_restore_previous gufo || gufo_restore_failed_any=1
      gufo_tap_restore_previous rocm-runtime || gufo_restore_failed_any=1
    }
    if tap_pkg_update rocm-runtime latest "${TAP_ARCH:-linux-x86_64}" && tap_pkg_update gufo latest "${TAP_ARCH:-linux-x86_64}"; then
      # Checked merge step, before the ldd gate: a failed mkdir/cp must
      # roll both packages back like every other rejection, not abort
      # (errexit) past the restore or load an incomplete library set.
      if ! mkdir -p "${TAP_ROOT}/gufo/current/lib" || ! cp -a "${TAP_ROOT}/rocm-runtime/current/lib/." "${TAP_ROOT}/gufo/current/lib/"; then
        gufo_tap_rollback_both
        msg_error "Failed to merge ROCm libraries into the Gufo package; restored the previous version"
      # Same loadability gate as the installer: ldd must exit 0 and
      # report no missing library, checked on the merged candidate
      # before restarting. On failure restore the accepted targets
      # and keep the running service untouched.
      elif [[ -x "$gufo_tap_bin" ]] && ldd_output="$(ldd "$gufo_tap_bin" 2>&1)" && ! grep -q 'not found' <<<"$ldd_output"; then
        # Both package selections have already switched: the metadata
        # writes below must stay inside the rollback path. A failed
        # write (e.g. disk full) under errexit would exit before restart
        # or rollback, leaving the new selection for the next start.
        # Avoid rewriting an already-correct service link (a needless
        # relink is one more failure/removal window for no benefit).
        gufo_link_ok=1
        if [[ "$(readlink -f /usr/local/bin/gufo 2>/dev/null)" != "$(readlink -f "$gufo_tap_bin" 2>/dev/null)" ]]; then
          ln -sf "${TAP_ROOT}/gufo/current/bin/gufo" /usr/local/bin/gufo || gufo_link_ok=0
        fi
        if [[ "$gufo_link_ok" != "1" ]] ||
          ! printf '%s\n' "$TAP_ROOT" >"$gufo_tap_root_file" ||
          ! echo "tap" >"${HOME:-/root}/.gufo"; then
          gufo_tap_rollback_both
          msg_error "Failed to record the updated ${APP} package selection; restored the previous version"
        else
          msg_ok "Updated ${APP}"
          msg_info "Restarting Service"
          if systemctl restart gufo; then
            # Type=simple: restart returns at fork, before execve. A
            # candidate can pass ldd yet exit during startup
            # (Restart=on-failure only retries the same candidate).
            # Confirm the service stays active before discarding the
            # rollback backup and reporting success.
            gufo_startup_ok=0
            for _ in 1 2 3 4 5 6; do
              if systemctl is-active --quiet gufo; then
                gufo_startup_ok=1
                break
              fi
              sleep 2
            done
            if [[ "$gufo_startup_ok" == "1" ]]; then
              msg_ok "Restarted Service"
              msg_ok "Updated successfully!"
              rm -rf "$gufo_lib_backup_dir"
              exit
            fi
            msg_error "${APP} did not stay active after restart on the updated binary; restoring the previous version"
          else
            msg_error "Failed to restart ${APP} on the updated binary; restoring the previous version"
          fi
          # The package selections have already swapped: restore the
          # accepted selection, try to start it again, and still report
          # the update itself as failed.
          gufo_tap_rollback_both
          # Never start on an incompletely restored library set: the
          # retained backup message below reports manual recovery.
          if [[ "$gufo_restore_failed_any" != "1" ]]; then
            systemctl start gufo || true
          fi
        fi
      else
        gufo_tap_rollback_both
        msg_error "Updated ${APP} binary does not load cleanly; restored the previous version"
      fi
    else
      gufo_tap_rollback_both
    fi
    if [[ "$gufo_restore_failed_any" == "1" ]]; then
      msg_error "Failed to restore the Gufo libraries; backup retained at ${gufo_lib_backup_dir} for manual recovery"
    else
      rm -rf "$gufo_lib_backup_dir"
    fi
    msg_error "Tap update failed; keeping the current ${APP} install"
    exit 1
  fi

  if dpkg-query -W -f='${Status}' gufo >/dev/null 2>&1 && [[ ! -x /usr/local/bin/gufo-build ]]; then
    # Package install: upgrade through apt and restart the service.
    # Older builds stored the full Debian version (0.42.0-1); the upstream
    # tag is 0.42.0, so normalize the marker or every run looks like an update.
    if [[ -f "${HOME:-/root}/.gufo" ]]; then
      GUFO_STORED=$(cat "${HOME:-/root}/.gufo")
      printf '%s\n' "${GUFO_STORED%%-*}" >"${HOME:-/root}/.gufo"
    fi
    if check_for_gh_release "gufo" "gufo-org/gufo"; then
      msg_info "Updating ${APP}"
      apt_update_safe
      $STD apt-get install -y --only-upgrade gufo
      RELEASE=$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)
      [[ -n "$RELEASE" ]] && echo "${RELEASE%%-*}" >"${HOME:-/root}/.gufo"
      systemctl restart gufo
      msg_ok "Updated ${APP} to ${RELEASE:-latest version}"
    fi
    msg_ok "Updated successfully!"
    exit
  fi

  if [[ -x /usr/local/bin/gufo-build ]]; then
    check_container_resources
    # Legacy Nix install: migrate to the upstream Debian package. The
    # existing environment file and downloaded models stay in place.
    msg_info "Migrating ${APP} from the Nix build to the Debian package"
    confirm_external_installer "https://apt.gufo.blog/" "https://apt.gufo.blog/gufo-archive-keyring.deb"
    $STD apt-get install -y ca-certificates curl gnupg jq
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      https://stable.repo.amd.com/rocm/gpg/packages.gpg | gpg --batch --yes --dearmor -o /etc/apt/keyrings/amdrocm.gpg
    chmod a+r /etc/apt/keyrings/amdrocm.gpg
    printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/amdrocm.gpg] https://stable.repo.amd.com/rocm/core/packages/debian13/ stable main\n' \
      >/etc/apt/sources.list.d/amdrocm.list
    GUFO_KEYRING_TMP=$(mktemp --suffix=.deb)
    curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 30 --max-time 60 \
      -o "$GUFO_KEYRING_TMP" https://apt.gufo.blog/gufo-archive-keyring.deb
    $STD apt-get install -y "$GUFO_KEYRING_TMP"
    rm -f "$GUFO_KEYRING_TMP"
    apt_update_safe
    $STD apt-get install -y gufo
    rm -f /usr/local/bin/gufo-build
    rm -f /opt/gufo/result
    # Legacy env files carry --api-key in GUFO_SERVER_ARGS, which the .deb
    # binary rejects; strip it (and its value) before the service restart.
    if [[ -f /opt/gufo/gufo.env ]]; then
      sed -i 's/--api-key [^ ]*//g' /opt/gufo/gufo.env
    fi
    if [[ -f /etc/systemd/system/gufo.service ]]; then
      sed -i "s|^ExecStart=.*|ExecStart=/usr/bin/gufo serve --host \${GUFO_HOST} --port \${GUFO_PORT} \$GUFO_SERVER_ARGS \$GUFO_MODALITY --model \${GUFO_MODEL} \$GUFO_ARGS|" /etc/systemd/system/gufo.service
      grep -q '^LimitMEMLOCK=' /etc/systemd/system/gufo.service || sed -i '/^LimitNOFILE=/a LimitMEMLOCK=infinity' /etc/systemd/system/gufo.service
      systemctl daemon-reload
    fi
    RELEASE=$(dpkg-query -W -f='${Version}' gufo 2>/dev/null || true)
    [[ -n "$RELEASE" ]] && echo "${RELEASE%%-*}" >"${HOME:-/root}/.gufo"
    systemctl restart gufo
    msg_ok "Migrated ${APP} to the Debian package${RELEASE:+ ${RELEASE}}"
    msg_ok "Updated successfully!"
    exit
  fi

  msg_error "No ${APP} Installation Found!"
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} OpenAI-compatible API (after the model download finishes):${CL}"
# In-container plain-HTTP API: the upstream server has no TLS listener, so
# this endpoint must stay clear-text; keep it on a trusted LAN /
# network-restricted container only. Printed scheme-less (host:port/path).
echo -e "${TAB}${GATEWAY}${BGN}${IP}:8080/v1${CL}"
echo -e "${INFO}${YW} Gufo ignores API keys; any Bearer token is accepted (no key is generated).${CL}"
echo -e "${INFO}${YW} Model and server options: /opt/gufo/gufo.env${CL}"

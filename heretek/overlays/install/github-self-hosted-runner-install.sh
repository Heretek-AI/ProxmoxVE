#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/actions/runner

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

RUNNER_DIR="/opt/actions-runner"
RUNNER_USER="runner"

# Prompt pattern (CONTRIBUTING): read the var first, prompt only when unset.
# Prompts run only on a TTY so unattended/E2E installs never block on stdin;
# an empty URL/token in unattended mode skips registration (offline waiver).
if [[ -z "${var_github_runner_url:-}" && -t 0 ]]; then
  read -r -p "${TAB3}GitHub repository or organization URL (e.g. https://github.com/owner/repo): " var_github_runner_url
fi
if [[ -z "${var_github_runner_token:-}" && -t 0 ]]; then
  read -r -s -p "${TAB3}GitHub runner registration token: " var_github_runner_token
  printf '\n'
fi
if [[ -z "${var_github_runner_name:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Runner name [leave blank for hostname]: " var_github_runner_name
fi
if [[ -z "${var_github_runner_labels:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Additional runner labels (comma-separated, blank for defaults): " var_github_runner_labels
fi
if [[ -z "${var_github_runner_workdir:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Runner work directory [/opt/actions-runner/_work]: " var_github_runner_workdir
fi

var_github_runner_name="${var_github_runner_name:-$(hostname)}"
var_github_runner_workdir="${var_github_runner_workdir:-/opt/actions-runner/_work}"

msg_info "Installing Dependencies"
$STD apt install -y \
  git \
  gh
msg_ok "Installed Dependencies"

NODE_VERSION="24" setup_nodejs

msg_info "Creating runner user (no sudo)"
if id -u "$RUNNER_USER" >/dev/null 2>&1; then
  msg_ok "Runner user already exists"
else
  useradd -m -s /bin/bash "$RUNNER_USER"
  msg_ok "Runner user ready"
fi

fetch_and_deploy_gh_release "actions-runner" "actions/runner" "prebuild" "latest" "$RUNNER_DIR" "actions-runner-linux-$(arch_resolve "x64" "arm64")-*.tar.gz"

msg_info "Setting ownership for runner user"
chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIR"
msg_ok "Ownership set"

if [[ -z "${var_github_runner_url:-}" || -z "${var_github_runner_token:-}" ]]; then
  msg_warn "No runner URL/token configured; skipping registration (unattended/offline installs stay usable)."
  msg_warn "Register later inside the container:"
  msg_warn "  cd ${RUNNER_DIR} && sudo -u ${RUNNER_USER} ./config.sh --url <URL> --token <TOKEN> --name <NAME> --work ${var_github_runner_workdir}"
  msg_warn "  sudo -u ${RUNNER_USER} cp bin/runsvc.sh runsvc.sh, write the unit from bin/actions.runner.service.template (User=${RUNNER_USER}) to /etc/systemd/system/actions.runner.${RUNNER_USER}.<NAME>.service, then:"
  msg_warn "  sudo systemctl daemon-reload && sudo systemctl enable --now actions.runner.${RUNNER_USER}.<NAME>.service"
else
  if ! [[ "$var_github_runner_url" =~ ^https://github\.com/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)?$ ]]; then
    msg_error "Invalid runner URL (expected https://github.com/<owner>[/<repo>]): ${var_github_runner_url}"
    exit 1
  fi
  if ! [[ "$var_github_runner_name" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
    msg_error "Invalid runner name."
    exit 1
  fi
  if [[ -n "${var_github_runner_labels:-}" ]] && ! [[ "$var_github_runner_labels" =~ ^[A-Za-z0-9][A-Za-z0-9,._-]*$ ]]; then
    msg_error "Invalid runner labels."
    exit 1
  fi
  if ! [[ "$var_github_runner_workdir" =~ ^/opt/actions-runner(/[A-Za-z0-9._-]+)+$ ]] || [[ "$var_github_runner_workdir" == *".."* ]]; then
    msg_error "Invalid work directory (must be under ${RUNNER_DIR})."
    exit 1
  fi
  case "$var_github_runner_token" in
  *[[:space:]]*)
    msg_error "Invalid runner token (whitespace not allowed)."
    exit 1
    ;;
  esac

  msg_info "Registering runner with GitHub"
  mkdir -p "$var_github_runner_workdir"
  chown "$RUNNER_USER:$RUNNER_USER" "$var_github_runner_workdir"
  # Pass the token via ACTIONS_RUNNER_INPUT_TOKEN (upstream Runner.Listener
  # reads ACTIONS_RUNNER_INPUT_* env args as a fallback to flags, masks the
  # value as a secret, and removes it from its environment) instead of a
  # token flag: argv is world-readable via /proc/<pid>/cmdline while
  # registration runs, whereas environ is owner-only. The export lives in
  # the subshell only; runuser -u preserves env except HOME/SHELL. Residual:
  # root and the runner user can still read the config process's environ
  # during registration — accepted, token is single-use and short-lived.
  if [[ -n "${var_github_runner_labels:-}" ]]; then
    # shellcheck disable=SC2030,SC2031 # subshell-scoped export is intentional
    (cd "$RUNNER_DIR" && export ACTIONS_RUNNER_INPUT_TOKEN="$var_github_runner_token" && runuser -u "$RUNNER_USER" -- ./config.sh --unattended --replace --url "$var_github_runner_url" --name "$var_github_runner_name" --labels "$var_github_runner_labels" --work "$var_github_runner_workdir")
  else
    # shellcheck disable=SC2030,SC2031 # subshell-scoped export is intentional
    (cd "$RUNNER_DIR" && export ACTIONS_RUNNER_INPUT_TOKEN="$var_github_runner_token" && runuser -u "$RUNNER_USER" -- ./config.sh --unattended --replace --url "$var_github_runner_url" --name "$var_github_runner_name" --work "$var_github_runner_workdir")
  fi
  msg_ok "Runner registered"

  # The registration token itself is never stored beyond config.sh's own
  # credential files; tighten them and drop the variable immediately.
  unset var_github_runner_token
  for cred in .credentials .credentials_rsaparams; do
    if [[ -f "$RUNNER_DIR/$cred" ]]; then
      chmod 600 "$RUNNER_DIR/$cred"
      chown "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIR/$cred"
    fi
  done

  msg_info "Installing runner service"
  # Write the systemd unit ourselves (upstream template
  # bin/actions.runner.service.template, placeholders filled with
  # the validated runner name) instead of executing the service
  # script as root: that script lives in the runner-owned install
  # dir, so a workflow running as ${RUNNER_USER} could replace it
  # between registration and any later root-run update. The unit
  # file is root-owned in /etc/systemd/system and systemd runs
  # runsvc.sh as the unprivileged runner user (User=), so no
  # runner-writable code ever executes as root.
  runner_unit="actions.runner.${RUNNER_USER}.${var_github_runner_name}.service"
  cat >"/etc/systemd/system/${runner_unit}" <<EOF
[Unit]
Description=GitHub Actions Runner (${RUNNER_USER}.${var_github_runner_name})
After=network-online.target

[Service]
ExecStart=${RUNNER_DIR}/runsvc.sh
User=${RUNNER_USER}
WorkingDirectory=${RUNNER_DIR}
KillMode=process
KillSignal=SIGTERM
TimeoutStopSec=5min

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "/etc/systemd/system/${runner_unit}"
  cp "$RUNNER_DIR/bin/runsvc.sh" "$RUNNER_DIR/runsvc.sh"
  chown "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIR/runsvc.sh"
  chmod 755 "$RUNNER_DIR/runsvc.sh"
  printf '%s\n' "$runner_unit" | runuser -u "$RUNNER_USER" -- tee "$RUNNER_DIR/.service" >/dev/null
  systemctl daemon-reload
  systemctl enable "$runner_unit"
  systemctl start "$runner_unit"
  msg_ok "Runner service started"
fi

motd_ssh
customize
cleanup_lxc

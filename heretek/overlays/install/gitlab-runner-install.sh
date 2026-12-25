#!/usr/bin/env bash

# Author: BillyOutlast
# License: MIT | https://github.com/Heretek-AI/ProxmoxVE/raw/main/LICENSE
# Source: https://gitlab.com/gitlab-org/gitlab-runner | Docs: https://docs.gitlab.com/runner/

COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"
source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

RUNNER_CONFIG="/etc/gitlab-runner/config.toml"

# Prompt pattern (CONTRIBUTING): read the var first, prompt only when unset.
# Prompts run only on a TTY so unattended/E2E installs never block on stdin;
# an empty URL/token in unattended mode skips registration (offline waiver:
# E2E runs with no token, service installed but unregistered).
if [[ -z "${var_gitlab_runner_url:-}" && -t 0 ]]; then
  read -r -p "${TAB3}GitLab instance URL (e.g. https://gitlab.com): " var_gitlab_runner_url
fi
if [[ -z "${var_gitlab_runner_token:-}" && -t 0 ]]; then
  read -r -s -p "${TAB3}GitLab runner authentication token (glrt-...): " var_gitlab_runner_token
  printf '\n'
fi
if [[ -z "${var_gitlab_runner_name:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Runner name [leave blank for hostname]: " var_gitlab_runner_name
fi
if [[ -z "${var_gitlab_runner_executor:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Runner executor [docker]: " var_gitlab_runner_executor
fi
if [[ "${var_gitlab_runner_executor:-}" == "ssh" && -z "${var_gitlab_runner_ssh_host:-}" && -t 0 ]]; then
  read -r -p "${TAB3}SSH host for the ssh executor: " var_gitlab_runner_ssh_host
fi
if [[ -z "${var_gitlab_runner_docker_image:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Default Docker image [alpine:latest]: " var_gitlab_runner_docker_image
fi
if [[ -z "${var_gitlab_runner_docker_privileged:-}" && -t 0 ]]; then
  read -r -p "${TAB3}Run Docker executor privileged? [false] (needed for Docker-in-Docker): " var_gitlab_runner_docker_privileged
fi

var_gitlab_runner_name="${var_gitlab_runner_name:-$(hostname)}"
var_gitlab_runner_executor="${var_gitlab_runner_executor:-docker}"
var_gitlab_runner_docker_image="${var_gitlab_runner_docker_image:-alpine:latest}"
var_gitlab_runner_docker_privileged="${var_gitlab_runner_docker_privileged:-false}"
var_gitlab_runner_ssh_host="${var_gitlab_runner_ssh_host:-}"

msg_info "Installing Dependencies"
$STD apt-get install -y \
  ca-certificates \
  curl \
  gnupg
msg_ok "Installed Dependencies"

msg_info "Adding GitLab Runner APT repository"
# Official packages.gitlab.com runner/gitlab-runner repository, configured
# exactly as upstream's script.deb.sh does: dearmored keyring + signed-by
# source list. We write both files ourselves instead of piping the upstream
# script into bash, so the keyring path and codename are explicit and the
# apt metadata is signature-verified on every update.
mkdir -p /etc/apt/keyrings
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  https://packages.gitlab.com/gpgkey/gpg.key | gpg --dearmor -o /etc/apt/keyrings/runner_gitlab-runner-archive-keyring.gpg
chmod 0644 /etc/apt/keyrings/runner_gitlab-runner-archive-keyring.gpg
# Debian 13 (trixie) is supported by the official repository.
cat >/etc/apt/sources.list.d/runner_gitlab-runner.list <<'EOF'
deb [signed-by=/etc/apt/keyrings/runner_gitlab-runner-archive-keyring.gpg] https://packages.gitlab.com/runner/gitlab-runner/debian trixie main
deb-src [signed-by=/etc/apt/keyrings/runner_gitlab-runner-archive-keyring.gpg] https://packages.gitlab.com/runner/gitlab-runner/debian trixie main
EOF
msg_ok "Added GitLab Runner APT repository"

msg_info "Installing GitLab Runner"
$STD apt-get update
$STD apt-get install -y gitlab-runner
msg_ok "Installed GitLab Runner"

msg_info "Installing Docker Engine"
setup_docker
msg_ok "Installed Docker Engine"

if [[ -z "${var_gitlab_runner_url:-}" || -z "${var_gitlab_runner_token:-}" ]]; then
  msg_warn "No runner URL/token configured; skipping registration (unattended/offline installs stay usable)."
  msg_warn "Register later inside the container:"
  msg_warn "  sudo gitlab-runner register --non-interactive --url <URL> --token <TOKEN> --name <NAME> --executor docker --docker-image alpine:latest"
  msg_warn "  sudo systemctl restart gitlab-runner"
else
  if ! [[ "$var_gitlab_runner_url" =~ ^https://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?(/[^[:space:]]*)?$ ]]; then
    msg_error "Invalid runner URL (expected https://<host>[:<port>][/path]): ${var_gitlab_runner_url}"
    exit 1
  fi
  if ! [[ "$var_gitlab_runner_token" =~ ^glrt-[A-Za-z0-9._-]+$ ]]; then
    msg_error "Invalid runner authentication token (expected glrt-...)."
    exit 1
  fi
  if ! [[ "$var_gitlab_runner_name" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
    msg_error "Invalid runner name."
    exit 1
  fi
  case "$var_gitlab_runner_executor" in
  docker | shell | ssh | instance | parallels | virtualbox | kubernetes | docker-autoscaler | docker+machine | custom) : ;;
  *)
    msg_error "Unsupported runner executor: ${var_gitlab_runner_executor} (supported: docker, shell, ssh, instance, parallels, virtualbox, kubernetes, docker-autoscaler, docker+machine, custom)."
    exit 1
    ;;
  esac
  case "$var_gitlab_runner_executor" in
  docker | docker-autoscaler | docker+machine)
    if ! [[ "$var_gitlab_runner_docker_image" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]]; then
      msg_error "Invalid Docker image reference."
      exit 1
    fi
    ;;
  esac
  if [[ "$var_gitlab_runner_executor" == "docker" ]]; then
    case "$var_gitlab_runner_docker_privileged" in
    true | false) : ;;
    *)
      msg_error "Invalid docker-privileged value (expected true or false)."
      exit 1
      ;;
    esac
  fi
  if [[ "$var_gitlab_runner_executor" == "ssh" ]]; then
    if [[ -z "${var_gitlab_runner_ssh_host}" ]]; then
      msg_error "The ssh executor requires var_gitlab_runner_ssh_host (the host jobs run on); refusing to register without it."
      exit 1
    fi
    if ! [[ "$var_gitlab_runner_ssh_host" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
      msg_error "Invalid SSH host."
      exit 1
    fi
  fi
  if [[ -n "${var_gitlab_runner_tags:-}" ]]; then
    msg_warn "var_gitlab_runner_tags is not passed at registration: authentication-token registration rejects server-side options such as --tag-list. Configure tags on the runner in GitLab when creating it."
  fi

  msg_info "Registering runner with GitLab"
  # Pass the token via the CI_SERVER_TOKEN environment variable (upstream
  # register reads env CI_SERVER_TOKEN as a fallback for --token; the value
  # is masked as a secret by the runner and removed from its environment)
  # instead of a --token flag: argv is world-readable via /proc/<pid>/cmdline
  # while registration runs, whereas environ is owner-only. The export lives
  # in the subshell only. --docker-privileged is a real register flag only
  # for the docker executor (namespace docker); it defaults to false and is
  # passed explicitly so the config.toml is unambiguous. NOTE: privileged
  # job containers run with host-level privileges — only enable it for
  # Docker-in-Docker on a dedicated, trusted runner. Runner tags are never
  # passed: token registration rejects server-side options (--tag-list);
  # configure tags on the runner in GitLab when creating it.
  register_runner() {
    # shellcheck disable=SC2030,SC2031 # subshell-scoped export is intentional
    (export CI_SERVER_TOKEN="$var_gitlab_runner_token" &&
      gitlab-runner register --non-interactive --url "$var_gitlab_runner_url" --name "$var_gitlab_runner_name" --executor "$var_gitlab_runner_executor" "$@")
  }
  case "$var_gitlab_runner_executor" in
  docker)
    register_runner --docker-image "$var_gitlab_runner_docker_image" --docker-privileged="$var_gitlab_runner_docker_privileged" --docker-pull-policy if-not-present
    ;;
  docker-autoscaler | docker+machine)
    # Both executors require --docker-image at non-interactive
    # registration; without it gitlab-runner aborts before registering.
    register_runner --docker-image "$var_gitlab_runner_docker_image"
    ;;
  shell)
    register_runner
    ;;
  ssh)
    register_runner --ssh-host "$var_gitlab_runner_ssh_host"
    ;;
  *)
    msg_warn "Executor ${var_gitlab_runner_executor} needs executor-specific settings this installer does not supply; skipping automatic registration. Register manually inside the container with those settings:"
    msg_warn "  CI_SERVER_TOKEN=<TOKEN> gitlab-runner register --non-interactive --url ${var_gitlab_runner_url} --name ${var_gitlab_runner_name} --executor ${var_gitlab_runner_executor} <executor-specific-options>"
    ;;
  esac
  msg_ok "Runner registered"

  # The token itself now lives only in config.toml (written by register);
  # tighten it and drop the variable immediately.
  unset var_gitlab_runner_token
  if [[ -f "$RUNNER_CONFIG" ]]; then
    chgrp gitlab-runner "$RUNNER_CONFIG" 2>/dev/null || true
    chmod 0640 "$RUNNER_CONFIG"
    chown gitlab-runner:gitlab-runner "$RUNNER_CONFIG" 2>/dev/null || true
  fi

  if [[ "$var_gitlab_runner_docker_privileged" == "true" ]]; then
    msg_warn "Docker executor runs job containers privileged: jobs can escape to the host. Only use on a dedicated trusted runner."
  fi
fi

msg_info "Enabling GitLab Runner Service"
$STD systemctl enable --now gitlab-runner
msg_ok "Started GitLab Runner Service"

motd_ssh
customize
cleanup_lxc

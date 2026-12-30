# Heretek-AI/ProxmoxVE Agent Guide

This repository ships community-scripts-style bare-metal Proxmox VE LXC scripts built and verified by the Heretek-AI app factory. Every rule below is mandatory and enforced by CI (`tests/scope.py`, `tests/style.py`, `tests/bench.sh`, `shellcheck`, and `typos`).

## Repository Contract

1. **Repo URL:** Pin `_CS_DEFAULT_URL="https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/main"` on line 2 of every `ct/<app>.sh`.
2. **Shared Engine:** Source `community-scripts/core`'s `core/build.func` directly — never fork or vendor `build.func` into this repository:
   ```bash
   #!/usr/bin/env bash
   _CS_DEFAULT_URL="https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/main"
   _cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
   source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
   ```
3. **Four-File PR Rule:** An app pull request may touch **only** these four paths for a single lowercase slug `[a-z0-9][a-z0-9-]*`:
   - `ct/<app>.sh` — creates the LXC container and holds `update_script()`
   - `ct/headers/<app>` — ASCII title banner
   - `install/<app>-install.sh` — installs and configures the app inside the LXC
   - `frontend/public/json/<app>.json` — website catalog metadata (plus optional `bench` probe config)

   Maintenance pull requests (tests, workflows, documentation, shared tooling) may touch paths outside those four only when the author is an `OWNER`, `MEMBER`, or `COLLABORATOR`, or is the repository maintainer `BillyOutlast`, and the diff touches no app paths. Any pull request that touches `ct/`, `install/`, or a per-app JSON file is subject to the strict Four-File PR Rule, including bot-authored PRs.
4. **No Docker, Ever:** All applications must run bare-metal inside the LXC container. Never install or invoke `docker` or `podman`, never wrap a container runtime, and never translate a `Dockerfile` into `docker run`. If an application can only run via Docker, **stop and say so** — do not open an app PR.
5. **MIT License Header:** Keep the standard MIT copyright header in every `ct/<app>.sh` and `install/<app>-install.sh`.

## Community-Scripts Rules (`DevScripts/AGENTS.md`)

- **Research upstream first:** Read the upstream `Dockerfile`, `docker-compose.yml`, `.env.example`, `package.json`, `pyproject.toml`, `go.mod`, `Cargo.toml`, and release assets before writing a single line. Never guess.
- **Use `tools.func` helpers, never reimplement them:**
  - Releases: `fetch_and_deploy_gh_release` / `check_for_gh_release` (with explicit mode `"tarball"`, `"binary"`, `"prebuild"`, or `"singlefile"`; set `GH_INCLUDE_PRERELEASE=1` for pre-release-only projects; pass `tag_prefix` as arg 5 to `check_for_gh_release` and arg 7 to `fetch_and_deploy_gh_release` for multi-project repos like `Heretek-AI/builds`). Use `fetch_and_deploy_gh_tag` / `fetch_and_deploy_gh_branch` for tag-only or rolling repos. Never hand-roll `git clone`, `curl`, or `wget` downloads.
  - Runtimes: `setup_nodejs`, `setup_uv` (with `PYTHON_VERSION`), `setup_go`, `setup_rust`, `setup_ruby`, `setup_java`, `setup_php`, `setup_composer`, `setup_ffmpeg`.
  - Databases & services: `setup_postgresql` / `setup_postgresql_db`, `setup_mariadb` / `setup_mariadb_db`, `setup_mysql`, `setup_mongodb`, `setup_redis`, `setup_meilisearch`, `nginx_enable_site`, `create_self_signed_cert`.
  - Backups & updates: `create_backup`, `CLEAN_INSTALL=1 CLEAN_INSTALL_KEEP="..."`, `restore_backup`. Never back up to `/tmp`.
  - Passwords & downloads: `random_password`, `curl_with_retry`, `setup_deb822_repo`.
- **Never wrap `setup_*`, `fetch_and_deploy_*`, `check_for_*`, `create_backup`, or `restore_backup` in `msg_info`/`msg_ok` blocks** — they emit their own status messages.
- **Python always uses `uv`:** Use `PYTHON_VERSION="3.x" setup_uv`, then `uv venv` / `uv sync` / `uv pip install`. Never use `python3 -m venv`, bare `pip install`, or `python3-pip`.
- **No `sudo` or extra service users:** LXC install scripts run as `root`; do not use `sudo`, `useradd`, or `runuser`.
- **Use `$STD apt install -y`:** Prefix every `apt install` with `$STD`, never use `apt-get`, and omit base packages already installed (`curl`, `sudo`, `wget`, `gnupg`, `ca-certificates`, `jq`, `mc`).
- **No custom functions:** Define only `update_script()` in `ct/<app>.sh` (plus per-OS `setup_*` / `update_*` dispatch functions when supporting multiple OS families). Define zero helper functions in `install/<app>-install.sh`.
- **Required footer in `install/<app>-install.sh`:** End every install script with:
  ```bash
  motd_ssh
  customize
  cleanup_lxc
  ```
- **Name the real app in messages:** Use the real application name in `msg_info`/`msg_ok` and systemd units, never placeholders like `${APPLICATION}`.

## Website JSON & Bench Probe Metadata

`frontend/public/json/<app>.json` follows the community-scripts schema (`name`, `slug`, `categories`, `date_created`, `type`, `updateable`, `privileged`, `interface_port`, `documentation`, `website`, `logo`, `config_path`, `description`, `install_methods`, `default_credentials`, `notes`).

An optional `bench` object may be included for `tests/bench.sh` when defaults (`http`, path `/`, expecting `name` on `interface_port`, service `<slug>`, data dir derived from `config_path`) need refinement or for non-HTTP services (such as DNS/TCP/UDP):

```json
"bench": {
  "protocol": "http",
  "path": "/",
  "expect": "App Name",
  "data_dir": "/opt/appname",
  "service": "appname",
  "dns_query": "",
  "settings": "/etc/appname/config.yml",
  "version_stamp": "appname"
}
```

`settings` is optional and names a file or directory that must have identical contents before and after the update test. Symlinks and other special entries under it are rejected rather than silently skipped. The data marker in `data_dir` is always checked. Supported protocols are `http`, `https`, `tcp`, `udp`, and `dns`: TCP checks port connectivity, UDP requires a reply to a newline probe containing `expect`, and DNS requires `dns_query` and matches `expect` against the answer.

`version_stamp` is optional and names the first argument passed to the core release helpers (`~/.<app>`); it defaults to the app slug. The bench lowercases it and removes spaces exactly as the core helpers do.

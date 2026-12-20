<div align="center">
  <img src="docs/images/heretek-logo.png" height="112px" alt="Heretek-AI ProxmoxVE Logo" />

  <h1>Heretek-AI / ProxmoxVE</h1>
  <p><strong>Forbidden scripts, forged in innovation.</strong><br/>
  One-command Proxmox VE installations for services, containers, and VMs — built on the foundation of <a href="https://github.com/tteck">@tteck</a>'s original work</p>

  <p>
    <a href="https://heretek-ai.github.io/ProxmoxVE/"><img src="https://img.shields.io/badge/Catalogue-heretek--ai.github.io-29655d?style=flat-square" alt="Catalogue" /></a>
    <a href="https://github.com/Heretek-AI/homebrew-tap"><img src="https://img.shields.io/badge/Prebuilt_Packages-homebrew--tap-845f1f?style=flat-square" alt="Homebrew Tap" /></a>
    <a href="https://github.com/Heretek-AI/ProxmoxVE/actions/workflows/heretek-script-test.yml"><img src="https://img.shields.io/badge/CI-heretek--script--test-af1d26?style=flat-square" alt="CI" /></a>
    <a href="https://github.com/Heretek-AI/ProxmoxVE/blob/main/CHANGELOG.md"><img src="https://img.shields.io/badge/Changelog-view-764294?style=flat-square" alt="Changelog" /></a>
    <a href="https://github.com/Heretek-AI/ProxmoxVE/stargazers"><img src="https://img.shields.io/github/stars/Heretek-AI/ProxmoxVE?style=flat-square&label=Stars&color=af1d26" alt="Stars" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-29655d?style=flat-square" alt="License: MIT" /></a>
  </p>
</div>

---

## What is this?

**Embrace the machine spirit with a growing catalogue of scripts for your Proxmox Virtual Environment.**

Install and configure popular self-hosted services with a single command — no manual package hunting, no config file archaeology. Paste a command into your Proxmox shell, answer a few prompts, and your container or VM is up and running.

`Heretek-AI/ProxmoxVE` is an **independent** Proxmox VE helper-scripts catalogue. It is detached from `community-scripts/ProxmoxVE` — we no longer mirror or merge upstream `main` — while still tracking and importing script requests that upstream rejected or left unanswered (see [`heretek/scripts/sync_discussions.py`](heretek/scripts/sync_discussions.py)).

**Tech-heresy made manifest.** The catalogue carries **430+ Heretek LXC and VM installers** across home automation, media servers, networking tools, databases, monitoring stacks, self-hosted services, and local AI/ML workloads (including AMD Strix Halo `gfx1151` ROCm stacks). Static ShellCheck/Sonar guards and Python unit tests run in CI, and lab E2E runs exercise changed CT scripts on a disposable `dockurr/proxmox` guest where coverage applies (VM installers are tracked separately).

---

## Two-repo architecture

| Repository | Role | Output |
| --- | --- | --- |
| **[`Heretek-AI/ProxmoxVE`](https://github.com/Heretek-AI/ProxmoxVE)** (this repo) | Proxmox VE LXC (`ct/`, `install/`), VM (`vm/`), and catalog frontend (`frontend/`) | One-command installers + `/usr/bin/update` |
| **[`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap)** | Automated build factory (Homebrew Formulae + CI standalone builder) | Homebrew bottles (GHCR) + relocatable Linux `x86_64` `.tar.zst` tarballs, `SHA256SUMS`, and `manifest.json` on GitHub Releases |

---

## Requirements

| Component      | Details                                          |
| -------------- | ------------------------------------------------ |
| **Proxmox VE** | Version 8.4, 9.0, 9.1, or 9.2                    |
| **Host OS**    | Proxmox VE (Debian-based)                        |
| **Access**     | Root shell access on the Proxmox host            |
| **Network**    | Internet connection required during installation |

---

## Getting Started

The fastest way to find and forge your next service:

1. Go to **[heretek-ai.github.io/ProxmoxVE](https://heretek-ai.github.io/ProxmoxVE/)**
2. Search for the service you want (e.g. "Gufo", "Immich Power Tools", "OpenCTI")
3. Copy the one-line install command from the script page
4. Open your **Proxmox Shell** and paste it
5. Choose between **Default** or **Advanced** setup and follow the prompts

Each script page documents what the container includes, default resource allocation, and post-install notes.

Prefer the terminal? Run an LXC installer directly from your Proxmox VE host shell (VM installers use the script path shown on their catalogue page):

```bash
# Example: install an LXC app
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/main/ct/<app>.sh)"
```

---

## How Scripts Work

Every script follows the same pattern:

**Default mode** — Picks sensible resource defaults (CPU, RAM, storage) and asks only the minimum required questions. Install time depends on the application and network speed.

**Advanced mode** — Gives you full control over container settings, networking, storage backends, and application-level configuration before anything is installed.

After installation, the script prints app-specific next steps. Most containers support updates by running `update` inside the container shell, which re-runs the script in update mode; available settings and troubleshooting commands vary by application — check the script page and its final output.

---

## How Prebuilt Packages Work

Genuinely compiled applications (C/C++, Rust, Go, or Elixir) that have no clean official prebuilt Linux `x86_64` binary/deb/tarball, together with AMD ROCm / Strix Halo (`gfx1151`) / XDNA 2 AI stacks, can be installed from prebuilt relocatable Linux `x86_64` `.tar.zst` packages **forged once** in **[Heretek-AI/homebrew-tap](https://github.com/Heretek-AI/homebrew-tap)**, registered in [`pkg/packages.json`](https://github.com/Heretek-AI/homebrew-tap/blob/main/pkg/packages.json), and published with `SHA256SUMS` and `manifest.json` on GitHub Releases. Using a published package avoids compiling inside your LXC; if no package is available or an installer uses a fallback path (for example Gufo's Nix fallback), a local build may still be required. Interpreted, web, and wrapper apps (Node.js/pnpm/Next.js, Python/`uv`, PHP, Perl, Java, Ruby, Docker Compose stacks, and shell wrappers) install directly with the standard ProxmoxVE helpers instead of going through `homebrew-tap`.

When an installer calls `tap_pkg_install <pkg>`, [`heretek/lib/tap-pkg.func`](heretek/lib/tap-pkg.func) downloads the release, verifies checksums and the manifest, extracts atomically into `/opt/<pkg>/versions/<version>-<arch>`, and swaps `/opt/<pkg>/current`. Packages use a shared upgrade and rollback path without installing Linuxbrew or compilers inside the container. Some apps, such as Gufo, wrap these functions with their own locking and rollback logic, so use that app's update command instead of calling these functions directly:

- `tap_pkg_update <pkg>` upgrades to a new release (some packages pin an exact version)
- `tap_pkg_rollback <pkg>` restores the previous version
- No Linuxbrew and no build toolchains inside your LXCs

These are shell functions from `heretek/lib/tap-pkg.func`; source it inside the container (`source /usr/local/lib/heretek/tap-pkg.func`) before calling them.

---

## What's Included

The catalogue covers a wide range of categories. A few examples from the current catalogue:

| Category                       | Examples                                                        |
| ------------------------------ | --------------------------------------------------------------- |
| AI / Coding & Dev-Tools        | Gufo, Kyojin, Crucible, InvokeAI, code-server, Open Notebook     |
| Media & Streaming              | MediaCMS, Jellyfin Vue, Koito, AzuraCast, Yac Reader Library     |
| Authentication & Security      | OpenCTI, MISP, Ory Keto, Ory Polis, Hanko                        |
| Monitoring & Analytics         | Prometheus SNMP Exporter, Grafana Alloy, Withings Sync, WeeWX     |
| Databases                      | OpenSearch, SurrealDB, TrailBase, CloudBeaver, Appwrite           |
| IoT & Smart Home               | Zigbee2MQTT Windfront, AirConnect, Theengs Gateway, WeeWX         |
| Automation & Scheduling        | Homechart, Cal.com, Easy!Appointments, cron-job.org               |
| Containers & Docker            | What's Up Docker, Harbor, UnoPim, Canvas LMS                      |

> Browse the full catalogue at **[heretek-ai.github.io/ProxmoxVE](https://heretek-ai.github.io/ProxmoxVE/)** — new scripts are forged regularly.

---

## Contributing

The machine spirit thrives on contributions. Whether you want to add new scripts, improve existing ones, or report a bug — every bit helps.

### Where to start

| I want to…                            | Go here                                                                                                                           |
| ------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| Add a **new** script                  | Open a PR in this repo — read [`AGENTS.md`](AGENTS.md) first for repository rules and the two-repo workflow                        |
| Fix or improve an **existing** script | Read [`AGENTS.md`](AGENTS.md) and the relevant tests under [`tests/heretek/`](tests/heretek/) — open a PR in this repo             |
| Add a **compiled C/C++/Rust/Go/Elixir or AI/ROCm app** that has no official prebuilt Linux `x86_64` binary/package, or requires AMD ROCm/XDNA 2 runtime packaging | Build and publish the requested `<pkg>-<version>` release in [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap) first, then add the installer here; compiled apps with official prebuilt Linux packages, plus interpreted, web, and wrapper apps, install directly without the tap |
| Report a bug or broken script         | [Issues](https://github.com/Heretek-AI/ProxmoxVE/issues)                                                                           |
| Request a new script or feature       | [Issues](https://github.com/Heretek-AI/ProxmoxVE/issues)                                                                           |
| Report a security vulnerability       | [Security Policy](SECURITY.md)                                                                                                    |

### Before you open a PR

- **New scripts belong in this repository** — it is an independent catalogue, not an upstream mirror. Read [`AGENTS.md`](AGENTS.md) and [`docs/FORK.md`](docs/FORK.md) before starting.
- **Use `homebrew-tap` only for compiled or AI/ROCm apps.** The tap builds Linux `x86_64` packages for projects with no official prebuilt Linux `x86_64` binary/deb/tarball that genuinely require compiling C/C++, Rust, Go, or Elixir (compiled Elixir apps such as Keila that meet the tap criteria), or for AMD ROCm / Strix Halo (`gfx1151`) / XDNA 2 runtime packaging. Add the Formula and `pkg/packages.json` entry in [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap), publish the requested `<pkg>-<version>` release, then add the installer here that sources `heretek/lib/tap-pkg.func` and calls `tap_pkg_install`. New `script_only` entries outside the explicit legacy allowlist (`artlite`, `kyojin`, `keila`) are rejected by CI.
- **Interpreted, web, and wrapper apps install directly.** Node.js/pnpm/Next.js, Python/`uv`, PHP, Perl, Java, Ruby, Docker Compose stacks, and shell wrappers — plus apps shipping clean official `.deb`/APT packages or checksummed static Linux binaries — belong in `install/<app>-install.sh` using the standard ProxmoxVE helpers (`setup_uv`, `setup_nodejs`, `setup_php`, `fetch_and_deploy_gh_release`, `apt-get`, `setup_docker`, systemd units, and native `/usr/bin/update` backup/restore rollback).
- Keep PRs focused. One fix or feature per PR.
- Document what your script installs and any non-obvious decisions in the corresponding `frontend/public/json/<app>.json` metadata file.
- Run the relevant checks before opening a PR: static guards, Python tests, shell checks, and `git diff --check`.

---

## Credits

Built on the foundation of [@tteck](https://github.com/tteck)'s original work and inspired by the `community-scripts/ProxmoxVE` catalogue. Maintained and expanded independently by [Heretek-AI](https://github.com/Heretek-AI).

---

## Support the Project

If these scripts save you time, star the repository, report issues, or contribute fixes and improvements.

<div align="center">
  <a href="https://github.com/Heretek-AI/ProxmoxVE/stargazers">
    <img src="https://img.shields.io/badge/Star_on_GitHub-af1d26?style=for-the-badge&logo=github&logoColor=white" alt="Star on GitHub" />
  </a>
  &nbsp;
  <a href="https://github.com/Heretek-AI/homebrew-tap">
    <img src="https://img.shields.io/badge/Prebuilt_Packages-homebrew--tap-845f1f?style=for-the-badge&logo=homebrew&logoColor=white" alt="Prebuilt Packages" />
  </a>
</div>

---

## License

This project is licensed under the [MIT License](LICENSE) — free to use, modify, and redistribute for personal and commercial purposes.

See the full license text in [LICENSE](LICENSE).

---

<div align="center">
  <sub>Built on the foundation of <a href="https://github.com/tteck">tteck</a>'s original work · <a href="https://github.com/Heretek-AI/ProxmoxVE">Heretek-AI/ProxmoxVE</a></sub><br/>
  <sub>Maintained and expanded by <a href="https://github.com/Heretek-AI">Heretek-AI</a> · Embrace the machine spirit</sub><br/>
  <sub><i>Proxmox® is a registered trademark of <a href="https://www.proxmox.com/en/about/company">Proxmox Server Solutions GmbH</a></i></sub>
</div>

<div align="center">
  <img src="docs/images/heretek-logo.png" height="120px" alt="Heretek-AI ProxmoxVE Logo" />

  <h1>Heretek-AI / ProxmoxVE</h1>
  <p><strong>One-command Proxmox VE LXC and VM installers — including apps rejected or unanswered upstream, AI/ML &amp; ROCm workloads, and prebuilt packages powered by <a href="https://github.com/Heretek-AI/homebrew-tap">Heretek-AI/homebrew-tap</a>.</strong></p>

  <p>
    <a href="https://helpful-scripts.com/"><img src="https://img.shields.io/badge/Catalog-helpful--scripts.com-9b59b6?style=flat-square" alt="Catalog" /></a>
    <a href="https://github.com/Heretek-AI/homebrew-tap"><img src="https://img.shields.io/badge/Prebuilt_Packages-homebrew--tap-e67e22?style=flat-square" alt="Homebrew Tap" /></a>
    <a href="https://github.com/Heretek-AI/ProxmoxVE/actions/workflows/heretek-script-test.yml"><img src="https://img.shields.io/badge/CI-Heretek_Script_Tests-2ecc71?style=flat-square" alt="CI" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="License: MIT" /></a>
  </p>
</div>

## What this repository is

`Heretek-AI/ProxmoxVE` is an **independent** Proxmox VE helper-scripts catalog built on [@tteck](https://github.com/tteck)'s original foundation. It is detached from `community-scripts/ProxmoxVE` — we no longer mirror or merge upstream `main`, though we still track and import script requests that upstream rejected or left unanswered (see [`heretek/scripts/sync_discussions.py`](heretek/scripts/sync_discussions.py)).

What sets this catalog apart:

- **430+ Heretek LXC & VM installers** spanning self-hosted services, dev tools, media/gaming servers, and local AI/ML inference engines (including AMD Strix Halo `gfx1151` ROCm stacks).
- **Zero-compile installs via [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap):** Heavy source-only projects (Rust, Go, C++, Node/Next.js, Elixir, Python) are prebuilt automatically in `Heretek-AI/homebrew-tap` as relocatable `.tar.zst` packages and installed inside LXCs as root through [`heretek/lib/tap-pkg.func`](heretek/lib/tap-pkg.func) — no compilers and no Linuxbrew inside your containers.
- **Automated testing & E2E verification:** Static ShellCheck/Sonar guards, Python unit tests, and unattended `dockurr/proxmox` LXC E2E runs (`create → probe → /usr/bin/update → teardown`).

## Two-repo architecture

| Repository | Role | Output |
| --- | --- | --- |
| **[`Heretek-AI/ProxmoxVE`](https://github.com/Heretek-AI/ProxmoxVE)** (this repo) | Proxmox VE LXC (`ct/`, `install/`), VM (`vm/`), and catalog frontend (`frontend/`) | One-command installers + `/usr/bin/update` |
| **[`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap)** | Automated build factory (Homebrew Formulae + CI standalone builder) | Homebrew bottles (GHCR) + relocatable Linux `x86_64` `.tar.zst` tarballs, `SHA256SUMS`, and `manifest.json` on GitHub Releases |

When an LXC installer calls `tap_pkg_install <pkg>`, `heretek/lib/tap-pkg.func` downloads `<pkg>-latest` from `Heretek-AI/homebrew-tap` Releases, verifies `SHA256SUMS` and `manifest.json` (schema v1), extracts atomically into `/opt/<pkg>/versions/<version>-<arch>`, swaps `/opt/<pkg>/current`, and supports instant `tap_pkg_update` and `tap_pkg_rollback`.

## Requirements

| Component | Details |
| --- | --- |
| **Proxmox VE** | 8.4, 9.0, 9.1, or 9.2 |
| **Host OS** | Proxmox VE (Debian-based) |
| **Access** | Root shell access on the Proxmox host |
| **Network** | Internet connection required during installation |

## Quick start

Run any script directly from your Proxmox VE host shell:

```bash
# Example: install an LXC app
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/main/ct/<app>.sh)"
```

Or browse the catalog at **[helpful-scripts.com](https://helpful-scripts.com/)** to search scripts, inspect default CPU/RAM/disk requirements, and copy install commands.

## Contributing & agent development

- **AI agents and contributors:** Read [`AGENTS.md`](AGENTS.md) first (canonical rules, two-repo workflow, verification gates) and [`docs/FORK.md`](docs/FORK.md) (history and detachment from upstream).
- **Adding a script that needs compilation:** Build and publish the Formula + standalone package in [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap) **first**, verify the `<pkg>-latest` GitHub Release assets, then open the installer PR here using `heretek/lib/tap-pkg.func`.
- **Upstream rejected requests:** [`heretek/scripts/sync_discussions.py`](heretek/scripts/sync_discussions.py) mirrors qualifying rejected/unanswered `community-scripts/ProxmoxVE` script requests into Issues here.

## License

Licensed under the [MIT License](LICENSE). Built on [@tteck](https://github.com/tteck)'s original work. *Proxmox® is a registered trademark of Proxmox Server Solutions GmbH.*

# Repository History & Independent Fork Model

`Heretek-AI/ProxmoxVE` began as a mirror of
[community-scripts/ProxmoxVE](https://github.com/community-scripts/ProxmoxVE),
extending it with AI/ML, ROCm, and specialized self-hosted scripts.

## Current model (detached & independent)

`Heretek-AI/ProxmoxVE` is now **independent** of `community-scripts/ProxmoxVE`:

- **No daily upstream merges.** `heretek-upstream-sync.yml` is manual-only
  and no longer runs on a schedule.
- **No upstream-file lockout.** You may edit root `README.md`, workflows,
  and any inherited script directly when fixing bugs or modernizing the
  catalog.
- **Dead upstream workflows removed.** Upstream-specific bots (PocketBase
  sync, `close-tteck-issues`, `close-new-script-prs`, `sync-to-incus`, etc.)
  do not run here and should be deleted rather than kept disabled.

## What we still share with `community-scripts`

1. **`community-scripts/core` helper framework:** LXC (`ct/*.sh`) and VM
   (`vm/*-vm.sh`) launchers still source `core/build.func` and
   `pve/vm-app.func` while pointing `COMMUNITY_SCRIPTS_URL` at
   `Heretek-AI/ProxmoxVE`.
2. **Importing rejected & unanswered requests:**
   `heretek/scripts/sync_discussions.py` (run by
   `heretek-sync-discussions.yml` every 6 hours) polls upstream's
   `request-script` discussions and mirrors qualifying rejected or
   unanswered requests into Issues here so Heretek can implement them.

## Manual upstream sync (`PAT_WORKFLOW`)

`heretek-upstream-sync.yml` is `workflow_dispatch`-only. It checks out
`main`, fetches `community-scripts/ProxmoxVE`, and opens/updates an
`upstream-sync` pull request, so it needs a repository secret named
`PAT_WORKFLOW` configured under **Settings → Secrets and variables →
Actions → New repository secret**. Use a fine-grained personal access
token scoped to `Heretek-AI/ProxmoxVE` with `Contents: Read and write`,
`Pull requests: Read and write`, and `Metadata: Read` (a classic token
with the `repo` scope also works). Without the secret the workflow fails
closed at its `Check token` preflight step before touching the upstream
remote.

## Pairing with `Heretek-AI/homebrew-tap`

For genuinely compiled projects (C/C++, Rust, Go, or Elixir) that lack
official prebuilt Linux `x86_64` binaries, and for AMD ROCm / Strix Halo
(`gfx1151`) / XDNA 2 AI stacks, we build and publish relocatable Linux
`x86_64` `.tar.zst` packages in
[`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap) and
consume them via [`heretek/lib/tap-pkg.func`](../heretek/lib/tap-pkg.func).
Interpreted, web, and wrapper apps install directly without using the tap.
See [`AGENTS.md`](../AGENTS.md) for the full routing criteria, two-repo
workflow, and contract.

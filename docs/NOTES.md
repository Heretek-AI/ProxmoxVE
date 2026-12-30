# Engineering Notes

Verified live facts and command outputs from rebuilding `Heretek-AI/ProxmoxVE` on Fabro (`v0.463.0-nightly.0`).

## 2026-12-30 — M2 Verification & M3 Reset

### Archive Tag
- Command: `git tag legacy-2026-12 origin/main && git push origin legacy-2026-12 && git show legacy-2026-12:heretek.py | head -1`
- Result: Tag `legacy-2026-12` pushed to `Heretek-AI/ProxmoxVE`; `heretek.py` preserved at tag (`"""Installs and updates Heretek apps on Proxmox VE, each in its own Debian 13 container.`).

### GitHub Apps & Ruleset Attribution
- Command: `gh api --paginate orgs/Heretek-AI/installations -q '.installations[] | select(.app_id==6460875 or .app_id==6469614) | {app_id, app_slug, repository_selection, permissions}'`
- Result:
  - `superplane-vm` (`6460875`): removed (empty output).
  - `heretek-fabro` (`6469614`): `repository_selection: "selected"`, permissions `checks: write`, `contents: write`, `issues: write`, `metadata: read`, `pull_requests: write` (no `workflows`, no `statuses`).
  - Replacement `heretek-factory` created with `app_id: 6470136` (`statuses: write`, `metadata: read` only).
- Fabro PR attribution probe (`#1589`, `#1590`):
  - Initial run (`#1589`) failed PR creation until `[llm.providers.litellm.models."factory"].capabilities` included `response_format = { json_object = true, json_schema = true }`.
  - Setting `[run.git.author]` in Fabro `settings.toml` to `name = "heretek-fabro[bot]"` and `email = "375702495+heretek-fabro[bot]@users.noreply.github.com"` attributed all commits on PR `#1590` to `heretek-fabro[bot]` (`reviewDecision: null`, not blocked by `require_extra_approval_for_unattributed_changes: true`).

### `community-scripts/core` Helpers Checked
- `core/core/build.func`:
  - Supports `COMMUNITY_SCRIPTS_URL` (default `_CS_DEFAULT_URL`) and `COMMUNITY_SCRIPTS_ROOT` (local checkout root holding `ct/` and `install/`) so `tests/bench.sh` can resolve unmerged PR `install/<app>-install.sh` files directly without fetching stale `main`.
- `core/core/core.func` (`is_unattended`):
  - Recognizes `MODE=default` (or `1`), `PHS_SILENT=1`, `var_unattended=yes`, `UNATTENDED=yes`, or non-TTY stdin (`[[ ! -t 0 ]]`).
- `core/lib/forge.func` (`check_for_gh_release`):
  - Signature: `check_for_gh_release <app> <repo> [pinned] [pin_reason] [tag_prefix]`.
  - When `tag_prefix` is supplied (e.g. `"hickory-dns-"` against `Heretek-AI/builds`), it filters releases via `select(.tag_name | startswith($p))` so multi-project release repos work cleanly.

### Org Sync (`Heretek-AI/.github`)
- Verified `fleet-manifest.json` sets `"sync_workflows": false` for `ProxmoxVE`; PR `#1571` touches only `.agents/skills/`, `.claude/`, `.coderabbit.yaml`, `.gitignore`, and `.rumdl.toml` (zero `.github/workflows/` files).

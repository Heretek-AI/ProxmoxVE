# Heretek-AI / ProxmoxVE

Heretek-maintained Proxmox VE helper scripts — apps and projects that upstream
[`community-scripts/ProxmoxVE`](https://github.com/community-scripts/ProxmoxVE)
opted not to take on, imported and built here with a preserved Heretek frontend.

- Frontend: <https://heretek-ai.github.io/ProxmoxVE/>
- Architecture and live verification notes: [`docs/NOTES.md`](docs/NOTES.md)
- Exact-SHA E2E dashboard: [`docs/STATUS.md`](docs/STATUS.md)

## Layout

| Path | Purpose |
| --- | --- |
| `ct/`, `install/` | Single source of truth for every Heretek-maintained app (`ct/<slug>.sh`, `ct/headers/<slug>`, `install/<slug>-install.sh`, and registered support scripts) |
| `heretek/manifest.json` | Manifest (schema v3) of every `ct/*.sh`: `classification`, `scope`, `needs_detap`/`uses_homebrew_tap`, `status`, `lane`, `commit_sha`, `tested_at`, and `source_issue` (`UNTESTED` until an exact-SHA Proxmox `PASS`) |
| `heretek/lib/tap-pkg.func` | Legacy Homebrew tap helper fetched at runtime by remaining `needs_detap` apps until Phase 6 burn-down completes |
| `frontend/` | Preserved Next.js static-export catalogue, pruned to the Heretek apps |
| `heretek/factory/` | Hatchet control plane, non-interactive E2E harness, shard workers, classifier, pre-gate, and tests |
| `heretek/dashboard/` | Matrix status renderer for `docs/STATUS.md` and `frontend/public/json/status.json` |
| `docs/` | Ground-truth notes and generated status dashboard |

## Hatchet Factory Workflows

| Workflow | Purpose |
| --- | --- |
| `matrix_run` | Fan out exact-SHA Proxmox CT install/probe/update verification across `pve-test-fast` and `pve-test-slow` shards |
| `detap_rebuild` | Remove `homebrew-tap` dependencies from `needs_detap` apps via `factory-agent`, pre-gate, and exact-SHA Proxmox verification |
| `agent_fix` | Evidence-gated AI repair for failing (`FAIL_*`) `heretek-exclusive` apps |
| `build_from_issue` | Scaffold, pre-gate, and E2E-verify new apps requested from mirrored `upstream-rejected` / `upstream-unanswered` issues |
| `issue_intake_poll` | Scheduled intake polling that queues eligible mirrored issues into `build_from_issue` under open-PR and batch caps |

## Contributing rules

1. Edit Heretek-owned scripts directly in `ct/` and `install/`; keep `heretek/manifest.json` and the `frontend/public/json/<slug>.json` catalogue in sync.
2. Only Heretek-maintained apps belong here — do not import or mirror the broader upstream catalogue.
3. Tap-dependent apps (`needs_detap: true` in the manifest) are slated for removal of all [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap) dependency via the Hatchet `detap_rebuild` workflow; until detapped they stay `UNTESTED` and never count as `PASS`.
4. Run `python3 -m pytest heretek/factory/tests -v` and `cd frontend && bun run build` before opening a pull request.

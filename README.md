# Heretek-AI / ProxmoxVE

Greenfield **software factory** for Proxmox VE helper scripts, built on a clean
upstream-synced base from [`community-scripts/ProxmoxVE`](https://github.com/community-scripts/ProxmoxVE)
(`98941eedd1b2df7574825d91a776dcb6191abb4c` at re-seed time) with the Heretek
frontend design language preserved from the legacy archive.

- Frontend: <https://heretek-ai.github.io/ProxmoxVE/>
- Architecture and live verification notes: [`docs/NOTES.md`](docs/NOTES.md)
- Exact-SHA E2E dashboard: [`docs/STATUS.md`](docs/STATUS.md)

## Layout

| Path | Purpose |
| --- | --- |
| `ct/`, `install/`, `misc/`, `vm/` | Upstream-synced scripts plus curated Heretek overlays |
| `heretek/manifest.json` | Classification of every `ct/*.sh`: `upstream-tracked`, `heretek-override`, or `heretek-exclusive`, plus `uses_homebrew_tap` |
| `heretek/overlays/` | Source copies of Heretek-exclusive and override scripts, copied into `ct/` + `install/` |
| `frontend/` | Preserved Next.js static-export catalogue (design language unchanged) |
| `heretek/factory/` | Hatchet control plane, non-interactive E2E harness, shard workers, classifier and tests |
| `heretek/dashboard/` | Matrix status renderer for `docs/STATUS.md` and `frontend/public/json/status.json` |
| `docs/` | Ground-truth notes and generated status dashboard |

## Contributing rules

1. Do not hand-edit `upstream-tracked` scripts; sync them from upstream and let
   the factory verify them.
2. Edit Heretek-owned scripts in `heretek/overlays/` and copy them verbatim into
   `ct/` / `install/`; keep `heretek/manifest.json` in sync.
3. Only Heretek-exclusive/override apps may depend on
   [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap);
   standard upstream-tracked apps must not.
4. Run `pytest heretek/factory/tests/` and `cd frontend && npm ci && npm run build`
   before opening a pull request.

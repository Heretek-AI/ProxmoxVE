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
| `ct/`, `install/` | Runnable copies of the 408 Heretek-maintained apps (407 recovered `heretek-exclusive` + `airconnect` override; source of truth lives in `heretek/overlays/`) |
| `heretek/manifest.json` | Manifest (schema v2) of every `ct/*.sh`: `classification`, `scope`, `needs_detap`/`uses_homebrew_tap`, and `status` (`UNTESTED` until an exact-SHA Proxmox PASS) |
| `heretek/overlays/` | Canonical source copies of each app's `ct/` and `install/` scripts |
| `heretek/lib/tap-pkg.func` | Shared Homebrew tap helper fetched at runtime by tap-dependent apps |
| `frontend/` | Preserved Next.js static-export catalogue, pruned to the Heretek apps |
| `heretek/factory/` | Hatchet control plane, non-interactive E2E harness, shard workers, classifier and tests |
| `heretek/dashboard/` | Matrix status renderer for `docs/STATUS.md` and `frontend/public/json/status.json` |
| `docs/` | Ground-truth notes and generated status dashboard |

## Contributing rules

1. Edit Heretek-owned scripts in `heretek/overlays/` and copy them verbatim into
   `ct/` / `install/`; keep `heretek/manifest.json` and the frontend JSON
   catalogue in sync.
2. Only Heretek-maintained apps belong here — do not import or mirror the
   broader upstream catalogue.
3. Tap-dependent apps (`needs_detap: true` in the manifest) are slated for
   removal of all [`Heretek-AI/homebrew-tap`](https://github.com/Heretek-AI/homebrew-tap)
   dependency via the Hatchet `detap_rebuild` workflow; until then they stay
   `UNTESTED` and are excluded from the baseline `matrix_run`.
4. Run `pytest heretek/factory/tests/` and `cd frontend && npm ci && npm run build`
   before opening a pull request.

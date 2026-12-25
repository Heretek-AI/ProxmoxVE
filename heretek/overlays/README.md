# Heretek overlays

Curated scripts preserved across upstream syncs.  Every file here is copied
verbatim into the matching `ct/` or `install/` path and backed by an entry in
`heretek/manifest.json` (`heretek-override` or `heretek-exclusive`).

| App | Classification | Uses homebrew-tap | Source |
| --- | --- | --- | --- |
| `airconnect` | `heretek-override` | yes | legacy `0a1fe673` tap-based installer |
| `gufo` | `heretek-exclusive` | yes | legacy `0a1fe673`, ROCm/Strix Halo tap-first installer |
| `chandra-ocr` | `heretek-exclusive` | yes | legacy `0a1fe673`, tap package + loopback viewer |
| `kyojin` | `heretek-exclusive` | no | legacy `0a1fe673`, source-build AI installer |
| `libosmos` | `heretek-exclusive` | no | legacy `0a1fe673`, source-build AI installer (+ `libosmos-update.sh`) |
| `strix-inference` | `heretek-exclusive` | yes | legacy `0a1fe673`, tap packages `crucible` + `artlite` |

Support helper: `heretek/lib/tap-pkg.func` is fetched by the tap-dependent
installers from `main` at runtime and is intentionally kept outside `ct/` and
`install/` so upstream sync cannot overwrite it.

Upstream sync rule: never overwrite an app classified `heretek-override` or
`heretek-exclusive`; update only `upstream-tracked` entries.  If an upstream
change touches an overridden slug, report it instead of silently replacing the
overlay.

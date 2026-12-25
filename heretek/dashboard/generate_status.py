#!/usr/bin/env python3
"""Render matrix results into docs/STATUS.md and frontend/public/json/status.json.

Input is the JSON returned by ``worker_orchestrator.py trigger`` (either
``{"run_id": ..., "result": {...}}`` or the bare MatrixResult dict).

R2 contract: only ``heretek-exclusive`` manifest apps are tracked.  Apps
with an exact-SHA result are ``PASS`` or ``FAIL_*``; every other exclusive
app (not yet run, or ``needs_detap`` awaiting R4) is ``UNTESTED`` — never a
passing claim.  Results for upstream-ignored or unknown apps fail closed,
as do duplicate apps and per-app commit mismatches.
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import sys
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_MANIFEST = REPO_ROOT / "heretek" / "manifest.json"
DEFAULT_STATUS_MD = REPO_ROOT / "docs" / "STATUS.md"
DEFAULT_STATUS_JSON = REPO_ROOT / "frontend" / "public" / "json" / "status.json"


def _utc_now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def _normalize_lane(value: Any) -> str | None:
    text = str(value or "").strip()
    if text.endswith("-fast") or text == "fast":
        return "fast"
    if text.endswith("-slow") or text == "slow":
        return "slow"
    return text or None


def _normalize_timestamp(value: Any) -> str | None:
    if not isinstance(value, str) or not value.strip():
        return None
    text = value.strip()
    if text.endswith("Z"):
        return text
    try:
        parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return parsed.astimezone(timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return text


def exclusive_apps(manifest: dict[str, Any]) -> dict[str, Any]:
    """Manifest entries with scope == heretek-exclusive (the tracked set)."""
    apps = manifest.get("apps", {})
    if not isinstance(apps, dict) or not apps:
        raise ValueError("manifest has no apps")
    tracked = {
        slug: entry
        for slug, entry in apps.items()
        if isinstance(entry, dict) and entry.get("scope") == "heretek-exclusive"
    }
    if not tracked:
        # Pre-v2 manifests have no scope field: classification is the scope.
        tracked = {
            slug: entry
            for slug, entry in apps.items()
            if isinstance(entry, dict)
            and entry.get("classification") in {"heretek-exclusive", "heretek-override"}
        }
    if not tracked:
        raise ValueError("manifest has no heretek-exclusive apps")
    return tracked


def load_matrix(path: Path) -> tuple[dict[str, Any], str | None]:
    data = json.loads(path.read_text(encoding="utf-8"))
    run_id: str | None = None
    if isinstance(data, dict) and isinstance(data.get("result"), dict):
        run_id = data.get("run_id")
        data = data["result"]
    if not isinstance(data, dict) or not isinstance(data.get("results"), list):
        raise ValueError("matrix results JSON must contain a 'results' list (or a wrapper with 'result')")
    return data, run_id


def generate(
    matrix: dict[str, Any] | None,
    manifest: dict[str, Any],
    *,
    expected_sha: str | None = None,
    tested_at: str | None = None,
    run_id: str | None = None,
) -> tuple[str, dict[str, Any], dict[str, Any]]:
    """Return (status_markdown, status_json, summary).

    ``matrix=None`` renders the all-UNTESTED dashboard (no exact-SHA run
    yet).  With a matrix, only apps present in ``results`` are tested; the
    rest stay UNTESTED.  Extra/unknown/duplicate results fail closed.
    """

    tracked = exclusive_apps(manifest)
    tracked_set = set(tracked)

    commit_sha: str | None = None
    by_app: dict[str, dict[str, Any]] = {}
    if matrix is not None:
        commit_sha = matrix.get("commit_sha")
        if not isinstance(commit_sha, str) or len(commit_sha) != 40 or any(c not in "0123456789abcdef" for c in commit_sha):
            raise ValueError(f"matrix result commit_sha must be a 40-char lowercase SHA, got {commit_sha!r}")
        if expected_sha and commit_sha != expected_sha:
            raise ValueError(f"matrix commit {commit_sha} does not match expected SHA {expected_sha}")
        for item in matrix.get("results", []):
            if not isinstance(item, dict):
                raise ValueError("matrix result entries must be objects")
            slug = item.get("app")
            if not isinstance(slug, str) or not slug:
                raise ValueError(f"matrix result missing app slug: {item!r}")
            if slug in by_app:
                raise ValueError(f"duplicate result for app: {slug}")
            item_sha = item.get("commit_sha")
            if item_sha and item_sha != commit_sha:
                raise ValueError(f"app {slug} result commit {item_sha} != matrix commit {commit_sha}")
            by_app[slug] = item
        extra = sorted(set(by_app) - tracked_set)
        if extra:
            raise ValueError(
                f"results must cover only heretek-exclusive apps: extra={len(extra)} {extra[:5]}"
            )
    elif expected_sha:
        raise ValueError("--expected-sha requires a matrix result; with --all-untested there is no commit SHA")

    rows: list[dict[str, Any]] = []
    for slug in sorted(tracked_set):
        entry = tracked[slug]
        needs_detap = bool(entry.get("needs_detap", entry.get("uses_homebrew_tap", False)))
        item = by_app.get(slug)
        if item is None:
            rows.append(
                {
                    "app": slug,
                    "status": "UNTESTED",
                    "classification": "UNTESTED",
                    "needs_detap": needs_detap,
                    "lane": None,
                    "duration_seconds": 0,
                    "tested_at": None,
                    "commit_sha": None,
                    "slot": None,
                    "probe_port": None,
                    "error": None,
                }
            )
            continue
        classification = str(item.get("classification") or item.get("status") or "FAIL_OTHER")
        if classification == "PASS":
            status = "PASS"
        elif classification.startswith("FAIL"):
            status = classification
        else:
            status = "FAIL_OTHER"
            classification = "FAIL_OTHER"
        tested = _normalize_timestamp(item.get("finished_at")) or _normalize_timestamp(item.get("started_at"))
        rows.append(
            {
                "app": slug,
                "status": status,
                "classification": classification,
                "needs_detap": needs_detap,
                "lane": _normalize_lane(item.get("lane")),
                "duration_seconds": int(item.get("duration_seconds") or 0),
                "tested_at": tested,
                "commit_sha": commit_sha,
                "slot": item.get("slot"),
                "probe_port": item.get("probe_port"),
                "error": item.get("error"),
            }
        )

    valid_tests = [r["tested_at"] for r in rows if r["tested_at"]]
    header_tested_at = _normalize_timestamp(tested_at) or (max(valid_tests) if valid_tests else None) or _utc_now()
    return _render_outputs(
        rows,
        len(tracked_set),
        commit_sha=commit_sha,
        header_tested_at=header_tested_at,
        run_id=run_id,
    )


def _render_outputs(
    rows: list[dict[str, Any]],
    tracked_count: int,
    *,
    commit_sha: str | None,
    header_tested_at: str,
    run_id: str | None = None,
    commit_note: str | None = None,
) -> tuple[str, dict[str, Any], dict[str, Any]]:
    status_map: dict[str, dict[str, Any]] = {
        row["app"]: {
            "status": row["status"],
            "classification": row["classification"],
            "needs_detap": row["needs_detap"],
            "commit_sha": row["commit_sha"],
            "tested_at": row["tested_at"],
            "lane": row["lane"],
        }
        for row in rows
    }

    counts = Counter(row["classification"] for row in rows)
    pass_count = counts.get("PASS", 0)
    fail_count = sum(v for k, v in counts.items() if k.startswith("FAIL"))
    untested_count = counts.get("UNTESTED", 0)
    tested_count = pass_count + fail_count
    lane_counts = Counter(row["lane"] or "unknown" for row in rows if row["lane"])

    if commit_note:
        commit_line = commit_note
    elif commit_sha:
        commit_line = f"- **Exact commit:** `{commit_sha}`"
    else:
        commit_line = "- **Exact commit:** none yet (no exact-SHA Proxmox run recorded)"

    lines = [
        "# E2E Matrix Status",
        "",
        commit_line,
        f"- **Tested at (UTC):** `{header_tested_at}`",
        f"- **Tracked coverage:** {len(rows)}/{tracked_count} heretek-exclusive apps",
        f"- **Tested:** {tested_count}/{len(rows)} ({pass_count} PASS / {fail_count} FAIL) · **Untested:** {untested_count}",
    ]
    if run_id:
        lines.append(f"- **Hatchet run:** `{run_id}`")
    if lane_counts:
        lines.append(f"- **Lanes:** " + ", ".join(f"{lane}={count}" for lane, count in sorted(lane_counts.items())))
    lines.extend(
        [
            "",
            "Status is `UNTESTED` until an exact-SHA run on `pve-test-fast` (152) or",
            "`pve-test-slow` (153) passes; static checks never count as PASS.",
            "",
            "## Failure breakdown",
            "",
            "| Category | Count |",
            "| :--- | ---: |",
        ]
    )
    for category, count in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])):
        lines.append(f"| `{category}` | {count} |")
    lines.extend(
        [
            "",
            "## App results",
            "",
            "| App | Status | Classification | Needs detap | Commit | Lane | Tested at (UTC) |",
            "| :--- | :--- | :--- | :--- | :--- | :--- | :--- |",
        ]
    )
    for row in rows:
        commit_cell = f"`{row['commit_sha']}`" if row["commit_sha"] else "—"
        lane_cell = row["lane"] or "—"
        tested_cell = row["tested_at"] or "—"
        detap_cell = "yes" if row["needs_detap"] else "no"
        lines.append(
            f"| `{row['app']}` | {row['status']} | `{row['classification']}` | {detap_cell} | {commit_cell} | {lane_cell} | {tested_cell} |"
        )
    lines.append("")

    summary = {
        "commit_sha": commit_sha,
        "tested_at": header_tested_at,
        "total": len(rows),
        "tested": tested_count,
        "passed": pass_count,
        "failed": fail_count,
        "untested": untested_count,
        "failure_breakdown": dict(sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))),
    }
    return "\n".join(lines), status_map, summary


def update_manifest_from_matrix(
    matrix: dict[str, Any],
    manifest: dict[str, Any],
    *,
    expected_sha: str | None = None,
    tested_at: str | None = None,
) -> dict[str, Any]:
    """Return an updated copy of ``manifest`` from an exact-SHA ``matrix``."""
    _, status_map, summary = generate(
        matrix,
        manifest,
        expected_sha=expected_sha,
        tested_at=tested_at,
    )
    updated = copy.deepcopy(manifest)
    apps = updated.get("apps", {})
    tested_slugs = {
        item["app"]
        for item in matrix.get("results", [])
        if isinstance(item, dict) and isinstance(item.get("app"), str)
    }
    for slug in tested_slugs:
        entry = apps.get(slug)
        if not isinstance(entry, dict):
            continue
        row = status_map[slug]
        if row["status"] == "PASS" and bool(entry.get("needs_detap", entry.get("uses_homebrew_tap", False))):
            raise ValueError(f"needs_detap app {slug} cannot be marked PASS")
        entry["status"] = row["status"]
        entry["commit_sha"] = row["commit_sha"]
        entry["tested_at"] = row["tested_at"]
        entry["lane"] = row["lane"]

    if int(updated.get("schema_version") or 0) >= 3:
        updated["generated_at"] = summary["tested_at"]
        if summary["commit_sha"]:
            updated["source_commit"] = summary["commit_sha"]
    return updated


def generate_from_manifest(
    manifest: dict[str, Any],
    *,
    tested_at: str | None = None,
    run_id: str | None = None,
) -> tuple[str, dict[str, Any], dict[str, Any]]:
    """Render dashboard outputs directly from the persisted manifest state."""
    tracked = exclusive_apps(manifest)
    tracked_set = set(tracked)
    rows: list[dict[str, Any]] = []
    for slug in sorted(tracked_set):
        entry = tracked[slug]
        needs_detap = bool(entry.get("needs_detap", entry.get("uses_homebrew_tap", False)))
        raw_status = str(entry.get("status") or "UNTESTED")
        if raw_status == "PASS":
            if needs_detap:
                raise ValueError(f"needs_detap app {slug} cannot have status PASS")
            status = "PASS"
            classification = "PASS"
        elif raw_status == "UNTESTED":
            status = "UNTESTED"
            classification = "UNTESTED"
        elif raw_status.startswith("FAIL"):
            status = raw_status
            classification = raw_status
        else:
            status = "FAIL_OTHER"
            classification = "FAIL_OTHER"

        rows.append(
            {
                "app": slug,
                "status": status,
                "classification": classification,
                "needs_detap": needs_detap,
                "lane": _normalize_lane(entry.get("lane")),
                "duration_seconds": 0,
                "tested_at": _normalize_timestamp(entry.get("tested_at")),
                "commit_sha": entry.get("commit_sha"),
                "slot": None,
                "probe_port": None,
                "error": None,
            }
        )

    valid_tests = [r["tested_at"] for r in rows if r["tested_at"]]
    header_tested_at = (
        _normalize_timestamp(tested_at)
        or (max(valid_tests) if valid_tests else None)
        or _normalize_timestamp(manifest.get("generated_at"))
        or _utc_now()
    )
    distinct_shas = {str(r["commit_sha"]) for r in rows if r["commit_sha"]}
    source_commit = manifest.get("source_commit")
    if len(distinct_shas) == 1:
        commit_sha: str | None = next(iter(distinct_shas))
        commit_note = None
    elif distinct_shas:
        commit_sha = source_commit if isinstance(source_commit, str) else sorted(distinct_shas)[0]
        commit_note = (
            f"- **Exact commit:** `{commit_sha}` (plus per-app exact-SHA pilot commits in table)"
        )
    else:
        commit_sha = None
        commit_note = None

    return _render_outputs(
        rows,
        len(tracked_set),
        commit_sha=commit_sha,
        header_tested_at=header_tested_at,
        run_id=run_id,
        commit_note=commit_note,
    )


def _write_atomic(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp_path.write_text(content, encoding="utf-8")
    os.replace(tmp_path, path)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", help="matrix-results.json from worker_orchestrator trigger")
    parser.add_argument(
        "--all-untested",
        action="store_true",
        help="Render the all-UNTESTED dashboard without a matrix result",
    )
    parser.add_argument(
        "--from-manifest",
        action="store_true",
        help="Render dashboard outputs from the per-app state stored in --manifest",
    )
    parser.add_argument(
        "--update-manifest",
        action="store_true",
        help="Persist --input exact-SHA results into --manifest alongside rendering",
    )
    parser.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    parser.add_argument("--status-md", default=str(DEFAULT_STATUS_MD))
    parser.add_argument("--status-json", default=str(DEFAULT_STATUS_JSON))
    parser.add_argument("--expected-sha", help="Require matrix commit_sha to equal this SHA")
    parser.add_argument("--tested-at", help="Override header tested_at timestamp")
    args = parser.parse_args(argv)

    modes = sum(1 for flag in (args.input, args.all_untested, args.from_manifest) if flag)
    if modes != 1:
        parser.error("exactly one of --input, --all-untested, or --from-manifest is required")
    if args.update_manifest and not args.input:
        parser.error("--update-manifest requires --input")
    if args.expected_sha and args.from_manifest:
        parser.error("--expected-sha cannot be used with --from-manifest")

    manifest_path = Path(args.manifest)
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        if args.all_untested:
            markdown, status_map, summary = generate(
                None,
                manifest,
                expected_sha=args.expected_sha,
                tested_at=args.tested_at,
            )
        elif args.from_manifest:
            markdown, status_map, summary = generate_from_manifest(
                manifest,
                tested_at=args.tested_at,
            )
        else:
            matrix, run_id = load_matrix(Path(args.input))
            if args.update_manifest:
                manifest = update_manifest_from_matrix(
                    matrix,
                    manifest,
                    expected_sha=args.expected_sha,
                    tested_at=args.tested_at,
                )
            markdown, status_map, summary = generate(
                matrix,
                manifest,
                expected_sha=args.expected_sha,
                tested_at=args.tested_at,
                run_id=run_id,
            )
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"generate_status: {exc}", file=sys.stderr)
        return 2

    if args.update_manifest:
        _write_atomic(manifest_path, json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    _write_atomic(Path(args.status_md), markdown)
    _write_atomic(Path(args.status_json), json.dumps(status_map, indent=2, sort_keys=True) + "\n")
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

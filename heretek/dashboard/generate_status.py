#!/usr/bin/env python3
"""Render matrix results into docs/STATUS.md and frontend/public/json/status.json.

Input is the JSON returned by ``worker_orchestrator.py trigger`` (either
``{"run_id": ..., "result": {...}}`` or the bare MatrixResult dict).  The
results must cover 100% of the apps in ``heretek/manifest.json`` at one exact
40-hex commit SHA; missing or extra apps fail closed.
"""

from __future__ import annotations

import argparse
import json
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


def _normalize_lane(value: Any) -> str:
    text = str(value or "").strip()
    if text.endswith("-fast") or text == "fast":
        return "fast"
    if text.endswith("-slow") or text == "slow":
        return "slow"
    return text or "unknown"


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
    matrix: dict[str, Any],
    manifest: dict[str, Any],
    *,
    expected_sha: str | None = None,
    tested_at: str | None = None,
    run_id: str | None = None,
) -> tuple[str, dict[str, Any], dict[str, Any]]:
    """Return (status_markdown, status_json, summary)."""

    commit_sha = matrix.get("commit_sha")
    if not isinstance(commit_sha, str) or len(commit_sha) != 40 or any(c not in "0123456789abcdef" for c in commit_sha):
        raise ValueError(f"matrix result commit_sha must be a 40-char lowercase SHA, got {commit_sha!r}")
    if expected_sha and commit_sha != expected_sha:
        raise ValueError(f"matrix commit {commit_sha} does not match expected SHA {expected_sha}")

    manifest_apps = list(manifest.get("apps", {}).keys())
    manifest_set = set(manifest_apps)
    if not manifest_set:
        raise ValueError("manifest has no apps")

    results = matrix.get("results", [])
    by_app: dict[str, dict[str, Any]] = {}
    for item in results:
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

    missing = sorted(manifest_set - set(by_app))
    extra = sorted(set(by_app) - manifest_set)
    if missing or extra:
        raise ValueError(f"results must cover 100% of manifest apps: missing={len(missing)} {missing[:5]} extra={len(extra)} {extra[:5]}")

    status_map: dict[str, dict[str, str]] = {}
    rows: list[dict[str, Any]] = []
    for slug in sorted(manifest_set):
        item = by_app[slug]
        classification = str(item.get("classification") or item.get("status") or "FAIL_OTHER")
        status = "PASS" if classification == "PASS" else "FAIL"
        tested = _normalize_timestamp(item.get("finished_at")) or _normalize_timestamp(item.get("started_at"))
        rows.append(
            {
                "app": slug,
                "status": status,
                "classification": classification,
                "lane": _normalize_lane(item.get("lane")),
                "duration_seconds": int(item.get("duration_seconds") or 0),
                "tested_at": tested,
                "slot": item.get("slot"),
                "probe_port": item.get("probe_port"),
                "error": item.get("error"),
            }
        )
    valid_tests = [r["tested_at"] for r in rows if r["tested_at"]]
    header_tested_at = _normalize_timestamp(tested_at) or (max(valid_tests) if valid_tests else None) or _utc_now()
    for slug, row in zip(sorted(manifest_set), rows):
        entry_tested = row["tested_at"] or header_tested_at
        status_map[slug] = {
            "status": row["status"],
            "commit_sha": commit_sha,
            "tested_at": entry_tested,
            "lane": row["lane"],
        }
        row["tested_at"] = entry_tested

    counts = Counter(row["classification"] for row in rows)
    pass_count = counts.get("PASS", 0)
    fail_count = len(rows) - pass_count
    lane_counts = Counter(row["lane"] for row in rows)

    lines = [
        "# E2E Matrix Status",
        "",
        f"- **Exact commit:** `{commit_sha}`",
        f"- **Tested at (UTC):** `{header_tested_at}`",
        f"- **Manifest coverage:** {len(rows)}/{len(manifest_set)} apps (100%)",
        f"- **Totals:** {pass_count} PASS / {fail_count} FAIL",
    ]
    if run_id:
        lines.append(f"- **Hatchet run:** `{run_id}`")
    lines.extend(
        [
            f"- **Lanes:** " + ", ".join(f"{lane}={count}" for lane, count in sorted(lane_counts.items())),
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
            "| App | Status | Classification | Lane | Duration (s) | Tested at (UTC) |",
            "| :--- | :--- | :--- | :--- | ---: | :--- |",
        ]
    )
    for row in rows:
        lines.append(
            f"| `{row['app']}` | {row['status']} | `{row['classification']}` | {row['lane']} | {row['duration_seconds']} | {row['tested_at']} |"
        )
    lines.append("")

    summary = {
        "commit_sha": commit_sha,
        "tested_at": header_tested_at,
        "total": len(rows),
        "passed": pass_count,
        "failed": fail_count,
        "failure_breakdown": dict(sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))),
    }
    return "\n".join(lines), status_map, summary


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", required=True, help="matrix-results.json from worker_orchestrator trigger")
    parser.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    parser.add_argument("--status-md", default=str(DEFAULT_STATUS_MD))
    parser.add_argument("--status-json", default=str(DEFAULT_STATUS_JSON))
    parser.add_argument("--expected-sha", help="Require matrix commit_sha to equal this SHA")
    parser.add_argument("--tested-at", help="Override header tested_at timestamp")
    args = parser.parse_args(argv)

    try:
        matrix, run_id = load_matrix(Path(args.input))
        manifest = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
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

    md_path = Path(args.status_md)
    json_path = Path(args.status_json)
    md_path.parent.mkdir(parents=True, exist_ok=True)
    json_path.parent.mkdir(parents=True, exist_ok=True)
    md_path.write_text(markdown, encoding="utf-8")
    json_path.write_text(json.dumps(status_map, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

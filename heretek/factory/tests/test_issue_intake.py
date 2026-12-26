"""Black-box tests for autonomous issue intake (issue_intake.py & worker_orchestrator.py)."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

FACTORY_DIR = Path(__file__).resolve().parents[1]
if str(FACTORY_DIR) not in sys.path:
    sys.path.insert(0, str(FACTORY_DIR))

import issue_intake as ii  # noqa: E402


def _eligible_bool(result: Any) -> bool:
    return bool(result[0]) if isinstance(result, tuple) else bool(result)


def _make_issue(
    number: int,
    slug: str = "minidash",
    *,
    state: str = "open",
    labels: list[str] | None = None,
    upvotes: int = 5,
    created_at: str = "2026-01-10T00:00:00Z",
    with_intake: bool = True,
) -> dict[str, Any]:
    intake = {
        "app_name": slug.title(),
        "disposition": "upstream-rejected",
        "slug": slug,
        "source_repo": f"example/{slug}",
        "website": f"https://{slug}.example",
    }
    if labels is None:
        labels = ["upstream-request", "upstream-rejected"]
    body = f"<!-- upstream-discussion:{number} -->\n"
    if with_intake:
        body += f"<!-- heretek-intake: {json.dumps(intake, sort_keys=True, separators=(',', ':'))} -->\n"
    body += f"Synced from upstream discussion (upvotes: {upvotes}).\n"
    return {
        "number": number,
        "title": f"[Upstream request] {slug.title()}",
        "state": state,
        "body": body,
        "created_at": created_at,
        "labels": [{"name": lbl} for lbl in labels],
    }


def test_parse_heretek_intake_valid_and_malformed() -> None:
    issue = _make_issue(12, "minidash")
    parsed = ii.parse_heretek_intake(issue["body"])
    assert parsed is not None
    assert parsed["slug"] == "minidash"
    assert parsed["app_name"] == "Minidash"
    assert parsed["disposition"] == "upstream-rejected"
    assert parsed["source_repo"] == "example/minidash"

    assert not ii.parse_heretek_intake("")
    assert not ii.parse_heretek_intake("<!-- upstream-discussion:12 -->\nNo intake comment here\n")
    assert not ii.parse_heretek_intake("<!-- heretek-intake: {not valid json -->\n")
    assert not ii.parse_heretek_intake('<!-- heretek-intake: ["not-a-dict"] -->\n')


@pytest.mark.parametrize("slug", ["minidash", "mesh-monitor", "foo.bar", "app_1"])
def test_validate_slug_accepts_valid(slug: str) -> None:
    assert ii.validate_slug(slug)


@pytest.mark.parametrize("slug", ["../evil", "Foo", "", "a/b", ".hidden", "-dash", "bad slug"])
def test_validate_slug_rejects_invalid(slug: str) -> None:
    try:
        valid = bool(ii.validate_slug(slug))
    except ValueError:
        valid = False
    assert not valid


def test_is_issue_eligible_filters_ineligible_cases() -> None:
    existing_slugs = {"already-exists"}
    open_pr_branches = {"factory/issue-50-queued-app"}

    # Eligible baseline
    ok_issue = _make_issue(10, "minidash")
    assert _eligible_bool(ii.is_issue_eligible(ok_issue, existing_slugs, open_pr_branches))

    # Closed issue
    assert not _eligible_bool(
        ii.is_issue_eligible(_make_issue(11, "minidash", state="closed"), existing_slugs, open_pr_branches)
    )
    # Existing manifest/ct slug
    assert not _eligible_bool(
        ii.is_issue_eligible(_make_issue(12, "already-exists"), existing_slugs, open_pr_branches)
    )
    # Open PR targeting factory/issue-<N>-*
    assert not _eligible_bool(
        ii.is_issue_eligible(_make_issue(50, "queued-app"), existing_slugs, open_pr_branches)
    )
    # Blocking labels
    for blocked_label in (
        "upstream-deferred",
        "factory:blocked",
        "factory:skip",
        "factory:in-progress",
        "factory:pr-open",
    ):
        iss = _make_issue(
            13, "minidash", labels=["upstream-request", "upstream-rejected", blocked_label]
        )
        assert not _eligible_bool(ii.is_issue_eligible(iss, existing_slugs, open_pr_branches)), blocked_label


def test_prioritize_issues_orders_rejected_ahead_of_unanswered() -> None:
    unanswered_old_high = _make_issue(
        1,
        "unanswered-one",
        labels=["upstream-request", "upstream-unanswered"],
        upvotes=999,
        created_at="2024-01-01T00:00:00Z",
    )
    rejected_newer = _make_issue(
        2,
        "rejected-one",
        labels=["upstream-request", "upstream-rejected"],
        upvotes=1,
        created_at="2026-06-01T00:00:00Z",
    )
    unanswered_second = _make_issue(
        3,
        "unanswered-two",
        labels=["upstream-request", "upstream-unanswered"],
        upvotes=10,
        created_at="2025-01-01T00:00:00Z",
    )
    rejected_older = _make_issue(
        4,
        "rejected-two",
        labels=["upstream-request", "upstream-rejected"],
        upvotes=20,
        created_at="2025-06-01T00:00:00Z",
    )

    ordered = ii.prioritize_issues(
        [unanswered_old_high, rejected_newer, unanswered_second, rejected_older]
    )
    ordered_nums = [item["number"] for item in ordered]
    assert set(ordered_nums[:2]) == {2, 4}
    assert set(ordered_nums[2:]) == {1, 3}


def test_plan_intake_batch_enforces_open_pr_and_batch_caps() -> None:
    issues = [
        _make_issue(101, "app-one", labels=["upstream-request", "upstream-rejected"]),
        _make_issue(102, "app-two", labels=["upstream-request", "upstream-rejected"]),
        _make_issue(103, "app-three", labels=["upstream-request", "upstream-unanswered"]),
        _make_issue(104, "app-four", labels=["upstream-request", "upstream-unanswered"]),
        _make_issue(105, "blocked-app", labels=["upstream-request", "upstream-rejected", "factory:blocked"]),
    ]

    # At open PR cap -> zero queued.
    at_cap = ii.plan_intake_batch(
        issues,
        existing_slugs=set(),
        open_pr_branches={"factory/issue-1-a", "factory/issue-2-b"},
        batch_size=3,
        max_open_prs=2,
    )
    queued_at_cap = at_cap[0] if isinstance(at_cap, tuple) else at_cap.get("queued", at_cap)
    assert len(queued_at_cap) == 0

    # Remaining PR capacity (3 - 1 = 2) caps batch below batch_size=3.
    partial_cap = ii.plan_intake_batch(
        issues,
        existing_slugs=set(),
        open_pr_branches={"factory/issue-1-a"},
        batch_size=3,
        max_open_prs=3,
    )
    queued_partial = partial_cap[0] if isinstance(partial_cap, tuple) else partial_cap.get("queued", partial_cap)
    assert len(queued_partial) == 2
    slugs_partial = [
        item.get("slug") or (ii.parse_heretek_intake(item.get("body", "")) or {}).get("slug")
        for item in queued_partial
    ]
    assert slugs_partial == ["app-one", "app-two"]

    # Batch size caps when open PR headroom is larger.
    batch_capped = ii.plan_intake_batch(
        issues,
        existing_slugs=set(),
        open_pr_branches=set(),
        batch_size=2,
        max_open_prs=10,
    )
    queued_batch = batch_capped[0] if isinstance(batch_capped, tuple) else batch_capped.get("queued", batch_capped)
    assert len(queued_batch) == 2


def test_orchestrator_intake_dry_run_cli(tmp_path: Path) -> None:
    manifest_path = tmp_path / "manifest.json"
    manifest_path.write_text(
        json.dumps(
            {
                "schema_version": 3,
                "apps": {
                    "ferron": {"scope": "heretek-exclusive", "needs_detap": False, "status": "PASS"}
                },
            }
        ),
        encoding="utf-8",
    )
    fixture_path = tmp_path / "intake-fixture.json"
    fixture_path.write_text(
        json.dumps(
            {
                "issues": [_make_issue(201, "minidash"), _make_issue(202, "ferron")],
                "open_prs": [],
            }
        ),
        encoding="utf-8",
    )

    help_proc = subprocess.run(
        [sys.executable, str(FACTORY_DIR / "worker_orchestrator.py"), "intake", "--help"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert help_proc.returncode == 0, help_proc.stderr

    cmd = [
        sys.executable,
        str(FACTORY_DIR / "worker_orchestrator.py"),
        "intake",
        "--dry-run",
        "--manifest",
        str(manifest_path),
    ]
    if "--fixture" in help_proc.stdout:
        cmd.extend(["--fixture", str(fixture_path)])
    dry_proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    assert dry_proc.returncode == 0, dry_proc.stderr
    assert dry_proc.stdout.strip()


def test_load_reference_skeleton_falls_back_to_deployed_reference_dir(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    empty_repo = tmp_path / "deployed-root"
    empty_repo.mkdir()
    fake_factory_dir = tmp_path / "factory-src"
    ref_dir = fake_factory_dir / "reference"
    (ref_dir / "ct").mkdir(parents=True)
    (ref_dir / "install").mkdir(parents=True)
    (ref_dir / "frontend" / "public" / "json").mkdir(parents=True)
    (ref_dir / "ct" / "ferron.sh").write_text("# ref ct\n", encoding="utf-8")
    (ref_dir / "install" / "ferron-install.sh").write_text("# ref install\n", encoding="utf-8")
    (ref_dir / "frontend" / "public" / "json" / "ferron.json").write_text('{"slug":"ferron"}\n', encoding="utf-8")

    monkeypatch.setattr(ii, "FACTORY_DIR", fake_factory_dir)
    skel = ii.load_reference_skeleton(repo_root=empty_repo, ref_app="ferron")
    assert skel == {
        "ct/ferron.sh": "# ref ct\n",
        "install/ferron-install.sh": "# ref install\n",
        "frontend/public/json/ferron.json": '{"slug":"ferron"}\n',
    }

    (empty_repo / "ct").mkdir()
    (empty_repo / "ct" / "ferron.sh").write_text("# repo ct\n", encoding="utf-8")
    skel_override = ii.load_reference_skeleton(repo_root=empty_repo, ref_app="ferron")
    assert skel_override["ct/ferron.sh"] == "# repo ct\n"


def test_dashboard_changed_paths_parses_porcelain() -> None:
    import worker_orchestrator as wo

    status = " M docs/STATUS.md\n M frontend/public/json/status.json\n?? extra.tmp\n"
    assert wo._dashboard_changed_paths(status) == [
        "docs/STATUS.md",
        "frontend/public/json/status.json",
        "extra.tmp",
    ]


def test_find_duplicate_app_matches_name_and_repo_variants() -> None:
    meta = {
        "slug": "wppconnect-server",
        "app_name": "WPPConnect Server",
        "source_repo": "wppconnect-team/wppconnect-server",
    }
    existing = {"wppconnect", "otherapp"}
    docs = {
        "wppconnect": {
            "name": "WPPConnect Server",
            "slug": "wppconnect",
            "documentation": "https://github.com/wppconnect-team/wppconnect-server#readme",
        },
        "otherapp": {"name": "Other App", "slug": "otherapp", "documentation": "https://example/other"},
    }
    assert ii.find_duplicate_app(meta, existing, fetch_frontend=lambda slug: docs.get(slug)) == "wppconnect"
    assert ii.find_duplicate_app(
        {"slug": "wppconnect-server", "app_name": "Different App", "source_repo": "x/y"},
        existing,
        fetch_frontend=lambda slug: docs.get(slug),
    ) is None
    assert ii.find_duplicate_app(
        {"slug": "new-slug", "app_name": "WPPConnect Server", "source_repo": "x/y"},
        existing,
        fetch_frontend=lambda slug: docs.get(slug),
    ) == "wppconnect"


def test_find_duplicate_app_source_repo_url_match() -> None:
    meta = {
        "slug": "some-tool",
        "app_name": "Some Tool",
        "source_repo": "acme/some-tool",
    }
    existing = {"some-tool-server", "otherapp"}
    docs = {
        "some-tool-server": {
            "name": "Unrelated Display Name",
            "slug": "some-tool-server",
            "documentation": "https://github.com/acme/some-tool",
        }
    }
    assert ii.find_duplicate_app(meta, existing, fetch_frontend=lambda slug: docs.get(slug)) == "some-tool-server"


def test_close_issue_comments_then_patches(monkeypatch: pytest.MonkeyPatch) -> None:
    calls: list[tuple[str, str, dict[str, Any]]] = []

    def fake_rest(method: str, path: str, *, payload: Any = None, token: Any = None, **kwargs: Any) -> Any:
        calls.append((method, path, payload or {}))
        return {"number": 9, "state": "closed"}

    monkeypatch.setattr(ii, "_github_rest", fake_rest)
    ii.close_issue(9, token="tok", comment="duplicate")
    assert calls[0][0] == "POST" and calls[0][1].endswith("/issues/9/comments")
    assert calls[1][0] == "PATCH" and calls[1][2]["state"] == "closed"


def test_update_behind_factory_prs(monkeypatch: pytest.MonkeyPatch) -> None:
    calls: list[tuple[str, str, dict[str, Any] | None]] = []

    def fake_rest(method: str, path: str, *, payload: Any = None, token: Any = None, **kwargs: Any) -> Any:
        calls.append((method, path, payload))
        if method == "GET" and path.endswith("/pulls/7"):
            return {"mergeable_state": "behind"}
        if method == "GET" and path.endswith("/pulls/8"):
            return {"mergeable_state": "clean"}
        return {"ok": True}

    monkeypatch.setattr(ii, "_github_rest", fake_rest)
    prs = [
        {"number": 7, "head": {"sha": "a" * 40}},
        {"number": 8, "head": {"sha": "b" * 40}},
    ]
    assert ii.update_behind_factory_prs(prs) == [7]
    assert ("PUT", "/repos/Heretek-AI/ProxmoxVE/pulls/7/update-branch", {"expected_head_sha": "a" * 40}) in calls
    assert not any(path.endswith("/pulls/8/update-branch") for _, path, _ in calls)

"""Tests for heretek/scripts/sync_discussions.py intake metadata and label preservation."""

from __future__ import annotations

import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_DIR = REPO_ROOT / "heretek" / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import sync_discussions as sd  # noqa: E402

INTAKE_RE = re.compile(r"^<!--\s*heretek-intake:\s*(\{.*\})\s*-->$")


def _sample_discussion(
    *,
    number: int = 101,
    app_name: str = "MiniDash",
    source_repo: str = "https://github.com/example-org/minidash",
    website: str = "https://minidash.example",
    rejected: bool = True,
    created_at: str = "2026-01-01T00:00:00Z",
) -> dict[str, Any]:
    body = (
        f"### Application Name\n\n{app_name}\n\n"
        f"### Official Website\n\n{website}\n\n"
        f"### Source Repository\n\n{source_repo}\n\n"
        "### Repository Stars\n\n250\n\n"
        "### Description\n\nLightweight dashboard.\n\n"
        "### Why should this be added?\n\nUseful self-hosted app.\n\n"
        "### Installation Notes\n\nSingle binary.\n\n"
        "### Justification for an exception\n\nPopular homelab tool.\n"
    )
    labels = [{"name": "not planned"}] if rejected else []
    return {
        "number": number,
        "title": f"[Script request]: {app_name}",
        "url": f"https://github.com/community-scripts/ProxmoxVE/discussions/{number}",
        "createdAt": created_at,
        "upvoteCount": 12,
        "isAnswered": False,
        "author": {"login": "requester"},
        "labels": {"nodes": labels},
        "body": body,
        "comments": {"nodes": []},
    }


def test_all_labels_includes_factory_lifecycle_labels() -> None:
    expected = {
        "factory:in-progress",
        "factory:pr-open",
        "factory:blocked",
        "factory:skip",
    }
    assert expected <= set(sd.ALL_LABELS)
    assert sd.LABEL_FACTORY_IN_PROGRESS == "factory:in-progress"
    assert sd.LABEL_FACTORY_PR_OPEN == "factory:pr-open"
    assert sd.LABEL_FACTORY_BLOCKED == "factory:blocked"
    assert sd.LABEL_FACTORY_SKIP == "factory:skip"


def test_build_issue_body_embeds_deterministic_heretek_intake() -> None:
    disc = _sample_discussion(number=555, app_name="MiniDash", rejected=True)
    sections = sd.parse_template_body(disc["body"])

    body = sd.build_issue_body(disc, sections)
    lines = body.splitlines()
    assert lines[0] == "<!-- upstream-discussion:555 -->"
    m = INTAKE_RE.match(lines[1])
    assert m is not None, f"expected single-line heretek-intake immediately after marker, got: {lines[:3]!r}"

    raw_json = m.group(1)
    parsed = json.loads(raw_json)
    assert raw_json == json.dumps(parsed, sort_keys=True, separators=(",", ":"))
    assert parsed == {
        "app_name": "MiniDash",
        "disposition": "upstream-rejected",
        "slug": "minidash",
        "source_repo": "example-org/minidash",
        "website": "https://minidash.example",
    }

    # Unanswered (>30 days) with missing website cleans _Not provided._ to "".
    unanswered = _sample_discussion(
        number=556,
        app_name="QuietApp",
        source_repo="https://github.com/example-org/quietapp",
        website="_Not provided._",
        rejected=False,
        created_at="2025-01-01T00:00:00Z",
    )
    sections_u = sd.parse_template_body(unanswered["body"])
    body_u = sd.build_issue_body(unanswered, sections_u)
    m_u = INTAKE_RE.match(body_u.splitlines()[1])
    assert m_u is not None
    parsed_u = json.loads(m_u.group(1))
    assert parsed_u["slug"] == "quietapp"
    assert parsed_u["website"] == ""
    assert parsed_u["disposition"] == "upstream-unanswered"


def test_label_preservation_invariant_unchanged_and_update() -> None:
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    disc = _sample_discussion(number=701, app_name="MiniDash", rejected=True)
    sections = sd.parse_template_body(disc["body"])
    title = sd.clean_title(disc["title"], sections)
    body = sd.build_issue_body(disc, sections)

    preserved_sets = [
        ["factory:in-progress"],
        ["factory:pr-open"],
        ["factory:blocked"],
        ["factory:skip"],
        ["priority:high", "ready-for-dev"],
    ]

    for extra_labels in preserved_sets:
        # 1. Body/title already match -> must be unchanged (no spurious label diff update).
        existing_matching = {
            "number": 9001,
            "state": "open",
            "title": title,
            "body": body,
            "labels": [{"name": "upstream-request"}, {"name": "upstream-rejected"}]
            + [{"name": lbl} for lbl in extra_labels],
        }
        plan_same = sd.build_plan([disc], [], [existing_matching], set(), now=now)
        assert plan_same["update"] == [], f"spurious update for preserved labels {extra_labels}"
        assert plan_same["unchanged_issues"] == [701]

        # 2. Body differs (legacy body missing intake marker) -> update MUST preserve extra_labels.
        existing_stale_body = {
            "number": 9002,
            "state": "open",
            "title": title,
            "body": "<!-- upstream-discussion:701 -->\nLegacy body\n",
            "labels": [{"name": "upstream-request"}, {"name": "upstream-rejected"}]
            + [{"name": lbl} for lbl in extra_labels],
        }
        plan_upd = sd.build_plan([disc], [], [existing_stale_body], set(), now=now)
        assert len(plan_upd["update"]) == 1
        upd_labels = set(plan_upd["update"][0]["labels"])
        assert set(extra_labels) <= upd_labels
        assert {"upstream-request", "upstream-rejected"} <= upd_labels

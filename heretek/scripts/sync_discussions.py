#!/usr/bin/env python3
"""Sync upstream ``request-script`` discussions into local GitHub Issues.

Polls ``community-scripts/ProxmoxVE`` discussions in the ``request-script``
category (``DIC_kwDONJEens4Cj7x1``) via the GitHub GraphQL API using only the
stdlib (``urllib.request``) and mirrors every open request into
``Heretek-AI/ProxmoxVE`` Issues. Local issues are matched to upstream
discussions exclusively by the deterministic HTML marker
``<!-- upstream-discussion:<number> -->`` — never by title alone.

Local issues are auto-closed when ``ct/<slug>.sh`` or ``vm/<slug>-vm.sh``
lands in the repo, or when the upstream discussion is closed/answered.

Untrusted discussion titles/bodies are never interpolated into shell
commands: everything goes through JSON bodies and ``urllib`` with
``shell=False`` semantics (no shell at all).

Usage:
    GITHUB_TOKEN=... python3 sync_discussions.py [--dry-run] [--max-pages N]
    python3 sync_discussions.py --dry-run --fixture fixture.json

Fixture JSON shape:
    {"discussions": [<discussion node>, ...],
     "closed_discussions": [<discussion node>, ...],
     "issues": [{"number": int, "title": str, "body": str,
                 "labels": [{"name": str}, ...] | [str, ...],
                 "state": "open"}, ...]}
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

UPSTREAM_OWNER = "community-scripts"
UPSTREAM_REPO = "ProxmoxVE"
CATEGORY_ID = "DIC_kwDONJEens4Cj7x1"  # slug "request-script" (verified)
LOCAL_OWNER = "Heretek-AI"
LOCAL_REPO = "ProxmoxVE"
GRAPHQL_URL = "https://api.github.com/graphql"
API_URL = "https://api.github.com"
STAR_THRESHOLD = 1000
PAGE_SIZE = 50

LABEL_REQUEST = "upstream-request"
LABEL_ELIGIBLE = "upstream-eligible"
LABEL_INELIGIBLE = "upstream-ineligible"
LABEL_DEFERRED = "upstream-deferred"
LABEL_WONTDO = "upstream-wontdo"
ALL_LABELS = [
    LABEL_REQUEST,
    LABEL_ELIGIBLE,
    LABEL_INELIGIBLE,
    LABEL_DEFERRED,
    LABEL_WONTDO,
]

# Upstream label names (lowercased) that map to local eligibility labels.
_WONTDO_LABELS = {
    "wontfix",
    "wont-do",
    "won't do",
    "not planned",
    "out of scope",
    "out-of-scope",
    "duplicate",
}
_DEFERRED_LABELS = {"deferred", "on hold", "later", "needs info", "needs-info"}

# Template headings from .github/DISCUSSION_TEMPLATE/request-script.yml,
# in template order, mapped to stable keys.
SECTIONS = [
    ("application_name", "Application Name"),
    ("official_website", "Official Website"),
    ("source_repository", "Source Repository"),
    ("repository_stars", "Repository Stars"),
    ("description", "Description"),
    ("why", "Why should this be added?"),
    ("installation_notes", "Installation Notes"),
    ("exception", "Justification for an exception"),
]
_HEADING_RE = re.compile(r"^###\s+(.+?)\s*$")
_MARKER_RE = re.compile(r"<!--\s*upstream-discussion:(\d+)\s*-->")
_STARS_RE = re.compile(r"([\d][\d,.\s]*)")
_SLUG_RE = re.compile(r"[^a-z0-9]+")


def marker(number: int) -> str:
    return f"<!-- upstream-discussion:{number} -->"


def extract_marker_number(body: str | None) -> int | None:
    if not body:
        return None
    m = _MARKER_RE.search(body)
    return int(m.group(1)) if m else None


def slugify(name: str | None) -> str:
    if not name:
        return ""
    slug = _SLUG_RE.sub("-", name.lower()).strip("-")
    return slug


def parse_stars(text: str | None) -> int | None:
    """Parse a star count like '15,000', '1.2k', '1200', 'N/A'."""
    if not text:
        return None
    cleaned = text.strip().lower().replace(",", "")
    if cleaned in {"", "n/a", "na", "none", "-", "unknown"}:
        return None
    m = _STARS_RE.search(cleaned)
    if not m:
        return None
    raw = m.group(1).replace(" ", "")
    try:
        if "k" in cleaned[m.end():m.end() + 2]:
            return int(round(float(raw) * 1000))
        return int(float(raw))
    except ValueError:
        return None


def parse_template_body(body: str | None) -> dict[str, str]:
    """Split a discussion body into the structured template sections."""
    sections: dict[str, str] = {key: "" for key, _ in SECTIONS}
    if not body:
        return sections
    heading_to_key = {heading.lower(): key for key, heading in SECTIONS}
    current: str | None = None
    buf: list[str] = []

    def flush() -> None:
        if current is not None:
            sections[current] = "\n".join(buf).strip()

    for line in body.splitlines():
        hm = _HEADING_RE.match(line)
        if hm:
            flush()
            # An unrecognized ### heading ends the current section (its
            # content is not part of any template field).
            current = heading_to_key.get(hm.group(1).strip().lower())
            buf = []
        elif current is not None:
            buf.append(line)
    flush()
    return sections


def discussion_labels(discussion: dict) -> list[str]:
    nodes = ((discussion.get("labels") or {}).get("nodes")) or []
    names = []
    for node in nodes:
        if isinstance(node, dict) and node.get("name"):
            names.append(str(node["name"]))
        elif isinstance(node, str):
            names.append(node)
    return names


def eligibility_label(discussion: dict, sections: dict[str, str]) -> str:
    """Map upstream labels + star count to exactly one eligibility label."""
    lowered = {name.lower() for name in discussion_labels(discussion)}
    if lowered & _WONTDO_LABELS:
        return LABEL_WONTDO
    if lowered & _DEFERRED_LABELS:
        return LABEL_DEFERRED
    stars = parse_stars(sections.get("repository_stars", ""))
    if stars is None:
        return LABEL_DEFERRED
    return LABEL_ELIGIBLE if stars >= STAR_THRESHOLD else LABEL_INELIGIBLE


def labels_for(discussion: dict, sections: dict[str, str]) -> list[str]:
    return sorted([LABEL_REQUEST, eligibility_label(discussion, sections)])


def clean_title(title: str | None, sections: dict[str, str]) -> str:
    app = (sections.get("application_name") or "").strip()
    if app:
        return f"[Upstream request] {app}"
    raw = (title or "Untitled request").strip()
    raw = re.sub(r"^\[Script request\]:\s*", "", raw, flags=re.IGNORECASE)
    return f"[Upstream request] {raw}" if raw else "[Upstream request] Untitled request"


def build_issue_body(discussion: dict, sections: dict[str, str]) -> str:
    number = int(discussion.get("number"))
    author = ((discussion.get("author") or {}).get("login")) or "unknown"
    lines = [
        marker(number),
        "",
        f"Synced from upstream discussion "
        f"[{discussion.get('title', '')}]({discussion.get('url', '')}) "
        f"by @{author} (upvotes: {discussion.get('upvoteCount', 0)}).",
        "",
        "> Comments on the upstream discussion are not mirrored here; "
        "track the discussion upstream for updates.",
        "",
    ]
    for key, heading in SECTIONS:
        value = (sections.get(key) or "").strip()
        lines.append(f"### {heading}")
        lines.append("")
        lines.append(value if value else "_Not provided._")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def scan_existing_slugs(repo_root: Path) -> set[str]:
    """Slugs of ct/*.sh and vm/*-vm.sh scripts present in the checkout."""
    slugs: set[str] = set()
    ct_dir = repo_root / "ct"
    if ct_dir.is_dir():
        for path in ct_dir.glob("*.sh"):
            slugs.add(path.stem)
    vm_dir = repo_root / "vm"
    if vm_dir.is_dir():
        for path in vm_dir.glob("*-vm.sh"):
            slugs.add(path.name[: -len("-vm.sh")])
    return slugs


def _issue_labels(issue: dict) -> list[str]:
    raw = issue.get("labels") or []
    names = []
    for item in raw:
        if isinstance(item, dict) and item.get("name"):
            names.append(str(item["name"]))
        elif isinstance(item, str):
            names.append(item)
    return names


def build_plan(
    discussions: list[dict],
    closed_discussions: list[dict],
    issues: list[dict],
    existing_slugs: set[str],
) -> dict:
    """Compute the deterministic create/update/close/unchanged plan."""
    closed_numbers = {int(d["number"]) for d in closed_discussions if d.get("number") is not None}
    answered_numbers = {
        int(d["number"])
        for d in closed_discussions
        if d.get("number") is not None and d.get("isAnswered")
    }

    # Index open local issues by upstream-discussion marker.
    by_marker: dict[int, dict] = {}
    for issue in issues:
        if issue.get("state", "open") != "open" or "pull_request" in issue:
            continue
        num = extract_marker_number(issue.get("body") or "")
        if num is not None:
            by_marker[num] = issue

    open_by_number = {
        int(d["number"]): d for d in discussions if d.get("number") is not None
    }

    create: list[dict] = []
    update: list[dict] = []
    close: list[dict] = []
    unchanged: list[int] = []

    for number in sorted(open_by_number):
        discussion = open_by_number[number]
        sections = parse_template_body(discussion.get("body") or "")
        slug = slugify(sections.get("application_name", ""))
        title = clean_title(discussion.get("title"), sections)
        body = build_issue_body(discussion, sections)
        labels = labels_for(discussion, sections)
        existing = by_marker.get(number)

        if existing is not None and slug and slug in existing_slugs:
            close.append(
                {
                    "discussion_number": number,
                    "issue_number": existing["number"],
                    "reason": "script-exists",
                    "state_reason": "completed",
                }
            )
            continue

        if existing is None:
            create.append(
                {
                    "discussion_number": number,
                    "title": title,
                    "body": body,
                    "labels": labels,
                    "slug": slug,
                }
            )
        elif (
            existing.get("title") != title
            or (existing.get("body") or "") != body
            or sorted(_issue_labels(existing)) != labels
        ):
            update.append(
                {
                    "discussion_number": number,
                    "issue_number": existing["number"],
                    "title": title,
                    "body": body,
                    "labels": labels,
                    "slug": slug,
                }
            )
        else:
            unchanged.append(number)

    # Auto-close local issues whose upstream discussion closed/was answered.
    planned_close_issues = {c["issue_number"] for c in close}
    for number in sorted(by_marker):
        if number in open_by_number:
            continue
        issue = by_marker[number]
        if issue["number"] in planned_close_issues:
            continue
        if number in closed_numbers or number in answered_numbers:
            close.append(
                {
                    "discussion_number": number,
                    "issue_number": issue["number"],
                    "reason": "upstream-answered" if number in answered_numbers else "upstream-closed",
                    "state_reason": "completed" if number in answered_numbers else "not_planned",
                }
            )

    close.sort(key=lambda c: (c["discussion_number"], c["issue_number"]))
    return {
        "create": create,
        "update": update,
        "close": close,
        "unchanged_issues": sorted(unchanged),
        "counts": {
            "create": len(create),
            "update": len(update),
            "close": len(close),
            "unchanged": len(unchanged),
        },
    }


# --------------------------------------------------------------------------
# Live GitHub access (stdlib urllib only; no shell, no pip installs)
# --------------------------------------------------------------------------

_DISCUSSION_FIELDS = (
    "id number title url createdAt updatedAt closed closedAt stateReason "
    "isAnswered upvoteCount author { login } labels(first: 10) { nodes { name } } body"
)


def _graphql(token: str, query: str, variables: dict) -> dict:
    payload = json.dumps({"query": query, "variables": variables}).encode()
    req = urllib.request.Request(
        GRAPHQL_URL,
        data=payload,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "Content-Type": "application/json",
            "User-Agent": "heretek-sync-discussions",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 - fixed GitHub URL
        data = json.loads(resp.read().decode())
    if data.get("errors"):
        raise RuntimeError(f"GraphQL errors: {data['errors']}")
    return data["data"]


def fetch_discussions(
    token: str, states: str, max_pages: int | None
) -> list[dict]:
    """Fetch paginated discussions for one state ('OPEN' or 'CLOSED')."""
    query = (
        "query($owner: String!, $repo: String!, $categoryId: ID!, "
        "$first: Int!, $after: String) { repository(owner: $owner, name: $repo) { "
        f"discussions(first: $first, categoryId: $categoryId, states: [{states}], "
        "after: $after, orderBy: {field: CREATED_AT, direction: DESC}) { "
        "pageInfo { hasNextPage endCursor } "
        f"nodes {{ {_DISCUSSION_FIELDS} }} }} }} }}"
    )
    nodes: list[dict] = []
    cursor: str | None = None
    page = 0
    while True:
        page += 1
        if max_pages is not None and page > max_pages:
            break
        data = _graphql(
            token,
            query,
            {
                "owner": UPSTREAM_OWNER,
                "repo": UPSTREAM_REPO,
                "categoryId": CATEGORY_ID,
                "first": PAGE_SIZE,
                "after": cursor,
            },
        )
        disc = data["repository"]["discussions"]
        nodes.extend(disc.get("nodes") or [])
        if not disc["pageInfo"]["hasNextPage"]:
            break
        cursor = disc["pageInfo"]["endCursor"]
    return nodes


def _rest(token: str, method: str, path: str, payload: dict | None = None) -> dict:
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        f"{API_URL}{path}",
        data=data,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "Content-Type": "application/json",
            "User-Agent": "heretek-sync-discussions",
        },
        method=method,
    )
    with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 - fixed GitHub URL
        raw = resp.read().decode()
        return json.loads(raw) if raw else {}


def fetch_local_issues(token: str, owner: str, repo: str) -> list[dict]:
    issues: list[dict] = []
    page = 1
    while True:
        batch = _rest(
            token,
            "GET",
            f"/repos/{owner}/{repo}/issues?state=open&per_page=100&page={page}",
        )
        if not isinstance(batch, list) or not batch:
            break
        issues.extend(i for i in batch if "pull_request" not in i)
        if len(batch) < 100:
            break
        page += 1
    return issues


def ensure_labels(token: str, owner: str, repo: str) -> None:
    colors = {
        LABEL_REQUEST: "1d76db",
        LABEL_ELIGIBLE: "0e8a16",
        LABEL_INELIGIBLE: "b60205",
        LABEL_DEFERRED: "fbca04",
        LABEL_WONTDO: "5319e7",
    }
    for name in ALL_LABELS:
        try:
            _rest(token, "POST", f"/repos/{owner}/{repo}/labels",
                  {"name": name, "color": colors[name]})
        except urllib.error.HTTPError as exc:
            if exc.code != 422:  # already exists
                raise


def apply_plan(token: str, owner: str, repo: str, plan: dict) -> dict:
    ensure_labels(token, owner, repo)
    base = f"/repos/{owner}/{repo}/issues"
    created = []
    for item in plan["create"]:
        resp = _rest(token, "POST", base,
                     {"title": item["title"], "body": item["body"], "labels": item["labels"]})
        created.append({"discussion_number": item["discussion_number"], "issue_number": resp.get("number")})
    updated = []
    for item in plan["update"]:
        _rest(token, "PATCH", f"{base}/{item['issue_number']}",
              {"title": item["title"], "body": item["body"], "labels": item["labels"]})
        updated.append(item["issue_number"])
    closed = []
    for item in plan["close"]:
        _rest(token, "PATCH", f"{base}/{item['issue_number']}",
              {"state": "closed", "state_reason": item.get("state_reason", "completed")})
        closed.append(item["issue_number"])
    return {"created": created, "updated": updated, "closed": closed}


def load_fixture(path: Path) -> tuple[list[dict], list[dict], list[dict]]:
    data = json.loads(path.read_text(encoding="utf-8"))
    return (
        list(data.get("discussions") or []),
        list(data.get("closed_discussions") or []),
        list(data.get("issues") or []),
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dry-run", action="store_true",
                        help="Print the plan as JSON without mutating GitHub.")
    parser.add_argument("--max-pages", type=int, default=None,
                        help="Cap pagination per state (testing).")
    parser.add_argument("--fixture", type=Path, default=None,
                        help="Read discussions/issues from a fixture JSON instead of the API.")
    parser.add_argument("--repo-root", type=Path, default=Path.cwd(),
                        help="Checkout root used to detect landed ct/vm scripts.")
    parser.add_argument("--local-owner", default=os.environ.get("LOCAL_OWNER", LOCAL_OWNER))
    parser.add_argument("--local-repo", default=os.environ.get("LOCAL_REPO", LOCAL_REPO))
    args = parser.parse_args(argv)

    existing_slugs = scan_existing_slugs(args.repo_root)

    if args.fixture is not None:
        discussions, closed_discussions, issues = load_fixture(args.fixture)
    else:
        token = os.environ.get("GITHUB_TOKEN", "")
        if not token:
            print("error: GITHUB_TOKEN is not set", file=sys.stderr)
            return 2
        discussions = fetch_discussions(token, "OPEN", args.max_pages)
        # Closed/answered set is only needed to auto-close local mirrors;
        # cap it at the same page budget to bound API cost.
        closed_discussions = fetch_discussions(token, "CLOSED", args.max_pages)
        issues = fetch_local_issues(token, args.local_owner, args.local_repo)

    plan = build_plan(discussions, closed_discussions, issues, existing_slugs)

    if not args.dry_run and args.fixture is None:
        token = os.environ.get("GITHUB_TOKEN", "")
        result = apply_plan(token, args.local_owner, args.local_repo, plan)
        print(json.dumps({"plan_counts": plan["counts"], "applied": result},
                         indent=2, sort_keys=True))
    else:
        print(json.dumps(plan, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

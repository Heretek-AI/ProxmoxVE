#!/usr/bin/env python3
"""Sync upstream ``request-script`` discussions into local GitHub Issues.

Polls ``community-scripts/ProxmoxVE`` discussions in the ``request-script``
category (``DIC_kwDONJEens4Cj7x1``) via the GitHub GraphQL API using only the
stdlib (``urllib.request``) and mirrors **only the discussions upstream has
rejected or left unanswered** into ``Heretek-AI/ProxmoxVE`` Issues. Local
issues are matched to upstream discussions exclusively by the deterministic
HTML marker ``<!-- upstream-discussion:<number> -->`` — never by title alone.

Disposition gates (in order):

1. A landed ``ct/<slug>.sh`` / ``vm/<slug>-vm.sh`` suppresses the mirror
   (existing mirrors close as ``script-exists``).
2. ``in project pipeline`` upstream, or a maintainer comment pointing at
   upstream work-in-progress (``DevScripts`` / already-in-dev), suppresses
   the mirror: upstream is handling it.
3. A maintainer rejection (``wontdo``/``not planned`` label, or rejection
   wording in the *last* MEMBER/COLLABORATOR/OWNER comment) classifies the
   mirror ``upstream-rejected``. Closed-``OUTDATED`` maintainer-rejected
   discussions are mirrored too — upstream closing them is the point.
4. No maintainer comment at all (bot comments do not count) and not
   ``isAnswered`` classifies ``upstream-unanswered``, but only once the
   discussion is older than ``UNANSWERED_MIN_AGE_DAYS``; younger requests
   are mirrored ``upstream-deferred`` (waiting), never dispatched.
5. Light activity gate on the stated source repository: not archived,
   pushed within ``ACTIVITY_MAX_AGE_DAYS``, with a release or tag
   (``upstream-deferred`` when active but releaseless). Inactive mirrors
   close as ``upstream-inactive``; unverifiable sources never create a
   new mirror and leave existing mirrors untouched (a one-off triage may
   have resolved the source by search; the sync must not undo it).
6. Dedupe by stated source repository across all candidate discussions:
   the open/newest discussion is primary; losers never create or reopen
   a mirror, and an open loser mirror closes as ``upstream-duplicate``.
   Weak rejection wording loses to a DevScripts/in-progress pointer in
   the same comment; strong rejection wording (``_REJECT_STRONG``) wins.

An open discussion whose maintainer comment is neither an obvious
rejection nor obvious in-progress work is *unclassified-answered*: no new
mirror is created and an existing mirror is left unchanged.

Local issues are auto-closed when ``ct/<slug>.sh`` or ``vm/<slug>-vm.sh``
lands in the repo, when upstream closes the discussion without a
qualifying rejection (``RESOLVED``/``DUPLICATE``/stale-``OUTDATED``), or
when the activity gate proves the source project inactive. A closed
mirror that later qualifies (aged past the waiting window, or a
closed-rejected discussion) is **reopened** — same issue, marker kept —
never duplicated. ``agent:ready`` is never applied here; only
BillyOutlast may apply it (label-guard workflow).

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
import http.client
import io
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

UPSTREAM_OWNER = "community-scripts"
UPSTREAM_REPO = "ProxmoxVE"
CATEGORY_ID = "DIC_kwDONJEens4Cj7x1"  # slug "request-script" (verified)
LOCAL_OWNER = "Heretek-AI"
LOCAL_REPO = "ProxmoxVE"
GRAPHQL_URL = "https://api.github.com/graphql"
API_URL = "https://api.github.com"
STAR_THRESHOLD = 1000  # retained for parse_stars callers/tests; no longer a gate
PAGE_SIZE = 50
UNANSWERED_MIN_AGE_DAYS = 30
ACTIVITY_MAX_AGE_DAYS = 180

LABEL_REQUEST = "upstream-request"
LABEL_ELIGIBLE = "upstream-eligible"      # legacy; no longer applied
LABEL_INELIGIBLE = "upstream-ineligible"  # legacy; no longer applied
LABEL_DEFERRED = "upstream-deferred"
LABEL_WONTDO = "upstream-wontdo"          # legacy; no longer applied
LABEL_REJECTED = "upstream-rejected"
LABEL_UNANSWERED = "upstream-unanswered"
LABEL_UNVERIFIED = "upstream-unverified"
LABEL_FACTORY_IN_PROGRESS = "factory:in-progress"
LABEL_FACTORY_PR_OPEN = "factory:pr-open"
LABEL_FACTORY_BLOCKED = "factory:blocked"
LABEL_FACTORY_SKIP = "factory:skip"
ALL_LABELS = [
    LABEL_REQUEST,
    LABEL_ELIGIBLE,
    LABEL_INELIGIBLE,
    LABEL_DEFERRED,
    LABEL_WONTDO,
    LABEL_REJECTED,
    LABEL_UNANSWERED,
    LABEL_UNVERIFIED,
    LABEL_FACTORY_IN_PROGRESS,
    LABEL_FACTORY_PR_OPEN,
    LABEL_FACTORY_BLOCKED,
    LABEL_FACTORY_SKIP,
]

_PRESERVED_LABEL_PREFIXES = ("factory:", "priority:")
_PRESERVED_LABEL_EXACT = frozenset({"ready-for-dev"})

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

# Maintainer (MEMBER/COLLABORATOR/OWNER) comment associations. Bot comments
# (e.g. github-actions eligibility notices) deliberately do not count as an
# upstream answer.
_MAINTAINER_ASSOC = {"MEMBER", "COLLABORATOR", "OWNER"}

# Rejection wording observed in maintainer comments on real upstream
# discussions (lowercased substrings, matched against the *last*
# maintainer comment). Deliberately phrases, not single words, to keep
# questions ("Is the project still alive?") from reading as rejections.
_REJECT_WORDS = (
    "won't", "wont", "will never", "never come", "will not added",
    "will not be added", "not add", "not be added", "not planned",
    "out of scope", "declin", "reject", "not to proceed",
    "doesnt meet", "doesn't meet", "doesnt have", "doesn't have",
    "dont have the requirements", "hasnt releases", "no tarball",
    "no release", "has no release", "no releases", "1k stars",
    "not gonna happen", "not gonna happen", "probably not gonna",
    "beta status", "isnt old enough", "isn't old enough",
    "not possible", "doesnt work", "doesn't work", "cant run",
    "can't run", "useless", "wont be making", "won't be making",
    "security concern", "supply chain", "paid subscription",
    "requires a license", "require a license", "needs a license",
    "not a script", "no application", "not suitable", "not eligible",
    "grave", "unusable", "we decided", "do not think we add",
    "i dont get it", "makes the requirements go away", "no longer",
)
_DEV_WORDS = ("devscripts", "already in dev", "already in the dev",
              "in dev branch", "moved to dev", "ready for testing")

# Strong rejection wording: beats a DevScripts/in-progress pointer in the
# same last maintainer comment (e.g. "moved to the script grave — nearly
# unusable"). Weak wording (the long list above) loses to dev handling
# (e.g. "I built a dev script but I dont get it — nothing works").
_REJECT_STRONG = (
    "won't", "wont", "will never", "will not added", "will not be added",
    "not planned", "out of scope", "declin", "reject", "not to proceed",
    "not gonna happen", "grave", "security concern", "paid subscription",
    "requires a license", "require a license",
)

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
_HEADING_RE = re.compile(r"^###[ \t]+(\S.*)$")
_MARKER_RE = re.compile(r"<!--\s*upstream-discussion:(\d+)\s*-->")
_STARS_RE = re.compile(r"([\d][\d,.\s]*)")
_SLUG_RE = re.compile(r"[^a-z0-9]+")


def marker(number: int) -> str:
    return f"<!-- upstream-discussion:{number} -->"


def extract_marker_number(body: str | None) -> int | None:
    if not body:
        return None
    m = _MARKER_RE.search(body)
    if not m:
        return None
    try:
        return int(m.group(1))
    except ValueError:
        # An overlong digit run exceeds Python's int-string conversion
        # limit; treat it as a malformed marker, not a fatal error.
        return None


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
    # European thousands separators: "1.000" is 1000, not 1.0. A grouped
    # form (1-3 digits, then groups of exactly 3) is unambiguous here.
    if re.fullmatch(r"\d{1,3}([.,]\d{3})+", raw):
        try:
            return int(raw.replace(".", "").replace(",", ""))
        except ValueError:
            return None
    try:
        if "k" in cleaned[m.end():m.end() + 2]:
            return int(round(float(raw) * 1000))
        return int(float(raw))
    except (ValueError, OverflowError):
        # OverflowError covers non-finite magnitudes (float() -> inf);
        # both mean "unknown star count" -> upstream-deferred fallback.
        return None


def parse_template_body(body: str | None) -> dict[str, str]:
    """Split a discussion body into the structured template sections."""
    sections: dict[str, str] = dict.fromkeys((key for key, _ in SECTIONS), "")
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


def member_comments(discussion: dict) -> list[dict]:
    """Maintainer comments (MEMBER/COLLABORATOR/OWNER), oldest first."""
    nodes = ((discussion.get("comments") or {}).get("nodes")) or []
    return [c for c in nodes
            if isinstance(c, dict) and c.get("authorAssociation") in _MAINTAINER_ASSOC]


def _last_member_text(discussion: dict) -> str:
    members = member_comments(discussion)
    if not members:
        return ""
    return (members[-1].get("bodyText") or "").lower()


def is_maintainer_rejected(discussion: dict) -> bool:
    """True when upstream maintainers rejected (or label-marked) the request."""
    lowered = {name.lower() for name in discussion_labels(discussion)}
    if lowered & _WONTDO_LABELS:
        return True
    text = _last_member_text(discussion)
    return bool(text) and any(word in text for word in _REJECT_WORDS)


def is_strong_rejection(discussion: dict) -> bool:
    """Strong-tier rejection (wontdo label or strong wording, last comment)."""
    lowered = {name.lower() for name in discussion_labels(discussion)}
    if lowered & _WONTDO_LABELS:
        return True
    text = _last_member_text(discussion)
    return bool(text) and any(word in text for word in _REJECT_STRONG)


def is_dev_handling(discussion: dict) -> bool:
    """True when the last maintainer comment points at upstream in-progress work."""
    text = _last_member_text(discussion)
    return bool(text) and any(word in text for word in _DEV_WORDS)


def discussion_age_days(discussion: dict, now: datetime | None = None) -> int:
    """Age in days; missing/unparseable createdAt degrades to 'very old'."""
    created = discussion.get("createdAt")
    if not created:
        return 10_000
    try:
        dt = datetime.fromisoformat(str(created).replace("Z", "+00:00"))
    except ValueError:
        return 10_000
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return ((now or datetime.now(timezone.utc)) - dt).days


_GITHUB_REPO_RE = re.compile(r"github\.com[/:]([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)")


def extract_github_repo(body: str | None, sections: dict[str, str]) -> str:
    """Best-effort ``owner/repo`` from the Source Repository section,
    falling back to the first github.com link in the body (older template
    versions put the repo under 'Website'). Community-scripts' own links
    are skipped. Returns '' when nothing verifiable is stated."""
    candidates = [sections.get("source_repository", ""), body or ""]
    for text in candidates:
        for m in _GITHUB_REPO_RE.finditer(text or ""):
            owner = m.group(1)
            repo = m.group(2).rstrip(").,/")
            if owner.lower() == "community-scripts" or not repo:
                continue
            return f"{owner}/{repo}"
    return ""


def classify_activity(info: dict | None, now: datetime | None = None) -> str:
    """Map a source-repo activity record to pass/borderline/inactive/unverified.

    ``info`` shape: {"archived": bool, "pushed_at": ISO str,
    "has_release": bool}. ``None`` (no verifiable repo / resolver absent
    in fixture mode) is 'unverified' — callers treat fixture mode
    (activity_resolver=None) as pass, live mode honours unverified.
    """
    if not info:
        return "unverified"
    if info.get("archived"):
        return "inactive"
    pushed = info.get("pushed_at")
    try:
        dt = datetime.fromisoformat(str(pushed).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return "unverified"
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    age = ((now or datetime.now(timezone.utc)) - dt).days
    if age > ACTIVITY_MAX_AGE_DAYS:
        return "inactive"
    return "pass" if info.get("has_release") else "borderline"


def disposition_labels(
    discussion: dict,
    sections: dict[str, str],
    now: datetime | None = None,
    activity_status: str = "pass",
) -> list[str]:
    """Labels for a qualifying mirror (rejected / unanswered / waiting).

    Star counts deliberately play no part: being rejected upstream for
    <1,000 stars (or no tarball) is exactly the population this mirror
    exists to pick up, subject to the light activity gate instead.
    """
    if is_maintainer_rejected(discussion):
        labels = [LABEL_REQUEST, LABEL_REJECTED]
    elif discussion_age_days(discussion, now) <= UNANSWERED_MIN_AGE_DAYS:
        labels = [LABEL_REQUEST, LABEL_DEFERRED]
    else:
        labels = [LABEL_REQUEST, LABEL_UNANSWERED]
    if activity_status == "borderline":
        labels.append(LABEL_DEFERRED)
    elif activity_status == "unverified":
        labels.append(LABEL_UNVERIFIED)
    return sorted(set(labels))


def labels_for(discussion: dict, sections: dict[str, str]) -> list[str]:
    """Backward-compatible label helper (no activity information)."""
    return disposition_labels(discussion, sections)


def _cap_title(text: str) -> str:
    # GitHub rejects titles over 256 characters. A UTF-8 byte cap bounds
    # every plausible counting unit; mirrors match by marker, not title.
    return text.encode("utf-8")[:256].decode("utf-8", errors="ignore")


def clean_title(title: str | None, sections: dict[str, str]) -> str:
    app = (sections.get("application_name") or "").strip()
    if app:
        return _cap_title(f"[Upstream request] {app}")
    raw = (title or "Untitled request").strip()
    raw = re.sub(r"^\[Script request\]:\s*", "", raw, flags=re.IGNORECASE)
    return _cap_title(f"[Upstream request] {raw}" if raw else "[Upstream request] Untitled request")


_NOT_PROVIDED_RE = re.compile(r"^_?\s*not\s+provided\.?\s*_?$", re.IGNORECASE)


def _clean_website(value: str | None) -> str:
    cleaned = (value or "").strip()
    if not cleaned or _NOT_PROVIDED_RE.match(cleaned) or cleaned.lower() in {"n/a", "na", "none", "-"}:
        return ""
    return cleaned


def _intake_disposition(discussion: dict, now: datetime | None = None) -> str:
    if is_maintainer_rejected(discussion):
        return LABEL_REJECTED
    if discussion_age_days(discussion, now) <= UNANSWERED_MIN_AGE_DAYS:
        return LABEL_DEFERRED
    return LABEL_UNANSWERED


def build_intake_comment(
    discussion: dict,
    sections: dict[str, str],
    *,
    now: datetime | None = None,
) -> str:
    app_name = (sections.get("application_name") or "").strip()
    payload = {
        "app_name": app_name,
        "disposition": _intake_disposition(discussion, now),
        "slug": slugify(app_name),
        "source_repo": extract_github_repo(discussion.get("body") or "", sections),
        "website": _clean_website(sections.get("official_website")),
    }
    return f"<!-- heretek-intake: {json.dumps(payload, sort_keys=True, separators=(',', ':'))} -->"


def build_issue_body(
    discussion: dict,
    sections: dict[str, str],
    *,
    now: datetime | None = None,
) -> str:
    number = int(discussion.get("number"))
    author = ((discussion.get("author") or {}).get("login")) or "unknown"
    lines = [
        marker(number),
        build_intake_comment(discussion, sections, now=now),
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
        lines.extend([f"### {heading}", "", value if value else "_Not provided._", ""])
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


def _is_preserved_label(label: str) -> bool:
    return label in _PRESERVED_LABEL_EXACT or label.startswith(_PRESERVED_LABEL_PREFIXES)


def _merge_preserved_labels(target_labels: list[str], existing_labels: list[str]) -> list[str]:
    merged = set(target_labels)
    for label in existing_labels:
        if _is_preserved_label(label):
            merged.add(label)
    return sorted(merged)


def _index_issues_by_marker(
    issues: list[dict],
) -> tuple[dict[int, dict], set[int], dict[int, dict]]:
    """Index local issues by upstream-discussion marker.

    Open issues go into ``by_marker`` (actionable); closed mirrors keep
    their marker in ``closed_markers``/``closed_by_marker`` so a completed
    mirror's identity is retained and no duplicate mirror is ever created
    for it. A closed mirror is only ever *reopened* (same issue, marker
    kept) when its discussion now qualifies under the disposition gates —
    e.g. a mirror closed by the pre-gate import while the discussion was
    still inside the waiting window.
    """
    by_marker: dict[int, dict] = {}
    closed_markers: set[int] = set()
    closed_by_marker: dict[int, dict] = {}
    for issue in issues:
        if "pull_request" in issue:
            continue
        num = extract_marker_number(issue.get("body") or "")
        if num is None:
            continue
        if issue.get("state", "open") == "open":
            by_marker[num] = issue
        else:
            closed_markers.add(num)
            closed_by_marker[num] = issue
    return by_marker, closed_markers, closed_by_marker


def _plan_entry(number: int, title: str, body: str, labels: list[str], slug: str) -> dict:
    return {
        "discussion_number": number,
        "title": title,
        "body": body,
        "labels": labels,
        "slug": slug,
    }


def _close_entry(number: int, issue_number: int, reason: str, state_reason: str) -> dict:
    return {
        "discussion_number": number,
        "issue_number": issue_number,
        "reason": reason,
        "state_reason": state_reason,
    }


def _classify_open_discussion(
    number: int,
    discussion: dict,
    existing: dict | None,
    closed_issue: dict | None,
    existing_slugs: set[str],
    now: datetime | None = None,
    activity_resolver=None,
) -> tuple[str, dict | int | None]:
    """Classify one candidate discussion (open, or closed-rejected).

    Returns skip/unchanged for discussions upstream is handling, has
    answered without a clear rejection, or whose source project is
    inactive/unverifiable. ``activity_resolver=None`` is fixture mode:
    the activity gate is skipped (treated as pass).
    """
    sections = parse_template_body(discussion.get("body") or "")
    slug = slugify(sections.get("application_name", ""))
    title = clean_title(discussion.get("title"), sections)
    body = build_issue_body(discussion, sections, now=now)
    landed = bool(slug) and slug in existing_slugs

    if landed:
        if existing is None:
            return "skip", None
        return "close", _close_entry(number, existing["number"], "script-exists", "completed")

    lowered = {name.lower() for name in discussion_labels(discussion)}
    if "in project pipeline" in lowered or "duplicate" in lowered:
        if existing is None:
            return "skip", None
        reason = "upstream-pipeline" if "in project pipeline" in lowered else "upstream-duplicate"
        return "close", _close_entry(number, existing["number"], reason, "not_planned")

    rejected = is_maintainer_rejected(discussion)
    members = member_comments(discussion)
    if members and is_dev_handling(discussion) and not is_strong_rejection(discussion):
        # Upstream dev work in progress beats weak rejection wording
        # ("built a dev script but I dont get it"); a strong rejection in
        # the same breath ("moved to the script grave") still wins below.
        if existing is None:
            return "skip", None
        return "close", _close_entry(number, existing["number"], "upstream-dev", "not_planned")
    if members and not rejected:
        # Unclassified maintainer answer (question/conditional): upstream
        # has responded, so this is neither unanswered nor a clear
        # rejection. Preserve any existing mirror exactly as triaged.
        return "unchanged", number
    if not rejected and discussion.get("isAnswered"):
        if existing is None:
            return "skip", None
        return "close", _close_entry(number, existing["number"], "upstream-answered", "completed")

    # Qualifying path: maintainer-rejected, or unanswered (possibly still
    # inside the waiting window -> upstream-deferred labels).
    if activity_resolver is None:
        activity_status = "pass"
    else:
        repo = extract_github_repo(discussion.get("body") or "", sections)
        info = activity_resolver(repo) if repo else None
        activity_status = classify_activity(info, now)
    if activity_status == "inactive":
        if existing is None:
            return "skip", None
        return "close", _close_entry(number, existing["number"], "upstream-inactive", "not_planned")
    if activity_status == "unverified" and activity_resolver is not None:
        # Never create a mirror for an unverifiable source; never undo a
        # human/agent triage decision on an existing mirror either.
        return "unchanged", number

    labels = disposition_labels(discussion, sections, now, activity_status)
    if existing is not None:
        labels = _merge_preserved_labels(labels, _issue_labels(existing))
        if (
            existing.get("title") != title
            or (existing.get("body") or "") != body
            or sorted(_issue_labels(existing)) != labels
        ):
            return "update", {"issue_number": existing["number"], **_plan_entry(number, title, body, labels, slug)}
        return "unchanged", number
    if closed_issue is not None:
        labels = _merge_preserved_labels(labels, _issue_labels(closed_issue))
        return "update", {
            "issue_number": closed_issue["number"],
            "reopen": True,
            **_plan_entry(number, title, body, labels, slug),
        }
    return "create", _plan_entry(number, title, body, labels, slug)


def _plan_open_discussions(
    open_by_number: dict[int, dict],
    by_marker: dict[int, dict],
    closed_by_marker: dict[int, dict],
    existing_slugs: set[str],
    now: datetime | None = None,
    activity_resolver=None,
) -> tuple[list[dict], list[dict], list[dict], list[int]]:
    """Decide create/update/close/unchanged for every candidate discussion."""
    buckets: dict[str, list] = {"create": [], "update": [], "close": [], "unchanged": []}
    for number in sorted(open_by_number):
        action, payload = _classify_open_discussion(
            number, open_by_number[number], by_marker.get(number),
            closed_by_marker.get(number), existing_slugs, now, activity_resolver,
        )
        if action in buckets:
            buckets[action].append(payload)
    return buckets["create"], buckets["update"], buckets["close"], buckets["unchanged"]


def _plan_upstream_closures(
    by_marker: dict[int, dict],
    open_by_number: dict[int, dict],
    closed_numbers: set[int],
    answered_numbers: set[int],
    planned_close_issues: set[int],
) -> list[dict]:
    """Auto-close open mirrors whose upstream discussion closed/was answered."""
    planned: list[dict] = []
    for number in sorted(by_marker):
        if number in open_by_number or by_marker[number]["number"] in planned_close_issues:
            continue
        if number in closed_numbers or number in answered_numbers:
            planned.append(
                {
                    "discussion_number": number,
                    "issue_number": by_marker[number]["number"],
                    "reason": "upstream-answered" if number in answered_numbers else "upstream-closed",
                    "state_reason": "completed" if number in answered_numbers else "not_planned",
                }
            )
    return planned


def build_plan(
    discussions: list[dict],
    closed_discussions: list[dict],
    issues: list[dict],
    existing_slugs: set[str],
    *,
    now: datetime | None = None,
    activity_resolver=None,
) -> dict:
    """Compute the deterministic create/update/close/unchanged plan.

    ``activity_resolver`` maps ``owner/repo`` -> activity record dict (or
    None when unverifiable). ``None`` (fixture mode) skips the activity
    gate entirely. ``now`` is injectable for deterministic tests.
    """
    closed_numbers = {int(d["number"]) for d in closed_discussions if d.get("number") is not None}
    answered_numbers = {
        int(d["number"])
        for d in closed_discussions
        if d.get("number") is not None and d.get("isAnswered")
    }
    by_marker, _closed_markers, closed_by_marker = _index_issues_by_marker(issues)
    open_by_number = {
        int(d["number"]): d for d in discussions if d.get("number") is not None
    }
    # Closed-OUTDATED discussions upstream maintainers explicitly rejected
    # are candidates in their own right (that is how a rejected request
    # enters this backlog); all other closed discussions only auto-close
    # their mirrors via _plan_upstream_closures below.
    effective = dict(open_by_number)
    for d in closed_discussions:
        num = d.get("number")
        if num is None or int(num) in effective:
            continue
        if d.get("stateReason") != "OUTDATED":
            continue
        if discussion_age_days(d, now) <= UNANSWERED_MIN_AGE_DAYS:
            continue
        if is_maintainer_rejected(d):
            effective[int(num)] = d

    # Dedupe by stated source repo: multiple discussions often request the
    # same project (re-request after a closed rejection, app/server repo
    # variants). Primary = open discussion preferred, then newest number.
    # Losers never create/reopen a mirror; an open loser mirror closes as
    # upstream-duplicate. Without this the 6-hourly cron would resurrect
    # duplicates a human triage already closed.
    repo_groups: dict[str, list[int]] = {}
    for num, d in effective.items():
        repo = extract_github_repo(
            d.get("body") or "", parse_template_body(d.get("body") or ""))
        if repo:
            repo_groups.setdefault(repo.lower(), []).append(num)
    duplicate_losers: dict[int, int] = {}
    for nums in repo_groups.values():
        if len(nums) < 2:
            continue
        primary = max(nums, key=lambda n: (n in open_by_number, n))
        for n in nums:
            if n != primary:
                duplicate_losers[n] = primary
                del effective[n]

    create, update, close, unchanged = _plan_open_discussions(
        effective, by_marker, closed_by_marker, existing_slugs, now, activity_resolver
    )
    planned_close_issues = {c["issue_number"] for c in close}
    for num in sorted(duplicate_losers):
        iss = by_marker.get(num)
        if iss is not None and iss["number"] not in planned_close_issues:
            close.append(_close_entry(num, iss["number"], "upstream-duplicate", "not_planned"))
            planned_close_issues.add(iss["number"])
    close.extend(
        _plan_upstream_closures(
            by_marker, effective, closed_numbers, answered_numbers, planned_close_issues
        )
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
    "isAnswered upvoteCount author { login } labels(first: 10) { nodes { name } } body "
    "comments(first: 100) { nodes { author { login } authorAssociation createdAt bodyText } }"
)


_RETRYABLE_STATUS = {403, 429, 502, 503}
_UNVERIFIED_HTTP_STATUS = {403, 404, 451}
_RATE_LIMIT_BODY_MARKERS = (
    "secondary rate limit",
    "rate limit",
    "abuse detection",
)
_MAX_ATTEMPTS = 5


def _restore_error_stream(
    exc: urllib.error.HTTPError, old_fp, raw_bytes: bytes
) -> None:
    """Restore exc.fp so downstream callers can still read exc after inspection."""
    if old_fp is None:
        return
    if hasattr(old_fp, "seekable") and old_fp.seekable():
        old_fp.seek(0)
        return
    if hasattr(old_fp, "close"):
        try:
            old_fp.close()
        except Exception:  # noqa: BLE001 - best-effort stream cleanup
            pass
    new_fp = io.BytesIO(raw_bytes)
    exc.fp = new_fp
    if hasattr(exc, "file"):
        exc.file = new_fp
    closer = getattr(exc, "_closer", None)
    if closer is not None and hasattr(closer, "file"):
        closer.file = new_fp
    for attr in ("read", "readline", "readlines"):
        exc.__dict__.pop(attr, None)


def _inspect_error_body(exc: urllib.error.HTTPError) -> tuple[str, bool]:
    """Read and cache an HTTPError body without consuming exc.read().

    Returns ``(body_text, complete)`` where ``complete`` is True only when the
    body read completed without raising. On ``http.client.IncompleteRead``,
    ``partial`` bytes are preserved and decoded while ``complete`` stays False.
    """
    cached = getattr(exc, "_cached_body_state", None)
    if isinstance(cached, tuple) and len(cached) == 2:
        return cached
    body = ""
    complete = False
    old_fp = getattr(exc, "fp", None)
    try:
        raw = old_fp.read() if old_fp is not None else exc.read()
        if isinstance(raw, (bytes, bytearray)):
            raw_bytes = bytes(raw)
            body = raw_bytes.decode(errors="replace").strip()
            complete = True
            try:
                _restore_error_stream(exc, old_fp, raw_bytes)
            except Exception:  # noqa: BLE001 - best-effort stream restore
                pass
        elif isinstance(raw, str):
            body = raw.strip()
            complete = True
    except http.client.IncompleteRead as read_exc:
        partial = getattr(read_exc, "partial", b"")
        if isinstance(partial, (bytes, bytearray)):
            partial_bytes = bytes(partial)
            body = partial_bytes.decode(errors="replace").strip()
            try:
                _restore_error_stream(exc, old_fp, partial_bytes)
            except Exception:  # noqa: BLE001 - best-effort stream restore
                pass
        elif isinstance(partial, str):
            body = partial.strip()
        complete = False
    except Exception:  # noqa: BLE001 - diagnostics only
        body = ""
        complete = False
    state = (body, complete)
    try:
        setattr(exc, "_cached_body_state", state)
    except Exception:  # noqa: BLE001 - best-effort cache on custom exc
        pass
    return state


def _read_error_body(exc: urllib.error.HTTPError) -> str:
    """Read and cache an HTTPError body without consuming exc.read()."""
    body, _ = _inspect_error_body(exc)
    return body


def _classify_403(exc: urllib.error.HTTPError) -> str:
    """Classify an HTTP 403 as 'rate_limit', 'access_failure', or 'unknown'."""
    if getattr(exc, "code", None) != 403:
        return "unknown"
    if exc.headers:
        lowered = {str(k).lower(): str(v).strip() for k, v in exc.headers.items()}
        if lowered.get("x-ratelimit-remaining") == "0" or bool(lowered.get("retry-after")):
            return "rate_limit"
    body, complete = _inspect_error_body(exc)
    body_lower = body.lower()
    if any(marker in body_lower for marker in _RATE_LIMIT_BODY_MARKERS):
        return "rate_limit"
    return "access_failure" if complete else "unknown"


def _is_rate_limit_403(exc: urllib.error.HTTPError) -> bool:
    """Return True when an HTTP 403 response indicates a GitHub rate limit."""
    return _classify_403(exc) == "rate_limit"


def _is_confirmed_access_failure_403(exc: urllib.error.HTTPError) -> bool:
    """Return True only for a complete, non-rate-limit HTTP 403 response."""
    return _classify_403(exc) == "access_failure"


def _retry_delay(exc: urllib.error.HTTPError, attempt: int) -> float:
    retry_after = None
    if exc.headers:
        for k, v in exc.headers.items():
            if str(k).lower() == "retry-after":
                retry_after = v
                break
    if retry_after:
        try:
            return min(float(retry_after), 300.0)
        except ValueError:
            pass  # HTTP-date form: fall through to exponential backoff
    return min(5.0 * (2**attempt), 120.0)


def _read_with_retries(make_request) -> bytes:
    """Run a GitHub request, backing off on secondary rate limits (403/429)."""
    for attempt in range(_MAX_ATTEMPTS):
        try:
            with urllib.request.urlopen(make_request(), timeout=60) as resp:  # noqa: S310 - fixed GitHub URL
                return resp.read()
        except urllib.error.HTTPError as exc:
            if (
                exc.code not in _RETRYABLE_STATUS
                or (exc.code == 403 and _is_confirmed_access_failure_403(exc))
                or attempt == _MAX_ATTEMPTS - 1
            ):
                raise
            body = _read_error_body(exc)
            wait = _retry_delay(exc, attempt)
            print(
                f"warning: HTTP {exc.code} ({body[:200]}); "
                f"retrying in {wait:.0f}s (attempt {attempt + 1}/{_MAX_ATTEMPTS})",
                file=sys.stderr,
            )
            time.sleep(wait)
    raise AssertionError("unreachable: retry loop always returns or raises")


def _graphql(token: str, query: str, variables: dict) -> dict:
    payload = json.dumps({"query": query, "variables": variables}).encode()

    def make_request() -> urllib.request.Request:
        return urllib.request.Request(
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

    data = json.loads(_read_with_retries(make_request).decode())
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

    def make_request() -> urllib.request.Request:
        return urllib.request.Request(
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

    raw = _read_with_retries(make_request).decode()
    return json.loads(raw) if raw else {}


def fetch_local_issues(token: str, owner: str, repo: str) -> list[dict]:
    """Fetch local issues in every state (open + closed).

    Closed mirrors are retained (their marker identity blocks duplicate
    creation in ``build_plan``). The only write ``build_plan`` ever plans
    against a closed mirror is a *reopen* of that same issue when its
    discussion newly qualifies — never a duplicate create.
    """
    issues: list[dict] = []
    page = 1
    while True:
        batch = _rest(
            token,
            "GET",
            f"/repos/{owner}/{repo}/issues?state=all&per_page=100&page={page}",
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
        LABEL_REJECTED: "5319e7",
        LABEL_UNANSWERED: "0e8a16",
        LABEL_UNVERIFIED: "fbca04",
        LABEL_FACTORY_IN_PROGRESS: "fbca04",
        LABEL_FACTORY_PR_OPEN: "0e8a16",
        LABEL_FACTORY_BLOCKED: "d93f0b",
        LABEL_FACTORY_SKIP: "cfd3d7",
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
        time.sleep(0.5)  # pace mutations: avoid secondary rate limits
    updated = []
    for item in plan["update"]:
        payload = {"title": item["title"], "body": item["body"], "labels": item["labels"]}
        if item.get("reopen"):
            payload["state"] = "open"
        _rest(token, "PATCH", f"{base}/{item['issue_number']}", payload)
        updated.append(item["issue_number"])
        time.sleep(0.5)
    closed = []
    for item in plan["close"]:
        _rest(token, "PATCH", f"{base}/{item['issue_number']}",
              {"state": "closed", "state_reason": item.get("state_reason", "completed")})
        closed.append(item["issue_number"])
        time.sleep(0.5)
    return {"created": created, "updated": updated, "closed": closed}


def make_activity_resolver(token: str):
    """Live activity resolver: ``owner/repo`` -> record dict or None.

    Caches per run (one REPO lookup + at most one releases/tags lookup per
    unique source repo). Repo-level HTTP 403 (disabled/private/blocked), 404
    (renamed/deleted/wrongly extracted repo), or 451 (unavailable for legal
    reasons) resolves to None = unverified (or False for a releases/tags
    probe), never an exception. Rate-limit 403s and all other HTTP errors
    propagate through the retrying REST helper.
    """
    cache: dict[str, dict | None] = {}

    def _probe_nonempty_list(repo: str, endpoint: str) -> bool:
        try:
            items = _rest(token, "GET", f"/repos/{repo}/{endpoint}?per_page=1")
        except urllib.error.HTTPError as exc:
            if exc.code == 403 and not _is_confirmed_access_failure_403(exc):
                raise
            if exc.code in _UNVERIFIED_HTTP_STATUS:
                print(
                    f"notice: {endpoint} check skipped for {repo} (HTTP {exc.code})",
                    file=sys.stderr,
                )
                return False
            raise
        return isinstance(items, list) and bool(items)

    def resolve(repo: str) -> dict | None:
        if repo in cache:
            return cache[repo]
        info: dict | None = None
        try:
            data = _rest(token, "GET", f"/repos/{repo}")
        except urllib.error.HTTPError as exc:
            if exc.code == 403 and not _is_confirmed_access_failure_403(exc):
                raise
            if exc.code in _UNVERIFIED_HTTP_STATUS:
                print(
                    f"notice: activity check skipped for {repo} (HTTP {exc.code})",
                    file=sys.stderr,
                )
                cache[repo] = None
                return None
            raise
        if isinstance(data, dict) and data.get("full_name"):
            has_release = (
                _probe_nonempty_list(repo, "releases")
                or _probe_nonempty_list(repo, "tags")
            )
            info = {
                "archived": bool(data.get("archived")),
                "pushed_at": data.get("pushed_at"),
                "has_release": has_release,
            }
        cache[repo] = info
        return info

    return resolve


def load_fixture(path: Path) -> tuple[list[dict], list[dict], list[dict]]:
    """Load a fixture JSON restricted to files inside the working directory."""
    resolved = path.resolve()
    if not resolved.is_relative_to(Path.cwd().resolve()):
        raise ValueError(f"fixture path escapes the working directory: {path}")
    data = json.loads(resolved.read_text(encoding="utf-8"))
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
    activity_resolver = None
    token = ""

    if args.fixture is not None:
        try:
            discussions, closed_discussions, issues = load_fixture(args.fixture)
        except (OSError, ValueError) as exc:
            print(f"error: cannot load fixture: {exc}", file=sys.stderr)
            return 2
    else:
        token = os.environ.get("GITHUB_TOKEN", "")
        if not token:
            print("error: GITHUB_TOKEN is not set", file=sys.stderr)
            return 2
        discussions = fetch_discussions(token, "OPEN", args.max_pages)
        # Closed set drives both mirror closures and closed-rejected
        # creation; cap it at the same page budget to bound API cost.
        closed_discussions = fetch_discussions(token, "CLOSED", args.max_pages)
        issues = fetch_local_issues(token, args.local_owner, args.local_repo)
        activity_resolver = make_activity_resolver(token)

    plan = build_plan(
        discussions, closed_discussions, issues, existing_slugs,
        activity_resolver=activity_resolver,
    )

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

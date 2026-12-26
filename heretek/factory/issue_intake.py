#!/usr/bin/env python3
"""Autonomous issue intake helpers for ``build_from_issue`` and ``issue_intake_poll``.

Parses ``<!-- heretek-intake: {...} -->`` metadata embedded by
``heretek/scripts/sync_discussions.py``, enforces slug validation and
eligibility guards, prioritizes ``upstream-rejected`` ahead of
``upstream-unanswered``, enforces open-PR and batch caps, builds OMK goals
with a verified reference skeleton, and provides fail-safe GitHub REST
helpers for reading issues/PRs/source-repo context and updating lifecycle
labels/comments.
"""

from __future__ import annotations

import base64
import json
import logging
import os
import re
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

LOG = logging.getLogger("heretek.factory.issue_intake")

FACTORY_DIR = Path(__file__).resolve().parent
REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_GITHUB_REPO = os.environ.get("FACTORY_GITHUB_REPO", "Heretek-AI/ProxmoxVE")
DEFAULT_GITHUB_TOKEN_FILE = "/etc/factory/github-token.env"
DEFAULT_GH_API_CACHE_URL = os.environ.get("FACTORY_GH_API_PROXY", "")
DEFAULT_MAX_OPEN_PRS = int(os.environ.get("FACTORY_MAX_OPEN_PRS", "10"))
DEFAULT_BATCH_SIZE = int(os.environ.get("FACTORY_ISSUE_BATCH_SIZE", "3"))

FACTORY_LABEL_IN_PROGRESS = "factory:in-progress"
FACTORY_LABEL_PR_OPEN = "factory:pr-open"
FACTORY_LABEL_BLOCKED = "factory:blocked"
FACTORY_LABEL_SKIP = "factory:skip"
FACTORY_LABEL_NEEDS_HUMAN = "factory:needs-human"

ELIGIBLE_DISPOSITION_LABELS = frozenset({"upstream-rejected", "upstream-unanswered"})
BLOCKING_LABELS = frozenset({
    "upstream-deferred",
    FACTORY_LABEL_SKIP,
    FACTORY_LABEL_BLOCKED,
    FACTORY_LABEL_NEEDS_HUMAN,
    FACTORY_LABEL_IN_PROGRESS,
    FACTORY_LABEL_PR_OPEN,
})

SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
SOURCE_REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
INTAKE_MARKER_RE = re.compile(r"<!--\s*heretek-intake:")
INTAKE_COMMENT_RE = re.compile(r"<!--\s*heretek-intake:\s*(\{[^\r\n]*?\})\s*-->")
UPSTREAM_MARKER_RE = re.compile(r"<!--\s*upstream-discussion:(\d+)\s*-->")
UPVOTES_RE = re.compile(r"\(upvotes:\s*(\d+)\)", re.IGNORECASE)
_HEADING_RE = re.compile(r"^###[ \t]+(\S.*)$")
_GITHUB_REPO_RE = re.compile(r"github\.com[/:]([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)")
_NOT_PROVIDED_RE = re.compile(r"^_?\s*not\s+provided\.?\s*_?$", re.IGNORECASE)


def validate_slug(slug: str) -> str:
    """Enforce ``^[a-z0-9][a-z0-9._-]*$`` and reject path traversal."""
    if not isinstance(slug, str):
        raise ValueError("slug must be a string")
    if not slug or ".." in slug or "/" in slug or "\\" in slug:
        raise ValueError(f"invalid slug: {slug!r}")
    if not SLUG_RE.fullmatch(slug):
        raise ValueError(f"invalid slug: {slug!r}")
    return slug


def _clean_optional_field(value: str | None) -> str:
    cleaned = (value or "").strip()
    if not cleaned or _NOT_PROVIDED_RE.match(cleaned) or cleaned.lower() in {"n/a", "na", "none", "-"}:
        return ""
    return cleaned


def _parse_legacy_upstream_body(body: str) -> dict[str, str] | None:
    if not UPSTREAM_MARKER_RE.search(body):
        return None
    sections: dict[str, str] = {}
    current: str | None = None
    buf: list[str] = []
    heading_map = {
        "application name": "application_name",
        "official website": "official_website",
        "source repository": "source_repository",
    }

    def flush() -> None:
        if current is not None:
            sections[current] = "\n".join(buf).strip()

    for line in body.splitlines():
        hm = _HEADING_RE.match(line)
        if hm:
            flush()
            current = heading_map.get(hm.group(1).strip().lower())
            buf = []
        elif current is not None:
            buf.append(line)
    flush()

    app_name = _clean_optional_field(sections.get("application_name"))
    if not app_name:
        return None
    slug = re.sub(r"[^a-z0-9]+", "-", app_name.lower()).strip("-")
    if not slug:
        return None

    source_repo = ""
    for candidate in (sections.get("source_repository", ""), body):
        for m in _GITHUB_REPO_RE.finditer(candidate):
            owner = m.group(1)
            repo = m.group(2).rstrip(").,/")
            if owner.lower() == "community-scripts" or not repo:
                continue
            source_repo = f"{owner}/{repo}"
            break
        if source_repo:
            break

    return {
        "app_name": app_name,
        "disposition": "",
        "slug": slug,
        "source_repo": source_repo,
        "website": _clean_optional_field(sections.get("official_website")),
    }


def parse_heretek_intake(body: str | None) -> dict[str, str] | None:
    """Parse ``<!-- heretek-intake: {...} -->`` (or legacy upstream-discussion template)."""
    if not body or not isinstance(body, str):
        return None
    if INTAKE_MARKER_RE.search(body):
        m = INTAKE_COMMENT_RE.search(body)
        if not m:
            return None
        try:
            raw = json.loads(m.group(1))
        except json.JSONDecodeError:
            return None
        if not isinstance(raw, dict):
            return None
        return {
            "app_name": str(raw.get("app_name") or "").strip(),
            "disposition": str(raw.get("disposition") or "").strip(),
            "slug": str(raw.get("slug") or "").strip(),
            "source_repo": str(raw.get("source_repo") or "").strip(),
            "website": _clean_optional_field(str(raw.get("website") or "")),
        }
    return _parse_legacy_upstream_body(body)


def _issue_labels(issue: dict[str, Any]) -> set[str]:
    out: set[str] = set()
    for item in issue.get("labels") or []:
        if isinstance(item, dict) and item.get("name"):
            out.add(str(item["name"]))
        elif isinstance(item, str) and item:
            out.add(item)
    return out


def _extract_upvotes(issue: dict[str, Any]) -> int:
    raw_up = issue.get("upvoteCount")
    if isinstance(raw_up, int) and not isinstance(raw_up, bool):
        return max(0, raw_up)
    reactions = issue.get("reactions")
    if isinstance(reactions, dict):
        total = reactions.get("total_count")
        if isinstance(total, int) and not isinstance(total, bool):
            return max(0, total)
        plus_one = reactions.get("+1")
        if isinstance(plus_one, int) and not isinstance(plus_one, bool):
            return max(0, plus_one)
    body = str(issue.get("body") or "")
    m = UPVOTES_RE.search(body)
    if m:
        try:
            return max(0, int(m.group(1)))
        except ValueError:
            return 0
    return 0


def is_issue_eligible(
    issue: dict[str, Any],
    existing_slugs: set[str],
    open_pr_branches: set[str],
) -> tuple[bool, str]:
    """Return ``(eligible, reason)`` for one GitHub issue."""
    if not isinstance(issue, dict):
        return False, "invalid-issue"
    if "pull_request" in issue:
        return False, "is-pull-request"
    if str(issue.get("state") or "open").lower() != "open":
        return False, "issue-closed"

    labels = _issue_labels(issue)
    blocked = sorted(labels & BLOCKING_LABELS)
    if blocked:
        return False, f"blocked-label:{blocked[0]}"
    if not (labels & ELIGIBLE_DISPOSITION_LABELS):
        return False, "missing-disposition-label"

    meta = parse_heretek_intake(issue.get("body") or "")
    if not meta:
        return False, "missing-intake-metadata"

    try:
        slug = validate_slug(meta.get("slug", ""))
    except ValueError:
        return False, "invalid-slug"

    if slug in existing_slugs:
        return False, "slug-already-exists"

    issue_number = issue.get("number")
    if isinstance(issue_number, int) and not isinstance(issue_number, bool):
        exact = f"factory/issue-{issue_number}"
        prefix = f"factory/issue-{issue_number}-"
        if any(b == exact or b.startswith(prefix) for b in open_pr_branches):
            return False, "open-pr-exists"

    return True, "eligible"


def prioritize_issues(issues: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Order ``upstream-rejected`` ahead of ``upstream-unanswered``, then upvotes desc, issue# asc."""

    def _sort_key(issue: dict[str, Any]) -> tuple[int, int, int]:
        labels = _issue_labels(issue)
        tier = 0 if "upstream-rejected" in labels else 1
        upvotes = _extract_upvotes(issue)
        num = issue.get("number")
        issue_num = int(num) if isinstance(num, int) and not isinstance(num, bool) else 10**9
        return (tier, -upvotes, issue_num)

    return sorted(issues, key=_sort_key)


def plan_intake_batch(
    issues: list[dict[str, Any]],
    *,
    existing_slugs: set[str],
    open_pr_branches: set[str],
    batch_size: int = DEFAULT_BATCH_SIZE,
    max_open_prs: int = DEFAULT_MAX_OPEN_PRS,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Select up to ``min(batch_size, max_open_prs - len(open_pr_branches))`` eligible issues."""
    eligible: list[dict[str, Any]] = []
    skipped: list[dict[str, Any]] = []

    for issue in issues:
        ok, reason = is_issue_eligible(issue, existing_slugs, open_pr_branches)
        if ok:
            eligible.append(issue)
        else:
            meta = parse_heretek_intake(issue.get("body") or "") or {}
            skipped.append({
                "issue_number": issue.get("number"),
                "slug": meta.get("slug") or "",
                "reason": reason,
            })

    ordered = prioritize_issues(eligible)
    remaining_pr_slots = max(0, int(max_open_prs) - len(open_pr_branches))
    limit = max(0, min(int(batch_size), remaining_pr_slots))

    queued: list[dict[str, Any]] = []
    seen_slugs: set[str] = set()
    for issue in ordered:
        meta = parse_heretek_intake(issue.get("body") or "") or {}
        slug = meta.get("slug", "")
        if slug in seen_slugs:
            skipped.append({
                "issue_number": issue.get("number"),
                "slug": slug,
                "reason": "duplicate-slug-in-batch",
            })
            continue
        if len(queued) >= limit:
            skipped.append({
                "issue_number": issue.get("number"),
                "slug": slug,
                "reason": "open-pr-cap" if remaining_pr_slots == 0 else "batch-cap",
            })
            continue
        seen_slugs.add(slug)
        labels = _issue_labels(issue)
        disposition = "upstream-rejected" if "upstream-rejected" in labels else "upstream-unanswered"
        queued.append({
            "issue_number": issue.get("number"),
            "slug": slug,
            "app_name": meta.get("app_name") or slug,
            "source_repo": meta.get("source_repo") or "",
            "website": meta.get("website") or "",
            "disposition": meta.get("disposition") or disposition,
            "title": str(issue.get("title") or ""),
            "body": str(issue.get("body") or ""),
            "labels": sorted(labels),
        })

    return queued, skipped


def load_reference_skeleton(repo_root: Path | None = None, ref_app: str = "ferron") -> dict[str, str]:
    """Load a verified passing app skeleton (ct, install, frontend JSON) from the repo or deployed reference dir."""
    root = Path(repo_root) if repo_root else REPO_ROOT
    ref_root = FACTORY_DIR / "reference"
    rel_paths = (
        f"ct/{ref_app}.sh",
        f"install/{ref_app}-install.sh",
        f"frontend/public/json/{ref_app}.json",
    )
    skeleton: dict[str, str] = {}
    for rel in rel_paths:
        for base in (root, ref_root):
            path = base / rel
            if path.is_file():
                try:
                    skeleton[rel] = path.read_text(encoding="utf-8", errors="ignore")
                    break
                except OSError:
                    continue
    return skeleton


def build_new_app_goal(
    meta: dict[str, str],
    issue: dict[str, Any],
    ref_files: dict[str, str] | None = None,
    repo_info: dict[str, Any] | None = None,
) -> str:
    """Build a detailed OMK goal for creating a brand-new Heretek app from an issue."""
    slug = validate_slug(meta["slug"])
    app_name = meta.get("app_name") or slug
    source_repo = meta.get("source_repo") or "(not specified)"
    website = meta.get("website") or "(not specified)"
    disposition = meta.get("disposition") or "upstream-rejected"
    issue_number = issue.get("number")
    issue_title = str(issue.get("title") or f"[Upstream request] {app_name}")
    issue_body = str(issue.get("body") or "").strip()[:3000]

    skeleton = ref_files if ref_files is not None else load_reference_skeleton()
    skeleton_blocks = []
    for rel, content in sorted(skeleton.items()):
        skeleton_blocks.append(f"--- Reference `{rel}` ---\n{content.strip()[:4000]}")
    skeleton_text = "\n\n".join(skeleton_blocks) if skeleton_blocks else "(reference skeleton unavailable)"

    repo_lines: list[str] = []
    if repo_info:
        if repo_info.get("description"):
            repo_lines.append(f"- Description: {repo_info['description']}")
        if repo_info.get("homepage"):
            repo_lines.append(f"- Homepage: {repo_info['homepage']}")
        if repo_info.get("language"):
            repo_lines.append(f"- Primary language: {repo_info['language']}")
        if repo_info.get("default_branch"):
            repo_lines.append(f"- Default branch: {repo_info['default_branch']}")
        rel = repo_info.get("latest_release")
        if isinstance(rel, dict) and rel.get("tag_name"):
            assets = ", ".join(str(a) for a in (rel.get("assets") or [])[:12]) or "(no binary assets listed)"
            repo_lines.append(f"- Latest release `{rel['tag_name']}` assets: {assets}")
        if repo_info.get("readme_excerpt"):
            repo_lines.append(f"\nSource README excerpt:\n{str(repo_info['readme_excerpt'])[:2500]}")
    repo_text = "\n".join(repo_lines) if repo_lines else "(no additional GitHub repo metadata fetched)"

    return (
        f"Create a complete, production-ready Proxmox VE LXC script for `{app_name}` "
        f"(slug `{slug}`) from GitHub issue #{issue_number} ({disposition}).\n\n"
        f"App metadata:\n"
        f"- Issue: #{issue_number} — {issue_title}\n"
        f"- App Name: {app_name}\n"
        f"- Slug: `{slug}`\n"
        f"- Source Repository: {source_repo}\n"
        f"- Website: {website}\n\n"
        f"Issue description:\n{issue_body}\n\n"
        f"Upstream repository context:\n{repo_text}\n\n"
        f"Deliverables (create/update ONLY these files for `{slug}`):\n"
        f"1. `ct/{slug}.sh` — full compatibility with `core/build.func` / `misc/build.func`, "
        f"must implement a working `update_script()`, must NOT reference `homebrew-tap` / `brew` / `tap-pkg.func`.\n"
        f"2. `install/{slug}-install.sh` — full compatibility with `misc/install.func`, "
        f"installs natively inside Debian/Alpine LXC from official releases or distro/language packages "
        f"(zero `homebrew-tap` / `brew` references), creates & enables a systemd/OpenRC service listening on a real TCP port.\n"
        f"3. `frontend/public/json/{slug}.json` — valid app catalog JSON with `\"slug\": \"{slug}\"`, "
        f"valid `categories` IDs from `frontend/public/json/metadata.json`, accurate `interface_port`, and `install_methods`.\n"
        f"4. `heretek/manifest.json` — add `apps[\"{slug}\"]` with `\"classification\": \"heretek-exclusive\"`, "
        f"`\"scope\": \"heretek-exclusive\"`, `\"kind\": \"app\"`, `\"ct_script\": \"ct/{slug}.sh\"`, "
        f"`\"install_script\": \"install/{slug}-install.sh\"`, `\"frontend_json\": \"frontend/public/json/{slug}.json\"`, "
        f"`\"needs_detap\": false`, `\"uses_homebrew_tap\": false`, `\"status\": \"UNTESTED\"`, "
        f"`\"lane\": null`, `\"commit_sha\": null`, `\"tested_at\": null`, `\"source_issue\": {issue_number}`.\n\n"
        f"Requirements:\n"
        f"- Must pass `pregate.py` (`bash -n`, `shellcheck --severity=warning --exclude=SC1090`, "
        f"frontend JSON checks, and `pytest heretek/factory/tests/test_manifest.py`) with exit code 0.\n"
        f"- Keep shell code SonarCloud-clean: do not embed literal `http://` URLs in ct/install scripts "
        f"(use https for downloads; use a scheme variable or scheme-less `host:port` banner for local probes); "
        f"include a default `*) ;;` branch in every `case` statement; avoid repeating empty-string literals.\n"
        f"- Must start a listening service matching `interface_port` so the shard probe passes.\n"
        f"- Do not run the LXC installer yourself; the factory will verify it end-to-end in Proxmox.\n\n"
        f"Verified passing reference skeleton (`ferron`):\n\n{skeleton_text}\n"
    )


def _get_github_token(explicit: str | None = None) -> str:
    if explicit:
        return explicit.strip()
    try:
        from worker_orchestrator import _load_fresh_github_token

        tok = _load_fresh_github_token()
        if tok:
            return tok
    except Exception:  # noqa: BLE001 - fallback if orchestrator unavailable
        pass

    token_file = Path(os.environ.get("FACTORY_GITHUB_TOKEN_FILE", DEFAULT_GITHUB_TOKEN_FILE))
    if token_file.is_file():
        try:
            for raw_line in token_file.read_text(encoding="utf-8").splitlines():
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                if line.startswith("export "):
                    line = line[7:].strip()
                if "=" not in line:
                    continue
                key, val = line.split("=", 1)
                if key.strip() == "GH_TOKEN":
                    cleaned = val.strip().strip('"').strip("'")
                    if cleaned:
                        return cleaned
        except OSError:
            pass
    return os.environ.get("GH_TOKEN", "").strip()


def _github_rest(
    method: str,
    path: str,
    *,
    payload: dict[str, Any] | list[Any] | None = None,
    token: str | None = None,
    base_url: str = "https://api.github.com",
    timeout: int = 30,
) -> Any:
    tok = _get_github_token(token)
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "heretek-factory-intake",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    url = f"{base_url.rstrip('/')}{path}"
    parsed = urllib.parse.urlsplit(url)
    if tok and parsed.scheme == "https" and parsed.netloc == "api.github.com":
        headers["Authorization"] = f"Bearer {tok}"

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310
        raw = resp.read().decode("utf-8", errors="replace")
    return json.loads(raw) if raw.strip() else {}


def fetch_open_intake_issues(
    repo: str = DEFAULT_GITHUB_REPO,
    *,
    token: str | None = None,
    per_page: int = 100,
    max_pages: int = 10,
) -> list[dict[str, Any]]:
    """Fetch open mirrored ``upstream-request`` issues from GitHub."""
    issues: list[dict[str, Any]] = []
    for page in range(1, max_pages + 1):
        batch = _github_rest(
            "GET",
            f"/repos/{repo}/issues?state=open&labels=upstream-request&per_page={per_page}&page={page}",
            token=token,
        )
        if not isinstance(batch, list) or not batch:
            break
        issues.extend(item for item in batch if isinstance(item, dict) and "pull_request" not in item)
        if len(batch) < per_page:
            break
    return issues


def fetch_open_factory_prs(
    repo: str = DEFAULT_GITHUB_REPO,
    *,
    token: str | None = None,
    per_page: int = 100,
    max_pages: int = 5,
) -> list[dict[str, Any]]:
    """Fetch open PRs targeting ``factory/*`` head branches."""
    prs: list[dict[str, Any]] = []
    for page in range(1, max_pages + 1):
        batch = _github_rest(
            "GET",
            f"/repos/{repo}/pulls?state=open&per_page={per_page}&page={page}",
            token=token,
        )
        if not isinstance(batch, list) or not batch:
            break
        for pr in batch:
            if not isinstance(pr, dict):
                continue
            head_ref = str((pr.get("head") or {}).get("ref") or "")
            if head_ref.startswith("factory/"):
                prs.append(pr)
        if len(batch) < per_page:
            break
    return prs


def update_behind_factory_prs(
    prs: list[dict[str, Any]],
    repo: str = DEFAULT_GITHUB_REPO,
    *,
    token: str | None = None,
) -> list[int]:
    """Update factory PR branches that are behind ``main`` via GitHub's API."""
    updated: list[int] = []
    for pr in prs:
        if not isinstance(pr, dict):
            continue
        number = pr.get("number")
        head_sha = str((pr.get("head") or {}).get("sha") or "").strip()
        if not isinstance(number, int) or not head_sha:
            continue
        detail = _github_rest("GET", f"/repos/{repo}/pulls/{number}", token=token)
        if not isinstance(detail, dict) or detail.get("mergeable_state") != "behind":
            continue
        try:
            _github_rest(
                "PUT",
                f"/repos/{repo}/pulls/{number}/update-branch",
                payload={"expected_head_sha": head_sha},
                token=token,
            )
            updated.append(number)
        except Exception as exc:  # noqa: BLE001 - maintenance best effort
            LOG.warning("failed updating behind PR #%s: %s", number, exc)
    return updated


def open_pr_head_branches(prs: list[dict[str, Any]]) -> set[str]:
    return {
        str((pr.get("head") or {}).get("ref") or "").strip()
        for pr in prs
        if isinstance(pr, dict) and (pr.get("head") or {}).get("ref")
    }


def fetch_issue(
    issue_number: int,
    repo: str = DEFAULT_GITHUB_REPO,
    *,
    token: str | None = None,
) -> dict[str, Any]:
    data = _github_rest("GET", f"/repos/{repo}/issues/{int(issue_number)}", token=token)
    return data if isinstance(data, dict) else {}


def github_file_exists_ct(
    slug: str,
    repo: str = DEFAULT_GITHUB_REPO,
    *,
    ref: str = "main",
    token: str | None = None,
) -> bool:
    """Check GitHub contents API for ``ct/<slug>.sh`` (useful when core has no checkout)."""
    validated = validate_slug(slug)
    encoded_ref = urllib.parse.quote(ref, safe="")
    try:
        _github_rest(
            "GET",
            f"/repos/{repo}/contents/ct/{validated}.sh?ref={encoded_ref}",
            token=token,
        )
        return True
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return False
        raise


def update_issue_labels(
    issue_number: int,
    *,
    add: list[str] | None = None,
    remove: list[str] | None = None,
    repo: str = DEFAULT_GITHUB_REPO,
    token: str | None = None,
) -> list[str]:
    """Update issue labels atomically via PUT after reading current labels."""
    issue = fetch_issue(issue_number, repo=repo, token=token)
    current = _issue_labels(issue)
    for lbl in remove or []:
        current.discard(lbl)
    for lbl in add or []:
        if lbl:
            current.add(lbl)
    updated = sorted(current)
    _github_rest(
        "PUT",
        f"/repos/{repo}/issues/{int(issue_number)}/labels",
        payload={"labels": updated},
        token=token,
    )
    return updated


def post_issue_comment(
    issue_number: int,
    body: str,
    repo: str = DEFAULT_GITHUB_REPO,
    *,
    token: str | None = None,
) -> dict[str, Any]:
    data = _github_rest(
        "POST",
        f"/repos/{repo}/issues/{int(issue_number)}/comments",
        payload={"body": body},
        token=token,
    )
    return data if isinstance(data, dict) else {}


def close_issue(
    issue_number: int,
    *,
    repo: str = DEFAULT_GITHUB_REPO,
    token: str | None = None,
    comment: str | None = None,
    state_reason: str = "completed",
) -> dict[str, Any]:
    """Optionally comment on an issue and close it via the REST API."""
    if comment:
        post_issue_comment(issue_number, comment, repo=repo, token=token)
    data = _github_rest(
        "PATCH",
        f"/repos/{repo}/issues/{int(issue_number)}",
        payload={"state": "closed", "state_reason": state_reason},
        token=token,
    )
    return data if isinstance(data, dict) else {}


_GENERIC_APP_SUFFIXES = frozenset({"server", "standalone", "web", "app", "ui", "dashboard", "service"})


def _identity_slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", (text or "").lower()).strip("-")


def _strip_generic_suffixes(slug: str) -> str:
    parts = [part for part in slug.split("-") if part]
    while len(parts) > 1 and parts[-1] in _GENERIC_APP_SUFFIXES:
        parts.pop()
    return "-".join(parts)


def duplicate_candidate_slugs(meta: dict[str, str], existing_slugs: set[str]) -> list[str]:
    """Return existing app slugs whose normalized identity could match ``meta``."""
    raw_slug = _identity_slug(str(meta.get("slug") or ""))
    name_slug = _identity_slug(str(meta.get("app_name") or ""))
    forms = {
        raw_slug,
        _strip_generic_suffixes(raw_slug),
        name_slug,
        _strip_generic_suffixes(name_slug),
    }
    forms.discard("")
    candidates: list[str] = []
    for existing in sorted(existing_slugs):
        ident = _identity_slug(str(existing))
        if not ident:
            continue
        if ident in forms or _strip_generic_suffixes(ident) in forms:
            candidates.append(existing)
        if len(candidates) >= 10:
            break
    return candidates


def fetch_frontend_app_json(
    slug: str,
    *,
    repo: str = DEFAULT_GITHUB_REPO,
    ref: str = "main",
    token: str | None = None,
) -> dict[str, Any] | None:
    """Fetch one existing app's frontend catalog JSON; return None on any failure."""
    try:
        validated = validate_slug(slug)
        payload = _github_rest(
            "GET",
            f"/repos/{repo}/contents/frontend/public/json/{validated}.json?ref={ref}",
            token=token,
        )
        if not isinstance(payload, dict) or payload.get("encoding") != "base64":
            return None
        decoded = base64.b64decode(str(payload.get("content") or "")).decode("utf-8", errors="replace")
        data = json.loads(decoded)
        return data if isinstance(data, dict) else None
    except Exception:  # noqa: BLE001 - duplicate check is best-effort
        return None


def find_duplicate_app(
    meta: dict[str, str],
    existing_slugs: set[str],
    *,
    repo: str = DEFAULT_GITHUB_REPO,
    token: str | None = None,
    fetch_frontend: Any | None = None,
) -> str | None:
    """Return an existing slug when an intake request duplicates a shipped app.

    Exact slug matches short-circuit.  Name/slug variants (for example
    ``wppconnect-server`` vs ``wppconnect``) are confirmed against the existing
    app's frontend JSON (name, documentation/website GitHub repo URL) so
    similarly named but distinct apps are not rejected.
    """
    candidate_slug = str(meta.get("slug") or "").strip()
    if candidate_slug and candidate_slug in existing_slugs:
        return candidate_slug
    fetch = fetch_frontend or (
        lambda slug: fetch_frontend_app_json(slug, repo=repo, token=token)
    )
    cand_name = _identity_slug(str(meta.get("app_name") or ""))
    cand_slug = _identity_slug(candidate_slug)
    source_repo = str(meta.get("source_repo") or "").strip().strip("/").lower()
    for existing in duplicate_candidate_slugs(meta, existing_slugs):
        doc = fetch(existing)
        if not isinstance(doc, dict):
            continue
        existing_name = _identity_slug(str(doc.get("name") or ""))
        existing_slug = _identity_slug(str(doc.get("slug") or existing))
        urls = " ".join(
            str(doc.get(key) or "")
            for key in ("documentation", "website", "repository", "source_repo")
        ).lower()
        if cand_name and existing_name and cand_name == existing_name:
            return existing
        if source_repo and source_repo in urls:
            return existing
        if _strip_generic_suffixes(cand_slug) == _strip_generic_suffixes(existing_slug):
            if existing_name and cand_name and (
                cand_name == existing_name
                or cand_name in existing_name
                or existing_name in cand_name
            ):
                return existing
    return None


def fetch_source_repo_context(
    source_repo: str,
    *,
    token: str | None = None,
    cache_base_url: str | None = None,
) -> dict[str, Any]:
    """Fetch source repo metadata, latest release assets, and README excerpt fail-safely."""
    repo_slug = (source_repo or "").strip().strip("/")
    if not SOURCE_REPO_RE.fullmatch(repo_slug):
        return {}

    bases: list[str] = []
    proxy = (cache_base_url if cache_base_url is not None else DEFAULT_GH_API_CACHE_URL).strip()
    if proxy:
        bases.append(proxy)
    bases.append("https://api.github.com")

    def _safe_get(path: str) -> Any:
        for base in bases:
            try:
                return _github_rest("GET", path, token=token, base_url=base, timeout=10)
            except urllib.error.HTTPError as exc:
                if exc.code in (404, 451):
                    return None
                LOG.debug("source repo fetch %s%s failed HTTP %s", base, path, exc.code)
            except Exception as exc:  # noqa: BLE001 - fail-safe fallback
                LOG.debug("source repo fetch %s%s failed: %s", base, path, exc)
        return None

    context: dict[str, Any] = {"source_repo": repo_slug}
    repo_data = _safe_get(f"/repos/{repo_slug}")
    if isinstance(repo_data, dict):
        context["description"] = repo_data.get("description") or ""
        context["homepage"] = repo_data.get("homepage") or ""
        context["language"] = repo_data.get("language") or ""
        context["default_branch"] = repo_data.get("default_branch") or ""

    release_data = _safe_get(f"/repos/{repo_slug}/releases/latest")
    if isinstance(release_data, dict) and release_data.get("tag_name"):
        assets = [
            str(a.get("name"))
            for a in (release_data.get("assets") or [])
            if isinstance(a, dict) and a.get("name")
        ]
        context["latest_release"] = {
            "tag_name": release_data.get("tag_name"),
            "assets": assets[:25],
        }

    readme_data = _safe_get(f"/repos/{repo_slug}/readme")
    if isinstance(readme_data, dict) and readme_data.get("content"):
        try:
            decoded = base64.b64decode(str(readme_data["content"])).decode("utf-8", errors="replace")
            context["readme_excerpt"] = decoded[:3000]
        except Exception:  # noqa: BLE001
            pass

    return context

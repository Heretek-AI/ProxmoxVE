#!/usr/bin/env python3
"""Unit tests for heretek/scripts/sync_discussions.py (stdlib unittest).

Covers template parsing, slug generation, marker matching, label
assignment, and auto-close logic. No network access: all inputs are
in-memory fixtures shaped like the GitHub GraphQL/REST payloads.
"""

from __future__ import annotations

import email.message
import http.client
import io
import sys
import unittest
import urllib.error
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "heretek" / "scripts"))

import sync_discussions as sd  # noqa: E402

FULL_BODY = """### Application Name

MyApp

### Official Website

https://example.com

### Source Repository

https://github.com/example/myapp

### Repository Stars

2,500

### Description

A thing that does stuff.

### Why should this be added?

Users want it.

### Installation Notes

Port 8080.

### Justification for an exception

None needed.
"""


def discussion(number=101, title="[Script request]: MyApp", body=FULL_BODY,
               labels=("enhancement",), answered=False,
               created_at="2026-01-01T00:00:00Z", comments=(), state_reason=None):
    return {
        "id": f"D_{number}",
        "number": number,
        "title": title,
        "url": f"https://github.com/community-scripts/ProxmoxVE/discussions/{number}",
        "createdAt": created_at,
        "closed": False,
        "isAnswered": answered,
        "stateReason": state_reason,
        "upvoteCount": 7,
        "author": {"login": "alice"},
        "labels": {"nodes": [{"name": n} for n in labels]},
        "comments": {"nodes": list(comments)},
        "body": body,
    }


def member_comment(text, association="MEMBER", login="maintainer"):
    return {
        "author": {"login": login},
        "authorAssociation": association,
        "createdAt": "2026-01-02T00:00:00Z",
        "bodyText": text,
    }


def issue(number, marker_number, title="[Upstream request] MyApp", labels=("upstream-request",)):
    return {
        "number": number,
        "title": title,
        "body": f"<!-- upstream-discussion:{marker_number} -->\n\nstale",
        "labels": [{"name": n} for n in labels],
        "state": "open",
    }


class TemplateParsingTests(unittest.TestCase):
    def test_parses_all_eight_sections(self):
        sections = sd.parse_template_body(FULL_BODY)
        self.assertEqual(sections["application_name"], "MyApp")
        self.assertEqual(sections["official_website"], "https://example.com")
        self.assertEqual(sections["source_repository"], "https://github.com/example/myapp")
        self.assertEqual(sections["repository_stars"], "2,500")
        self.assertEqual(sections["description"], "A thing that does stuff.")
        self.assertEqual(sections["why"], "Users want it.")
        self.assertEqual(sections["installation_notes"], "Port 8080.")
        self.assertEqual(sections["exception"], "None needed.")

    def test_missing_sections_are_empty(self):
        sections = sd.parse_template_body("### Application Name\n\nSolo\n")
        self.assertEqual(sections["application_name"], "Solo")
        self.assertEqual(sections["description"], "")
        self.assertEqual(sections["repository_stars"], "")

    def test_empty_body_yields_all_empty(self):
        sections = sd.parse_template_body("")
        self.assertTrue(all(v == "" for v in sections.values()))

    def test_unknown_headings_ignored(self):
        body = "### Application Name\n\nX\n\n### Something Else\n\ny\n"
        sections = sd.parse_template_body(body)
        self.assertEqual(sections["application_name"], "X")

    def test_parse_stars_variants(self):
        self.assertEqual(sd.parse_stars("15,000"), 15000)
        self.assertEqual(sd.parse_stars("1200"), 1200)
        self.assertEqual(sd.parse_stars("900"), 900)
        self.assertEqual(sd.parse_stars("1.2k"), 1200)
        # European thousands separators must not read as decimals.
        self.assertEqual(sd.parse_stars("1.000"), 1000)
        self.assertEqual(sd.parse_stars("3.200"), 3200)
        self.assertIsNone(sd.parse_stars("N/A"))
        self.assertIsNone(sd.parse_stars(""))
        self.assertIsNone(sd.parse_stars(None))

    def test_slugify(self):
        self.assertEqual(sd.slugify("Home Assistant"), "home-assistant")
        self.assertEqual(sd.slugify("Pi-hole! v2"), "pi-hole-v2")
        self.assertEqual(sd.slugify("  Spaces  "), "spaces")
        self.assertEqual(sd.slugify(""), "")
        self.assertEqual(sd.slugify(None), "")


class MarkerTests(unittest.TestCase):
    def test_marker_roundtrip(self):
        self.assertEqual(sd.marker(42), "<!-- upstream-discussion:42 -->")
        self.assertEqual(sd.extract_marker_number("<!-- upstream-discussion:42 -->"), 42)

    def test_no_marker(self):
        self.assertIsNone(sd.extract_marker_number("no marker here"))
        self.assertIsNone(sd.extract_marker_number(""))
        self.assertIsNone(sd.extract_marker_number(None))

    def test_marker_anywhere_in_body(self):
        body = "intro\n<!-- upstream-discussion:7 -->\nmore"
        self.assertEqual(sd.extract_marker_number(body), 7)


class LabelTests(unittest.TestCase):
    def test_unanswered_old_request_labels(self):
        d = discussion()
        sections = sd.parse_template_body(FULL_BODY)
        self.assertEqual(sd.labels_for(d, sections),
                         ["upstream-request", "upstream-unanswered"])

    def test_star_count_is_not_a_gate(self):
        # Below-threshold stars used to mean ineligible; the mirror exists
        # precisely for upstream-rejected-by-policy requests now.
        body = FULL_BODY.replace("2,500", "50")
        d = discussion(body=body)
        sections = sd.parse_template_body(body)
        self.assertEqual(sd.labels_for(d, sections),
                         ["upstream-request", "upstream-unanswered"])

    def test_wontdo_label_means_rejected(self):
        d = discussion(labels=("enhancement", "wontfix"))
        self.assertTrue(sd.is_maintainer_rejected(d))
        sections = sd.parse_template_body(FULL_BODY)
        self.assertIn("upstream-rejected", sd.labels_for(d, sections))

    def test_always_includes_request_label(self):
        d = discussion(labels=())
        sections = sd.parse_template_body(FULL_BODY)
        self.assertIn("upstream-request", sd.labels_for(d, sections))


class PlanTests(unittest.TestCase):
    def test_create_when_no_existing_issue(self):
        plan = sd.build_plan([discussion()], [], [], set())
        self.assertEqual(plan["counts"]["create"], 1)
        item = plan["create"][0]
        self.assertEqual(item["discussion_number"], 101)
        self.assertEqual(item["title"], "[Upstream request] MyApp")
        self.assertIn("<!-- upstream-discussion:101 -->", item["body"])
        self.assertEqual(item["slug"], "myapp")

    def test_update_when_existing_is_stale(self):
        existing = issue(5001, 101)
        plan = sd.build_plan([discussion()], [], [existing], set())
        self.assertEqual(plan["counts"]["update"], 1)
        self.assertEqual(plan["update"][0]["issue_number"], 5001)

    def test_unchanged_when_identical(self):
        # Build the exact issue the sync itself would produce, verify no-op.
        d = discussion()
        sections = sd.parse_template_body(FULL_BODY)
        existing = {
            "number": 5001,
            "title": sd.clean_title(d["title"], sections),
            "body": sd.build_issue_body(d, sections),
            "labels": [{"name": n} for n in sd.labels_for(d, sections)],
            "state": "open",
        }
        plan = sd.build_plan([d], [], [existing], set())
        self.assertEqual(plan["counts"]["unchanged"], 1)
        self.assertEqual(plan["counts"]["create"], 0)
        self.assertEqual(plan["counts"]["update"], 0)

    def test_close_when_script_exists(self):
        existing = issue(5001, 101)
        plan = sd.build_plan([discussion()], [], [existing], {"myapp"})
        self.assertEqual(plan["counts"]["close"], 1)
        self.assertEqual(plan["close"][0]["reason"], "script-exists")
        self.assertEqual(plan["close"][0]["issue_number"], 5001)

    def test_close_when_upstream_answered(self):
        existing = issue(5001, 101)
        closed = discussion(number=101, answered=True)
        plan = sd.build_plan([], [closed], [existing], set())
        self.assertEqual(plan["counts"]["close"], 1)
        self.assertEqual(plan["close"][0]["reason"], "upstream-answered")

    def test_close_when_upstream_closed_unanswered(self):
        existing = issue(5001, 101)
        closed = discussion(number=101, answered=False)
        plan = sd.build_plan([], [closed], [existing], set())
        self.assertEqual(plan["close"][0]["reason"], "upstream-closed")

    def test_title_match_does_not_count_without_marker(self):
        # An existing issue with the same title but NO marker must not be
        # matched — matching is by marker only, never by title.
        existing = {
            "number": 5999,
            "title": "[Upstream request] MyApp",
            "body": "no marker here",
            "labels": [],
            "state": "open",
        }
        plan = sd.build_plan([discussion()], [], [existing], set())
        self.assertEqual(plan["counts"]["create"], 1)
        self.assertEqual(plan["counts"]["update"], 0)

    def test_pull_requests_are_not_issues(self):
        pr = issue(5001, 101)
        pr["pull_request"] = {"url": "https://example.com/pr/1"}
        plan = sd.build_plan([], [], [pr], set())
        self.assertEqual(plan["counts"]["close"], 0)

    def test_deterministic_ordering(self):
        discs = [discussion(number=103), discussion(number=101), discussion(number=102)]
        plan = sd.build_plan(discs, [], [], set())
        numbers = [c["discussion_number"] for c in plan["create"]]
        self.assertEqual(numbers, sorted(numbers))

    def test_clean_title_strips_prefix(self):
        sections = sd.parse_template_body(FULL_BODY)
        self.assertEqual(sd.clean_title("[Script request]: MyApp", sections),
                         "[Upstream request] MyApp")
        empty = sd.parse_template_body("")
        self.assertEqual(sd.clean_title("[Script request]: Foo", empty),
                         "[Upstream request] Foo")


class MalformedInputRegressionTests(unittest.TestCase):
    def test_overlong_marker_number_is_ignored(self):
        body = "<!-- upstream-discussion:{} -->".format("9" * 5000)
        self.assertIsNone(sd.extract_marker_number(body))

    def test_overlong_stars_degrade_to_unknown(self):
        huge = "9" * 400
        self.assertIsNone(sd.parse_stars(huge))
        self.assertIsNone(sd.parse_stars(huge + "k"))

    def test_clean_title_capped_at_256_bytes(self):
        sections = {"application_name": "a" * 300}
        title = sd.clean_title(None, sections)
        self.assertLessEqual(len(title.encode("utf-8")), 256)
        self.assertTrue(title.startswith("[Upstream request] "))
        # Non-ASCII truncation must still decode cleanly.
        sections = {"application_name": "é" * 300}
        title = sd.clean_title(None, sections)
        self.assertLessEqual(len(title.encode("utf-8")), 256)

    def test_landed_script_without_existing_mirror_creates_nothing(self):
        plan = sd.build_plan([discussion()], [], [], {"myapp"})
        self.assertEqual(plan["counts"]["create"], 0)
        self.assertEqual(plan["counts"]["close"], 0)

    def test_closed_mirror_identity_retained(self):
        # A closed mirror is never duplicated: when the discussion now
        # qualifies, the *same* issue is planned for reopen (update with
        # reopen=True), never a fresh create.
        closed = issue(5001, 101)
        closed["state"] = "closed"
        plan = sd.build_plan([discussion()], [], [closed], set())
        self.assertEqual(plan["counts"]["create"], 0)
        self.assertEqual(plan["counts"]["close"], 0)
        self.assertEqual(plan["counts"]["update"], 1)
        self.assertEqual(plan["update"][0]["issue_number"], 5001)
        self.assertTrue(plan["update"][0].get("reopen"))

    def test_closed_mirror_not_reopened_when_excluded(self):
        closed = issue(5001, 101)
        closed["state"] = "closed"
        d = discussion(comments=[member_comment("Is this still maintained?")])
        plan = sd.build_plan([d], [], [closed], set())
        self.assertEqual(plan["counts"]["create"], 0)
        self.assertEqual(plan["counts"]["update"], 0)
        self.assertEqual(plan["counts"]["close"], 0)

    def test_heading_with_trailing_spaces_still_parses(self):
        body = "### Application Name   \n\nSpaced\n"
        sections = sd.parse_template_body(body)
        self.assertEqual(sections["application_name"], "Spaced")


class DispositionGateTests(unittest.TestCase):
    """Rejected/unanswered + active gates (the 2026-12 re-triage rules)."""

    def resolver(self, info):
        return lambda repo: info

    def test_maintainer_question_blocks_create(self):
        d = discussion(comments=[member_comment("Is the project still alive?")])
        plan = sd.build_plan([d], [], [], set())
        self.assertEqual(plan["counts"]["create"], 0)

    def test_bot_comment_is_not_an_answer(self):
        bot = member_comment(
            "Thanks for the justification — flagged investigation",
            association="CONTRIBUTOR", login="github-actions")
        plan = sd.build_plan([discussion(comments=[bot])], [], [], set())
        self.assertEqual(plan["counts"]["create"], 1)
        self.assertIn("upstream-unanswered", plan["create"][0]["labels"])

    def test_too_new_unanswered_waits_as_deferred(self):
        from datetime import datetime, timezone
        now = datetime(2026, 2, 1, tzinfo=timezone.utc)
        d = discussion(created_at="2026-01-20T00:00:00Z")
        plan = sd.build_plan([d], [], [], set(), now=now)
        self.assertEqual(plan["counts"]["create"], 1)
        self.assertEqual(plan["create"][0]["labels"],
                         ["upstream-deferred", "upstream-request"])

    def test_maintainer_rejection_labels_rejected_even_when_recent(self):
        from datetime import datetime, timezone
        now = datetime(2026, 2, 1, tzinfo=timezone.utc)
        d = discussion(
            created_at="2026-01-28T00:00:00Z",
            comments=[member_comment("Doesnt have tarballs / Releases or Tags")])
        plan = sd.build_plan([d], [], [], set(), now=now)
        self.assertEqual(plan["counts"]["create"], 1)
        self.assertIn("upstream-rejected", plan["create"][0]["labels"])

    def test_dev_handling_closes_existing_mirror(self):
        existing = issue(5001, 101)
        d = discussion(comments=[member_comment(
            "community-scripts/DevScripts#123 — Ready for Testing")])
        plan = sd.build_plan([d], [], [existing], set())
        self.assertEqual(plan["counts"]["close"], 1)
        self.assertEqual(plan["close"][0]["reason"], "upstream-dev")

    def test_pipeline_label_closes_existing_mirror(self):
        existing = issue(5001, 101)
        d = discussion(labels=("enhancement", "in project pipeline"))
        plan = sd.build_plan([d], [], [existing], set())
        self.assertEqual(plan["counts"]["close"], 1)
        self.assertEqual(plan["close"][0]["reason"], "upstream-pipeline")

    def test_closed_outdated_rejected_creates_mirror(self):
        closed = discussion(
            number=202, state_reason="OUTDATED",
            comments=[member_comment("Doesnt have 1k Stars!")])
        closed["closed"] = True
        plan = sd.build_plan([], [closed], [], set())
        self.assertEqual(plan["counts"]["create"], 1)
        self.assertEqual(plan["create"][0]["discussion_number"], 202)
        self.assertIn("upstream-rejected", plan["create"][0]["labels"])

    def test_closed_outdated_without_rejection_creates_nothing(self):
        closed = discussion(number=202, state_reason="OUTDATED")
        closed["closed"] = True
        existing = issue(5001, 202)
        plan = sd.build_plan([], [closed], [existing], set())
        self.assertEqual(plan["counts"]["create"], 0)
        self.assertEqual(plan["counts"]["close"], 1)  # mirror closes upstream-closed

    def test_inactive_source_closes_existing_mirror(self):
        existing = issue(5001, 101)
        info = {"archived": True, "pushed_at": "2026-01-01T00:00:00Z",
                "has_release": True}
        plan = sd.build_plan([discussion()], [], [existing], set(),
                             activity_resolver=self.resolver(info))
        self.assertEqual(plan["counts"]["close"], 1)
        self.assertEqual(plan["close"][0]["reason"], "upstream-inactive")

    def test_unverified_source_never_creates(self):
        plan = sd.build_plan([discussion()], [], [], set(),
                             activity_resolver=lambda repo: None)
        self.assertEqual(plan["counts"]["create"], 0)

    def test_duplicate_repo_keeps_only_newest_mirror(self):
        # Two discussions stating the same source repo (FULL_BODY): only
        # the newest may create; the older mirror closes duplicate.
        older = discussion(number=101)
        newer = discussion(number=102)
        existing_older = issue(5001, 101)
        plan = sd.build_plan([older, newer], [], [existing_older], set())
        creates = [c["discussion_number"] for c in plan["create"]]
        self.assertEqual(creates, [102])
        dup_closes = [c for c in plan["close"] if c["reason"] == "upstream-duplicate"]
        self.assertEqual(len(dup_closes), 1)
        self.assertEqual(dup_closes[0]["issue_number"], 5001)

    def test_closed_rejected_duplicate_of_open_discussion_not_created(self):
        open_disc = discussion(number=202)
        closed = discussion(
            number=101, state_reason="OUTDATED",
            comments=[member_comment("Doesnt have 1k Stars!")])
        closed["closed"] = True
        plan = sd.build_plan([open_disc], [closed], [], set())
        creates = [c["discussion_number"] for c in plan["create"]]
        self.assertEqual(creates, [202])

    def test_dev_pointer_beats_weak_rejection_wording(self):
        d = discussion(comments=[member_comment(
            "ive build an dev script for this, but i dont get it. "
            "nothing works. see DevScripts#999")])
        plan = sd.build_plan([d], [], [], set())
        self.assertEqual(plan["counts"]["create"], 0)

    def test_strong_rejection_beats_dev_pointer(self):
        d = discussion(comments=[member_comment(
            "community-scripts/DevScripts#999 I moved the script to "
            "deferred / script grave. Its nearly unusable.")])
        plan = sd.build_plan([d], [], [], set())
        self.assertEqual(plan["counts"]["create"], 1)
        self.assertIn("upstream-rejected", plan["create"][0]["labels"])

    def test_borderline_source_adds_deferred(self):
        from datetime import datetime, timezone
        info = {"archived": False, "pushed_at": "2026-12-01T00:00:00Z",
                "has_release": False}
        plan = sd.build_plan([discussion()], [], [], set(),
                             now=datetime(2026, 12, 15, tzinfo=timezone.utc),
                             activity_resolver=self.resolver(info))
        self.assertEqual(plan["counts"]["create"], 1)
        self.assertIn("upstream-deferred", plan["create"][0]["labels"])
        self.assertIn("upstream-unanswered", plan["create"][0]["labels"])


class ScanSlugsTests(unittest.TestCase):
    def test_scan_existing_slugs(self):
        slugs = sd.scan_existing_slugs(REPO_ROOT)
        # Real repo fixtures verified present during implementation.
        self.assertIn("caddy", slugs)
        self.assertIn("re-agent", slugs)


def _http_error(
    code: int,
    msg: str = "Forbidden",
    headers: dict[str, str] | None = None,
    body: bytes | str = b"",
):
    hdrs = email.message.Message()
    for k, v in (headers or {}).items():
        hdrs[k] = v
    raw = body.encode("utf-8") if isinstance(body, str) else body
    return urllib.error.HTTPError(
        "https://api.github.com/repos/foo/bar", code, msg, hdrs, io.BytesIO(raw)
    )


class ActivityResolverHttpTests(unittest.TestCase):
    def test_is_rate_limit_403_case_insensitive_headers(self):
        for err, expected in (
            (_http_error(403, "Forbidden"), False),
            (_http_error(403, "Forbidden", {"X-RateLimit-Remaining": "42"}), False),
            (_http_error(403, "Forbidden", {"x-ratelimit-remaining": "0"}), True),
            (_http_error(403, "Forbidden", {"retry-after": "60"}), True),
            (
                urllib.error.HTTPError(
                    "https://api.github.com/repos/foo/bar",
                    403,
                    "Forbidden",
                    {"X-RATELIMIT-REMAINING": "0"},
                    io.BytesIO(b""),
                ),
                True,
            ),
            (_http_error(404, "Not Found", {"X-RateLimit-Remaining": "0"}), False),
        ):
            with err:
                self.assertIs(sd._is_rate_limit_403(err), expected)

    def test_read_with_retries_does_not_retry_repo_level_403(self):
        attempts = 0

        def fake_urlopen(_req, timeout=60):
            nonlocal attempts
            attempts += 1
            raise _http_error(403, "Forbidden", {"X-RateLimit-Remaining": "4999"})

        with mock.patch.object(sd.urllib.request, "urlopen", side_effect=fake_urlopen), \
                mock.patch.object(sd.time, "sleep") as sleep_mock:
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                sd._read_with_retries(lambda: "req")
            self.assertEqual(ctx.exception.code, 403)
        self.assertEqual(attempts, 1)
        sleep_mock.assert_not_called()

    def test_confirmed_repo_access_403_body_fails_fast_and_degrades(self):
        attempts = 0
        blocked_body = '{"message":"Repository access blocked"}'

        def fake_urlopen(_req, timeout=60):
            nonlocal attempts
            attempts += 1
            raise _http_error(403, "Forbidden", {"X-RateLimit-Remaining": "4999"}, blocked_body)

        with mock.patch.object(sd.urllib.request, "urlopen", side_effect=fake_urlopen), \
                mock.patch.object(sd.time, "sleep") as sleep_mock:
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                sd._read_with_retries(lambda: "req")
            self.assertEqual(ctx.exception.code, 403)
        self.assertEqual(attempts, 1)
        sleep_mock.assert_not_called()

        stderr = io.StringIO()
        with mock.patch.object(
            sd, "_rest",
            side_effect=_http_error(403, "Forbidden", {"X-RateLimit-Remaining": "4999"}, blocked_body),
        ), redirect_stderr(stderr):
            resolve = sd.make_activity_resolver("tok")
            self.assertIsNone(resolve("blocked/repo"))

    def test_secondary_rate_limit_403_body_without_headers_retries_and_not_cached(self):
        sec_body = '{"message":"You have exceeded a secondary rate limit. Please wait."}'
        abuse_body = '{"message":"You have triggered an Abuse Detection mechanism."}'

        for body_text in (sec_body, abuse_body):
            with self.subTest(body=body_text):
                with _http_error(
                    403, "Forbidden", {"X-RateLimit-Remaining": "4999"}, body_text
                ) as exc:
                    self.assertTrue(sd._is_rate_limit_403(exc))
                    # Must not destructively consume exc.read() for downstream callers.
                    self.assertEqual(exc.read().decode("utf-8"), body_text)

        class _NonSeekableStream:
            def __init__(self, payload: bytes):
                self._payload = payload
                self._done = False
                self.closed = False

            def seekable(self):
                return False

            def read(self, _n=-1):
                if self._done:
                    return b""
                self._done = True
                return self._payload

            def close(self):
                self.closed = True

        non_seek_err = urllib.error.HTTPError(
            "https://api.github.com/repos/foo/bar",
            403,
            "Forbidden",
            {"X-RateLimit-Remaining": "4999"},
            _NonSeekableStream(sec_body.encode("utf-8")),
        )
        try:
            self.assertTrue(sd._is_rate_limit_403(non_seek_err))
            self.assertEqual(non_seek_err.read().decode("utf-8"), sec_body)
        finally:
            non_seek_err.close()

        # _read_with_retries must retry (not fail fast) on secondary-limit body without Retry-After.
        attempts = 0

        class _OkResp:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def read(self):
                return b'{"ok": true}'

        def fake_urlopen(_req, timeout=60):
            nonlocal attempts
            attempts += 1
            if attempts == 1:
                raise _http_error(403, "Forbidden", {"X-RateLimit-Remaining": "4999"}, sec_body)
            return _OkResp()

        stderr = io.StringIO()
        with mock.patch.object(sd.urllib.request, "urlopen", side_effect=fake_urlopen), \
                mock.patch.object(sd.time, "sleep") as sleep_mock, \
                redirect_stderr(stderr):
            raw = sd._read_with_retries(lambda: "req")
        self.assertEqual(raw, b'{"ok": true}')
        self.assertEqual(attempts, 2)
        sleep_mock.assert_called_once()
        self.assertIn("secondary rate limit", stderr.getvalue())

        # Resolver must raise and NOT cache None on /repos/{repo}, and NOT cache False on probes.
        repo_calls = 0

        def fake_rest_repo(_token, _method, path, payload=None):
            nonlocal repo_calls
            if path == "/repos/org/app":
                repo_calls += 1
                if repo_calls == 1:
                    raise _http_error(403, "Forbidden", {"X-RateLimit-Remaining": "4999"}, sec_body)
                return {"full_name": "org/app", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
            if path == "/repos/org/app/releases?per_page=1":
                return [{"tag_name": "v1.0.0"}]
            raise AssertionError(f"unexpected path: {path}")

        with mock.patch.object(sd, "_rest", side_effect=fake_rest_repo):
            resolve = sd.make_activity_resolver("tok")
            with self.assertRaises(urllib.error.HTTPError):
                resolve("org/app")
            info = resolve("org/app")
        self.assertEqual(repo_calls, 2)
        self.assertEqual(
            info,
            {"archived": False, "pushed_at": "2026-12-01T00:00:00Z", "has_release": True},
        )

        # Probe failure due to secondary limit must raise and not cache has_release=False.
        probe_calls = 0

        def fake_rest_probe(_token, _method, path, payload=None):
            nonlocal probe_calls
            if path == "/repos/org/app2":
                return {"full_name": "org/app2", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
            if path == "/repos/org/app2/releases?per_page=1":
                probe_calls += 1
                if probe_calls == 1:
                    raise _http_error(403, "Forbidden", {"X-RateLimit-Remaining": "4999"}, sec_body)
                return [{"tag_name": "v2.0.0"}]
            raise AssertionError(f"unexpected path: {path}")

        with mock.patch.object(sd, "_rest", side_effect=fake_rest_probe):
            resolve = sd.make_activity_resolver("tok")
            with self.assertRaises(urllib.error.HTTPError):
                resolve("org/app2")
            info2 = resolve("org/app2")
        self.assertEqual(probe_calls, 2)
        self.assertEqual(
            info2,
            {"archived": False, "pushed_at": "2026-12-01T00:00:00Z", "has_release": True},
        )

    def test_repo_level_403_404_451_returns_none_and_caches(self):
        for status, reason in ((403, "Forbidden"), (404, "Not Found"), (451, "Unavailable For Legal Reasons")):
            with self.subTest(status=status):
                calls = []

                def fake_rest(_token, _method, path, payload=None):
                    calls.append(path)
                    raise _http_error(status, reason, {"X-RateLimit-Remaining": "4999"})

                stderr = io.StringIO()
                with mock.patch.object(sd, "_rest", side_effect=fake_rest), redirect_stderr(stderr):
                    resolve = sd.make_activity_resolver("tok")
                    self.assertIsNone(resolve("blocked/repo"))
                    self.assertIsNone(resolve("blocked/repo"))

                self.assertEqual(calls, ["/repos/blocked/repo"])
                self.assertIn("blocked/repo", stderr.getvalue())
                self.assertIn(str(status), stderr.getvalue())

    def test_releases_403_falls_back_to_tags_without_crashing(self):
        def fake_rest(_token, _method, path, payload=None):
            if path == "/repos/org/app":
                return {"full_name": "org/app", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
            if path == "/repos/org/app/releases?per_page=1":
                raise _http_error(403, "Forbidden", {"X-RateLimit-Remaining": "4999"})
            if path == "/repos/org/app/tags?per_page=1":
                return [{"name": "v1.0.0"}]
            raise AssertionError(f"unexpected path: {path}")

        stderr = io.StringIO()
        with mock.patch.object(sd, "_rest", side_effect=fake_rest), redirect_stderr(stderr):
            resolve = sd.make_activity_resolver("tok")
            info = resolve("org/app")

        self.assertEqual(
            info,
            {"archived": False, "pushed_at": "2026-12-01T00:00:00Z", "has_release": True},
        )
        self.assertIn("org/app", stderr.getvalue())

    def test_releases_and_tags_403_sets_has_release_false(self):
        def fake_rest(_token, _method, path, payload=None):
            if path == "/repos/org/app":
                return {"full_name": "org/app", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
            if path == "/repos/org/app/releases?per_page=1":
                raise _http_error(403, "Forbidden")
            if path == "/repos/org/app/tags?per_page=1":
                raise _http_error(403, "Forbidden")
            raise AssertionError(f"unexpected path: {path}")

        stderr = io.StringIO()
        with mock.patch.object(sd, "_rest", side_effect=fake_rest), redirect_stderr(stderr):
            resolve = sd.make_activity_resolver("tok")
            info = resolve("org/app")

        self.assertEqual(
            info,
            {"archived": False, "pushed_at": "2026-12-01T00:00:00Z", "has_release": False},
        )

    def test_rate_limit_403_still_raises_on_repo_and_probes(self):
        for hdrs in ({"X-RateLimit-Remaining": "0"}, {"Retry-After": "60"}):
            with self.subTest(endpoint="repo", hdrs=hdrs):
                with mock.patch.object(
                    sd, "_rest", side_effect=_http_error(403, "Forbidden", hdrs)
                ):
                    resolve = sd.make_activity_resolver("tok")
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        resolve("org/app")
                    self.assertEqual(ctx.exception.code, 403)

            with self.subTest(endpoint="releases", hdrs=hdrs):
                def fake_rest_rel(_token, _method, path, payload=None, _hdrs=hdrs):
                    if path == "/repos/org/app":
                        return {"full_name": "org/app", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
                    raise _http_error(403, "Forbidden", _hdrs)

                with mock.patch.object(sd, "_rest", side_effect=fake_rest_rel):
                    resolve = sd.make_activity_resolver("tok")
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        resolve("org/app")
                    self.assertEqual(ctx.exception.code, 403)

            with self.subTest(endpoint="tags", hdrs=hdrs):
                def fake_rest_tags(_token, _method, path, payload=None, _hdrs=hdrs):
                    if path == "/repos/org/app":
                        return {"full_name": "org/app", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
                    if path == "/repos/org/app/releases?per_page=1":
                        return []
                    raise _http_error(403, "Forbidden", _hdrs)

                with mock.patch.object(sd, "_rest", side_effect=fake_rest_tags):
                    resolve = sd.make_activity_resolver("tok")
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        resolve("org/app")
                    self.assertEqual(ctx.exception.code, 403)

    def _truncated_http_response_error(self, body_bytes: bytes, extra_len: int = 16):
        class _FakeSock:
            def __init__(self, payload: bytes):
                self._buf = io.BytesIO(payload)

            def makefile(self, *_args, **_kwargs):
                return self._buf

        raw_http = (
            b"HTTP/1.1 403 Forbidden\r\n"
            b"X-RateLimit-Remaining: 4999\r\n"
            + f"Content-Length: {len(body_bytes) + extra_len}\r\n\r\n".encode("ascii")
            + body_bytes
        )
        resp = http.client.HTTPResponse(_FakeSock(raw_http))
        resp.begin()
        return urllib.error.HTTPError(
            "https://api.github.com/repos/foo/bar",
            403,
            "Forbidden",
            resp.headers,
            resp,
        )

    def test_incomplete_read_with_secondary_limit_partial_retries_and_not_cached(self):
        sec_body = b'{"message":"You have exceeded a secondary rate limit."}'

        with self._truncated_http_response_error(sec_body, extra_len=16) as exc:
            self.assertTrue(sd._is_rate_limit_403(exc))
            self.assertFalse(sd._is_confirmed_access_failure_403(exc))
            self.assertEqual(sd._read_error_body(exc), sec_body.decode("utf-8"))
            self.assertEqual(exc.read(), sec_body)

        class _OkResp:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def read(self):
                return b'{"ok": true}'

        attempts = 0

        def fake_urlopen(_req, timeout=60):
            nonlocal attempts
            attempts += 1
            if attempts == 1:
                raise self._truncated_http_response_error(sec_body, extra_len=16)
            return _OkResp()

        stderr = io.StringIO()
        with mock.patch.object(sd.urllib.request, "urlopen", side_effect=fake_urlopen), \
                mock.patch.object(sd.time, "sleep") as sleep_mock, \
                redirect_stderr(stderr):
            raw = sd._read_with_retries(lambda: "req")
        self.assertEqual(raw, b'{"ok": true}')
        self.assertEqual(attempts, 2)
        sleep_mock.assert_called_once()
        self.assertIn("secondary rate limit", stderr.getvalue())

        repo_calls = 0

        def fake_rest(_token, _method, path, payload=None):
            nonlocal repo_calls
            if path == "/repos/org/incomplete-sec":
                repo_calls += 1
                if repo_calls == 1:
                    raise self._truncated_http_response_error(sec_body, extra_len=16)
                return {"full_name": "org/incomplete-sec", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
            if path == "/repos/org/incomplete-sec/releases?per_page=1":
                return [{"tag_name": "v1.0.0"}]
            raise AssertionError(f"unexpected path: {path}")

        with mock.patch.object(sd, "_rest", side_effect=fake_rest):
            resolve = sd.make_activity_resolver("tok")
            with self.assertRaises(urllib.error.HTTPError):
                resolve("org/incomplete-sec")
            info = resolve("org/incomplete-sec")
        self.assertEqual(repo_calls, 2)
        self.assertEqual(
            info,
            {"archived": False, "pushed_at": "2026-12-01T00:00:00Z", "has_release": True},
        )

    def test_failed_or_incomplete_non_marker_body_reads_never_enter_access_failure_path(self):
        class _FailingStream:
            def __init__(self):
                self.closed = False

            def seekable(self):
                return False

            def read(self, _n=-1):
                raise OSError("socket reset during diagnostic read")

            def close(self):
                self.closed = True

        for make_err in (
            lambda: self._truncated_http_response_error(b"", extra_len=32),
            lambda: self._truncated_http_response_error(b'{"message":"You have', extra_len=32),
            lambda: urllib.error.HTTPError(
                "https://api.github.com/repos/foo/bar",
                403,
                "Forbidden",
                {"X-RateLimit-Remaining": "4999"},
                _FailingStream(),
            ),
        ):
            with make_err() as exc:
                self.assertFalse(sd._is_rate_limit_403(exc))
                self.assertFalse(sd._is_confirmed_access_failure_403(exc))
                self.assertEqual(sd._classify_403(exc), "unknown")

            # _read_with_retries must not treat failed/incomplete body inspection
            # as a confirmed repository-access failure.
            class _OkResp:
                def __enter__(self):
                    return self

                def __exit__(self, *args):
                    return False

                def read(self):
                    return b'{"ok": true}'

            attempts = 0

            def fake_urlopen(_req, timeout=60, _make_err=make_err):
                nonlocal attempts
                attempts += 1
                if attempts == 1:
                    raise _make_err()
                return _OkResp()

            with mock.patch.object(sd.urllib.request, "urlopen", side_effect=fake_urlopen), \
                    mock.patch.object(sd.time, "sleep") as sleep_mock, \
                    redirect_stderr(io.StringIO()):
                raw = sd._read_with_retries(lambda: "req")
            self.assertEqual(raw, b'{"ok": true}')
            self.assertEqual(attempts, 2)
            sleep_mock.assert_called_once()

            # resolve() must raise and must NOT cache None.
            repo_calls = 0

            def fake_rest_repo(_token, _method, path, payload=None, _make_err=make_err):
                nonlocal repo_calls
                if path == "/repos/org/unstable":
                    repo_calls += 1
                    if repo_calls == 1:
                        raise _make_err()
                    return {"full_name": "org/unstable", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
                if path == "/repos/org/unstable/releases?per_page=1":
                    return [{"tag_name": "v1.0.0"}]
                raise AssertionError(f"unexpected path: {path}")

            with mock.patch.object(sd, "_rest", side_effect=fake_rest_repo):
                resolve = sd.make_activity_resolver("tok")
                with self.assertRaises(urllib.error.HTTPError):
                    resolve("org/unstable")
                info = resolve("org/unstable")
            self.assertEqual(repo_calls, 2)
            self.assertEqual(
                info,
                {"archived": False, "pushed_at": "2026-12-01T00:00:00Z", "has_release": True},
            )

            # _probe_nonempty_list() must raise and must NOT return/cache False.
            rel_calls = 0

            def fake_rest_rel(_token, _method, path, payload=None, _make_err=make_err):
                nonlocal rel_calls
                if path == "/repos/org/unstable-rel":
                    return {"full_name": "org/unstable-rel", "archived": False, "pushed_at": "2026-12-01T00:00:00Z"}
                if path == "/repos/org/unstable-rel/releases?per_page=1":
                    rel_calls += 1
                    if rel_calls == 1:
                        raise _make_err()
                    return [{"tag_name": "v1.0.0"}]
                raise AssertionError(f"unexpected path: {path}")

            with mock.patch.object(sd, "_rest", side_effect=fake_rest_rel):
                resolve = sd.make_activity_resolver("tok")
                with self.assertRaises(urllib.error.HTTPError):
                    resolve("org/unstable-rel")
                info_rel = resolve("org/unstable-rel")
            self.assertEqual(rel_calls, 2)
            self.assertEqual(
                info_rel,
                {"archived": False, "pushed_at": "2026-12-01T00:00:00Z", "has_release": True},
            )


if __name__ == "__main__":
    unittest.main()

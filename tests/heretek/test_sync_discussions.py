#!/usr/bin/env python3
"""Unit tests for heretek/scripts/sync_discussions.py (stdlib unittest).

Covers template parsing, slug generation, marker matching, label
assignment, and auto-close logic. No network access: all inputs are
in-memory fixtures shaped like the GitHub GraphQL/REST payloads.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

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
               labels=("enhancement",), answered=False):
    return {
        "id": f"D_{number}",
        "number": number,
        "title": title,
        "url": f"https://github.com/community-scripts/ProxmoxVE/discussions/{number}",
        "closed": False,
        "isAnswered": answered,
        "upvoteCount": 7,
        "author": {"login": "alice"},
        "labels": {"nodes": [{"name": n} for n in labels]},
        "body": body,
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
    def test_eligible_above_threshold(self):
        d = discussion()
        sections = sd.parse_template_body(FULL_BODY)
        self.assertEqual(sd.labels_for(d, sections),
                         ["upstream-eligible", "upstream-request"])

    def test_ineligible_below_threshold(self):
        body = FULL_BODY.replace("2,500", "50")
        d = discussion(body=body)
        sections = sd.parse_template_body(body)
        self.assertIn("upstream-ineligible", sd.labels_for(d, sections))

    def test_wontdo_precedence(self):
        d = discussion(labels=("enhancement", "wontfix"))
        sections = sd.parse_template_body(FULL_BODY)
        self.assertEqual(sd.eligibility_label(d, sections), "upstream-wontdo")

    def test_deferred_label_and_unknown_stars(self):
        d = discussion(labels=("deferred",))
        sections = sd.parse_template_body(FULL_BODY)
        self.assertEqual(sd.eligibility_label(d, sections), "upstream-deferred")
        body = FULL_BODY.replace("2,500", "N/A")
        d2 = discussion(body=body)
        sections2 = sd.parse_template_body(body)
        self.assertEqual(sd.eligibility_label(d2, sections2), "upstream-deferred")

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
        body = FULL_BODY.replace("2,500", huge)
        d = discussion(body=body)
        sections = sd.parse_template_body(body)
        self.assertEqual(sd.eligibility_label(d, sections), "upstream-deferred")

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
        closed = issue(5001, 101)
        closed["state"] = "closed"
        plan = sd.build_plan([discussion()], [], [closed], set())
        self.assertEqual(plan["counts"]["create"], 0)
        self.assertEqual(plan["counts"]["update"], 0)
        self.assertEqual(plan["counts"]["close"], 0)

    def test_heading_with_trailing_spaces_still_parses(self):
        body = "### Application Name   \n\nSpaced\n"
        sections = sd.parse_template_body(body)
        self.assertEqual(sections["application_name"], "Spaced")


class ScanSlugsTests(unittest.TestCase):
    def test_scan_existing_slugs(self):
        slugs = sd.scan_existing_slugs(REPO_ROOT)
        # Real repo fixtures verified present during implementation.
        self.assertIn("caddy", slugs)
        self.assertIn("re-agent", slugs)


if __name__ == "__main__":
    unittest.main()

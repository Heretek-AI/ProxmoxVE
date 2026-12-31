import unittest
from datetime import datetime, timedelta, timezone

from tests import fabro_bench as fb

NOW = datetime(2026, 12, 30, 21, 0, tzinfo=timezone.utc)
APP_ID = 6470136


def stamp(minutes_ago: int) -> str:
    return (NOW - timedelta(minutes=minutes_ago)).isoformat().replace("+00:00", "Z")


def status(context: str, state: str, minutes_ago: int, creator: dict | None = None) -> dict:
    return {
        "context": context,
        "state": state,
        "updated_at": stamp(minutes_ago),
        "creator": creator if creator is not None else {"id": APP_ID, "login": "heretek-factory[bot]"},
    }


class TestClassification(unittest.TestCase):
    def test_four_files_single_app(self) -> None:
        files = ["ct/demo.sh", "ct/headers/demo", "install/demo-install.sh", "frontend/public/json/demo.json"]
        self.assertEqual(fb.classify_pr(files, "someone", "NONE"), ("app", "demo", ""))

    def test_app_plus_extra_file_still_benches(self) -> None:
        files = ["ct/demo.sh", "tests/style.py"]
        self.assertEqual(fb.classify_pr(files, "someone", "NONE"), ("app", "demo", ""))

    def test_multiple_apps_invalid(self) -> None:
        kind, slug, reason = fb.classify_pr(["ct/a.sh", "ct/b.sh"], "someone", "NONE")
        self.assertEqual(kind, "invalid")
        self.assertIsNone(slug)
        self.assertIn("multiple apps", reason)

    def test_malformed_app_path_invalid(self) -> None:
        kind, slug, reason = fb.classify_pr(["ct/BadName.sh"], "someone", "NONE")
        self.assertEqual(kind, "invalid")
        self.assertIn("malformed", reason)

    def test_trusted_maintenance(self) -> None:
        self.assertEqual(fb.classify_pr(["tests/bench.sh"], "owner", "OWNER")[0], "maintenance")
        self.assertEqual(fb.classify_pr(["docs/NOTES.md"], "BillyOutlast", "CONTRIBUTOR")[0], "maintenance")

    def test_untrusted_non_app_skipped(self) -> None:
        self.assertEqual(fb.classify_pr(["docs/NOTES.md"], "dependabot[bot]", "NONE")[0], "skip")

    def test_shared_json_is_not_app_namespace(self) -> None:
        self.assertEqual(fb.classify_pr(["frontend/public/json/status.json"], "owner", "OWNER")[0], "maintenance")

    def test_app_slug_regex(self) -> None:
        self.assertEqual(fb.app_slug_for_path("install/13ft-install.sh"), "13ft")
        self.assertIsNone(fb.app_slug_for_path("install/13ft-helper.sh"))


class TestStatusRules(unittest.TestCase):
    def test_factory_creator_by_id_or_login(self) -> None:
        self.assertTrue(fb.creator_is_factory({"creator": {"id": APP_ID, "login": "x"}}, APP_ID))
        self.assertTrue(fb.creator_is_factory({"creator": {"id": 999, "login": "heretek-factory[bot]"}}, APP_ID))
        self.assertFalse(fb.creator_is_factory({"creator": {"id": 999, "login": "BillyOutlast"}}, APP_ID))

    def test_forged_success_does_not_block_valid_bench(self) -> None:
        statuses = [
            status("bench", "success", 5, {"id": 1, "login": "BillyOutlast"}),
        ]
        self.assertEqual(fb.bench_status_decision(statuses, APP_ID, NOW), "retry")

    def test_valid_success_or_failure_is_final(self) -> None:
        self.assertEqual(fb.bench_status_decision([status("bench", "success", 5)], APP_ID, NOW), "final")
        self.assertEqual(fb.bench_status_decision([status("bench", "failure", 5)], APP_ID, NOW), "final")

    def test_pending_is_fresh_then_stale(self) -> None:
        self.assertEqual(fb.bench_status_decision([status("bench", "pending", 5)], APP_ID, NOW), "pending")
        self.assertEqual(fb.bench_status_decision([status("bench", "pending", 45)], APP_ID, NOW), "retry")

    def test_error_backs_off_before_retry(self) -> None:
        self.assertEqual(fb.bench_status_decision([status("bench", "error", 5)], APP_ID, NOW), "pending")
        self.assertEqual(fb.bench_status_decision([status("bench", "error", 15)], APP_ID, NOW), "retry")

    def test_ignores_other_contexts(self) -> None:
        self.assertEqual(fb.bench_status_decision([status("scope", "failure", 5)], APP_ID, NOW), "retry")

    def test_lock_active_only_for_fresh_factory_pending(self) -> None:
        ctx = "bench-lock-20261230-abcd1234"
        self.assertTrue(fb.lock_is_active([status(ctx, "pending", 5)], APP_ID, NOW))
        self.assertFalse(fb.lock_is_active([status(ctx, "pending", 45)], APP_ID, NOW))
        self.assertFalse(fb.lock_is_active([status(ctx, "success", 5)], APP_ID, NOW))
        forged = [status(ctx, "pending", 5, {"id": 1, "login": "BillyOutlast"})]
        self.assertFalse(fb.lock_is_active(forged, APP_ID, NOW))

    def test_forged_newer_lock_does_not_hide_factory_lock(self) -> None:
        factory = status("bench-lock-20261230-aaaa", "pending", 5)
        forged = status("bench-lock-20261230-bbbb", "pending", 1, {"id": 1, "login": "BillyOutlast"})
        self.assertTrue(fb.lock_is_active([forged, factory], APP_ID, NOW))

    def test_lock_winner_earliest_then_context_tiebreak(self) -> None:
        older = status("bench-lock-20261230-bbbb", "pending", 5)
        newer = status("bench-lock-20261230-aaaa", "pending", 2)
        self.assertEqual(fb.choose_lock_winner([newer, older], APP_ID, NOW), "bench-lock-20261230-bbbb")
        tie = status("bench-lock-20261230-aaaa", "pending", 5)
        self.assertEqual(fb.choose_lock_winner([older, tie], APP_ID, NOW), "bench-lock-20261230-aaaa")

    def test_released_context_history_is_not_active(self) -> None:
        released = status("bench-lock-20261230-aaaa", "success", 5)
        old_pending = status("bench-lock-20261230-aaaa", "pending", 10)
        self.assertFalse(fb.lock_is_active([released, old_pending], APP_ID, NOW))


class FakeClient:
    def __init__(self, prs, files, statuses):
        self.prs = prs
        self.files = files
        self.statuses = statuses

    def list_open_prs(self):
        return self.prs

    def pr_files(self, number):
        return self.files[number]

    def commit_statuses(self, sha):
        return self.statuses.get(sha, [])


class TestCandidateSelection(unittest.TestCase):
    def pr(self, number: int, sha: str, *, draft: bool = False, login: str = "heretek-fabro[bot]", association: str = "NONE"):
        return {
            "number": number,
            "draft": draft,
            "head": {"sha": sha},
            "user": {"login": login},
            "author_association": association,
        }

    def test_forged_success_still_selects_app(self) -> None:
        sha = "a" * 40
        client = FakeClient(
            [self.pr(1, sha)],
            {1: ["ct/demo.sh"]},
            {sha: [status("bench", "success", 5, {"id": 1, "login": "BillyOutlast"})]},
        )
        action, pr, slug, _ = fb.choose_candidate(client, APP_ID)
        self.assertEqual((action, pr["number"], slug), ("bench", 1, "demo"))

    def test_valid_success_skips_app(self) -> None:
        sha = "b" * 40
        client = FakeClient(
            [self.pr(2, sha)],
            {2: ["ct/demo.sh"]},
            {sha: [status("bench", "success", 5)]},
        )
        self.assertEqual(fb.choose_candidate(client, APP_ID)[0], "none")

    def test_maintenance_and_draft(self) -> None:
        sha = "c" * 40
        maintenance = self.pr(3, sha, login="BillyOutlast", association="CONTRIBUTOR")
        draft = self.pr(4, "d" * 40, draft=True)
        client = FakeClient(
            [draft, maintenance],
            {3: ["docs/NOTES.md"], 4: ["ct/demo.sh"]},
            {},
        )
        action, pr, slug, _ = fb.choose_candidate(client, APP_ID)
        self.assertEqual((action, pr["number"], slug), ("maintenance", 3, None))


class TestTextHelpers(unittest.TestCase):
    def test_truncate_description(self) -> None:
        text = fb.truncate_description("x" * 200)
        self.assertEqual(len(text), 140)
        self.assertTrue(text.endswith("..."))

    def test_extract_failure_prefers_bench_fail(self) -> None:
        output = "line\nBENCH FAIL app: marker changed\nmore\n"
        self.assertEqual(fb.extract_failure(output), "BENCH FAIL app: marker changed")

    def test_normalize_secret_accepts_base64_and_escaped_newlines(self) -> None:
        import base64

        pem = "-----BEGIN KEY-----\nabc\n-----END KEY-----"
        encoded = base64.b64encode(pem.encode()).decode()
        self.assertEqual(fb.normalize_text_secret(encoded).strip(), pem)
        self.assertEqual(fb.normalize_text_secret("a\\nb").strip(), "a\nb")

    def test_decode_output_handles_bytes_and_none(self) -> None:
        self.assertEqual(fb.decode_output(None), "")
        self.assertEqual(fb.decode_output(b"abc\xff"), "abc\ufffd")
        self.assertEqual(fb.decode_output("ok"), "ok")

    def test_interpret_bench_failure_before_large_diagnostics(self) -> None:
        sha = "a" * 40
        stdout = f"BENCH FAIL demo: marker gone\n--- diagnostics ---\n{'log line\n' * 3000}"
        passed, summary = fb.interpret_bench_result(1, stdout, "", "demo", sha)
        self.assertFalse(passed)
        self.assertEqual(summary, "BENCH FAIL demo: marker gone")

    def test_interpret_bench_pass_requires_exact_line(self) -> None:
        sha = "b" * 40
        self.assertEqual(
            fb.interpret_bench_result(0, f"BENCH PASS demo {sha}\n", "", "demo", sha),
            (True, f"BENCH PASS demo {sha[:12]}"),
        )

    def test_interpret_ssh_failure_is_infra_error(self) -> None:
        with self.assertRaises(fb.BenchError):
            fb.interpret_bench_result(255, "", "Connection refused", "demo", "c" * 40)


if __name__ == "__main__":
    unittest.main()

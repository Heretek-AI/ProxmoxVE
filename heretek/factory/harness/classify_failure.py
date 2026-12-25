#!/usr/bin/env python3
"""Classify a CT E2E harness run into the factory failure taxonomy.

Categories (exact strings used by Hatchet matrix results and docs/STATUS.md):

* ``PASS``         - install, probe, and update all succeeded.
* ``FAIL_STDIN``   - an interactive prompt/read/TUI was reached without a TTY.
* ``FAIL_404``     - an upstream URL/asset returned 404 (stale upstream URL).
* ``FAIL_TIMEOUT`` - the run exceeded its timeout budget.
* ``FAIL_PROBE``   - install/update exited 0 but service/port health failed.
* ``FAIL_OTHER``   - every other non-zero failure.

The function is pure and stdlib-only so shell harnesses and Python workers can
share one classifier.  CLI usage:

    classify_failure.py --log run.log --exit-code 1 [--timed-out] [--probe-failed] [--json]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import asdict, dataclass
from pathlib import Path

PASS = "PASS"
FAIL_STDIN = "FAIL_STDIN"
FAIL_404 = "FAIL_404"
FAIL_TIMEOUT = "FAIL_TIMEOUT"
FAIL_PROBE = "FAIL_PROBE"
FAIL_OTHER = "FAIL_OTHER"

CATEGORIES = (
    PASS,
    FAIL_STDIN,
    FAIL_404,
    FAIL_TIMEOUT,
    FAIL_PROBE,
    FAIL_OTHER,
)

_STDIN_PATTERNS = (
    ("would_you_like", re.compile(r"(?i)would you like\b")),
    ("yes_no_prompt", re.compile(r"(?i)(?:<|\[)y(?:es)?\s*/\s*n(?:o)?(?:>|\])")),
    ("press_enter", re.compile(r"(?i)press (?:enter|any key)")),
    ("enter_prompt", re.compile(r"(?im)^\s*(?:enter|input)\b[^\n]{0,80}:\s*$")),
    ("select_prompt", re.compile(r"(?im)^\s*select\b[^\n]{0,80}:\s*$")),
    ("read_builtin", re.compile(r"(?i)\bread\s+-(?:r|p|t|n|s|a|e|u)\b")),
    ("eof_error", re.compile(r"(?i)\bEOFError\b|EOF when reading a line|unexpected EOF")),
    ("not_a_tty", re.compile(r"(?i)(?:stdin: )?(?:is )?not a tty|no (?:controlling )?tty|not a terminal")),
    ("tty_path", re.compile(r"/dev/tty")),
    ("whiptail", re.compile(r"(?i)\bwhiptail\b|\bdialog:\s")),
    ("termios", re.compile(r"(?i)\btermios\b|\btcgetattr\b|\btcsetattr\b")),
    ("cannot_ask", re.compile(r"(?i)cannot ask the user|cannot prompt|non-interactive(?: mode)?.*(?:required|needs) input")),
)

_NOT_FOUND_PATTERNS = (
    ("http_404", re.compile(r"(?i)\bHTTP(?:\s+Error)?\s*404\b")),
    ("status_404", re.compile(r"(?i)\bstatus(?:\s+code)?[\s:=]+404\b")),
    ("curl_22", re.compile(r"(?i)curl:\s*\(22\).{0,120}(?:404|not found)")),
    ("requested_url_404", re.compile(r"(?i)requested URL returned error:\s*404\b")),
    ("not_found_404", re.compile(r"(?i)\b404\s*[: -]?\s*not found\b|\bnot found\b.{0,40}\b404\b")),
    ("failed_download_404", re.compile(r"(?i)failed to (?:download|fetch).{0,120}\b404\b")),
    ("http_error_404", re.compile(r"(?i)\bHTTPError\b.{0,60}\b404\b")),
)


@dataclass(frozen=True)
class Classification:
    category: str
    reason: str
    matched_pattern: str | None = None


def _first_match(text: str, patterns: tuple[tuple[str, re.Pattern[str]], ...]) -> tuple[str, str] | None:
    for name, pattern in patterns:
        if pattern.search(text):
            return name, pattern.pattern
    return None


def analyze_failure(
    log_text: str = "",
    exit_code: int = 0,
    timed_out: bool = False,
    probe_failed: bool = False,
) -> Classification:
    """Return a :class:`Classification` for one harness run."""

    if timed_out or exit_code == 124:
        return Classification(FAIL_TIMEOUT, "timeout budget exceeded", "timeout")
    if probe_failed:
        return Classification(FAIL_PROBE, "service or port probe failed", "probe")
    if exit_code == 0:
        return Classification(PASS, "all phases succeeded")

    text = log_text or ""
    found_404 = _first_match(text, _NOT_FOUND_PATTERNS)
    if found_404:
        return Classification(FAIL_404, "upstream URL/asset returned 404", found_404[0])
    found_stdin = _first_match(text, _STDIN_PATTERNS)
    if found_stdin:
        return Classification(FAIL_STDIN, "interactive prompt/stdin required", found_stdin[0])
    return Classification(FAIL_OTHER, f"non-zero exit code {exit_code} without a known signature")


def classify_failure(
    log_text: str = "",
    exit_code: int = 0,
    timed_out: bool = False,
    probe_failed: bool = False,
) -> str:
    """Return one of :data:`CATEGORIES` for the given run evidence."""

    return analyze_failure(log_text, exit_code, timed_out, probe_failed).category


# Convenient alias for callers that prefer a verb-first name.
classify = classify_failure


def _read_log(path: str | None) -> str:
    if not path or path == "-":
        if sys.stdin.isatty():
            return ""
        return sys.stdin.read()
    try:
        return Path(path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log_file_pos", nargs="?", help="Optional log file path")
    parser.add_argument("--log", dest="log_file", help="Run log file path")
    parser.add_argument("--exit-code", type=int, default=0)
    parser.add_argument("--timed-out", action="store_true")
    parser.add_argument("--probe-failed", action="store_true")
    parser.add_argument("--json", action="store_true", help="Emit full JSON classification")
    args = parser.parse_args(argv)

    log_path = args.log_file or args.log_file_pos
    result = analyze_failure(
        _read_log(log_path),
        exit_code=args.exit_code,
        timed_out=args.timed_out,
        probe_failed=args.probe_failed,
    )
    if args.json:
        payload = asdict(result)
        print(json.dumps(payload, sort_keys=True))
    else:
        print(result.category)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

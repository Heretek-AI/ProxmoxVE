"""Unit tests for the CT E2E failure classifier."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import pytest

HARNESS_DIR = Path(__file__).resolve().parents[1] / "harness"
if str(HARNESS_DIR) not in sys.path:
    sys.path.insert(0, str(HARNESS_DIR))

import classify_failure as cf  # noqa: E402


def test_categories_match_contract() -> None:
    assert cf.CATEGORIES == (
        "PASS",
        "FAIL_STDIN",
        "FAIL_404",
        "FAIL_TIMEOUT",
        "FAIL_PROBE",
        "FAIL_OTHER",
    )


def test_pass_on_zero_exit() -> None:
    assert cf.classify_failure("Completed successfully!", 0) == cf.PASS


def test_timeout_wins_over_other_signals() -> None:
    log = "curl: (22) The requested URL returned error: 404\nWould you like to continue? <y/N>"
    assert cf.classify_failure(log, exit_code=124) == cf.FAIL_TIMEOUT
    assert cf.classify_failure(log, exit_code=1, timed_out=True) == cf.FAIL_TIMEOUT


def test_probe_failure_wins_over_zero_exit() -> None:
    assert cf.classify_failure("installed ok", exit_code=0, probe_failed=True) == cf.FAIL_PROBE
    assert cf.classify_failure("installed ok", exit_code=1, probe_failed=True) == cf.FAIL_PROBE


@pytest.mark.parametrize(
    "line",
    [
        "curl: (22) The requested URL returned error: 404",
        "HTTP Error 404: Not Found",
        "ERROR 404: Not Found while fetching release",
        "Failed to download asset: status code 404",
        "404 Not Found",
    ],
)
def test_404_signatures(line: str) -> None:
    assert cf.classify_failure(line, exit_code=1) == cf.FAIL_404


@pytest.mark.parametrize(
    "line",
    [
        "Would you like to install xCaddy Addon? <y/N>",
        "Enter a mirror hostname (or 'skip' to abort): ",
        "stdin: is not a tty",
        "EOFError: EOF when reading a line",
        "whiptail: not a terminal",
        "read -r -p 'Continue? ' answer",
        "bash: /dev/tty: No such device or address",
        "termios.error: (25, 'Inappropriate ioctl for device')",
        "TERM environment variable not set; cannot prompt",
    ],
)
def test_stdin_signatures(line: str) -> None:
    assert cf.classify_failure(line, exit_code=1) == cf.FAIL_STDIN


def test_unknown_failure_is_fail_other() -> None:
    assert cf.classify_failure("apt-get failed with exit code 100", exit_code=100) == cf.FAIL_OTHER
    assert cf.classify_failure("", exit_code=2) == cf.FAIL_OTHER


def test_404_takes_precedence_over_generic_prompt_text() -> None:
    log = "Enter a URL:\nHTTP Error 404: Not Found\n"
    assert cf.classify_failure(log, exit_code=1) == cf.FAIL_404


def test_analysis_metadata() -> None:
    result = cf.analyze_failure("HTTP Error 404", exit_code=1)
    assert result.category == cf.FAIL_404
    assert result.matched_pattern


def test_cli_plain_and_json(tmp_path: Path) -> None:
    log = tmp_path / "run.log"
    log.write_text("Would you like to continue? <y/N>\n", encoding="utf-8")
    script = HARNESS_DIR / "classify_failure.py"

    plain = subprocess.run(
        [sys.executable, str(script), "--log", str(log), "--exit-code", "1"],
        capture_output=True,
        text=True,
        check=True,
    )
    assert plain.stdout.strip() == cf.FAIL_STDIN

    as_json = subprocess.run(
        [sys.executable, str(script), "--log", str(log), "--exit-code", "1", "--json"],
        capture_output=True,
        text=True,
        check=True,
    )
    payload = json.loads(as_json.stdout)
    assert payload["category"] == cf.FAIL_STDIN
    assert payload["matched_pattern"] == "would_you_like"

    passed = subprocess.run(
        [sys.executable, str(script), "--log", str(log), "--exit-code", "0"],
        capture_output=True,
        text=True,
        check=True,
    )
    assert passed.stdout.strip() == cf.PASS

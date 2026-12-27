#!/usr/bin/env python3
"""Classify a CT E2E harness run into the factory failure taxonomy.

Categories (exact strings used by Hatchet matrix results and docs/STATUS.md):

* ``PASS``               - install, probe, and update all succeeded.
* ``FAIL_TIMEOUT``       - the run exceeded its timeout budget (or SIGKILL/137).
* ``FAIL_PROBE``         - install/update exited 0 but service/port health failed.
* ``FAIL_RATE_LIMIT``    - upstream HTTP 429 or GitHub API rate-limit 403.
* ``FAIL_TRANSIENT_5XX`` - upstream HTTP 502/503/504 transient gateway error.
* ``FAIL_SYSTEMD``       - systemd service failed to start (exit 150 / Job failed).
* ``FAIL_404``           - an upstream URL/asset returned HTTP 404.
* ``FAIL_APT``           - APT/dpkg package resolution or fetch failure.
* ``FAIL_BUILD``         - language/package build failure (npm/pnpm/cargo/go/pip/make).
* ``FAIL_UPDATE``        - install and initial probe succeeded, update_script failed.
* ``FAIL_STDIN``         - an interactive prompt/read/TUI was reached without a TTY.
* ``FAIL_OTHER``         - every other non-zero failure.

The function is pure and stdlib-only so shell harnesses and Python workers can
share one classifier.  CLI usage:

    classify_failure.py --log run.log --exit-code 1 [--install-rc N] [--update-rc N] [--timed-out] [--probe-failed] [--json]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import asdict, dataclass
from pathlib import Path

PASS = "PASS"
FAIL_TIMEOUT = "FAIL_TIMEOUT"
FAIL_PROBE = "FAIL_PROBE"
FAIL_RATE_LIMIT = "FAIL_RATE_LIMIT"
FAIL_TRANSIENT_5XX = "FAIL_TRANSIENT_5XX"
FAIL_SYSTEMD = "FAIL_SYSTEMD"
FAIL_HARDWARE = "FAIL_HARDWARE"
FAIL_404 = "FAIL_404"
FAIL_APT = "FAIL_APT"
FAIL_BUILD = "FAIL_BUILD"
FAIL_UPDATE = "FAIL_UPDATE"
FAIL_STDIN = "FAIL_STDIN"
FAIL_OTHER = "FAIL_OTHER"

CATEGORIES = (
    PASS,
    FAIL_TIMEOUT,
    FAIL_PROBE,
    FAIL_RATE_LIMIT,
    FAIL_TRANSIENT_5XX,
    FAIL_SYSTEMD,
    FAIL_HARDWARE,
    FAIL_404,
    FAIL_APT,
    FAIL_BUILD,
    FAIL_UPDATE,
    FAIL_STDIN,
    FAIL_OTHER,
)

_ANSI_RE = re.compile(r"\x1b(?:\[[0-9;?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[()][A-Za-z0-9]|[@-Z\\-_])")
_DIAG_FOOTER_RE = re.compile(r"(?m)^===\s*FACTORY CT DIAGNOSTICS\s*===\s*$")
_RECOVERY_MENU_RE = re.compile(
    r"(?m)(?:^\s*What would you like to do\?\s*$)"
    r"|(?:^\s*Select option \[[^\n]*\][^\n]*(?:\n[^\n]*){0,5}/dev/tty)"
)
_BUILD_BANNER_RE = re.compile(
    r"(?m)(?:Using Default Settings|Creating a [^\n]* LXC|PHASE 2: APPLICATION INSTALLATION|Installing )"
)
_FAILING_BLOCK_RE = re.compile(
    r"(?ms)--- Output of the failing (?:step|command) ---\s*\n(.*?)\n\s*-{3,}\s*$"
)
_IN_LINE_RE = re.compile(r"(?m)^.*?\bin line \d+:\s*exit code \d+\s*\([^)]+\).*$")
_ERROR_LINE_RE = re.compile(r"(?m)^.*?\bError:\s+.*$")
_CURL_404_LINE_RE = re.compile(r"^\s*curl:\s*\(22\)\s*The requested URL returned error:\s*404\s*$", re.I)
_HEADERS_404_LINE_RE = re.compile(r"(?i)(?:/headers/.*\b404\b|curl:.*\b404\b.*/headers/)")
_ASCII_BANNER_LINE_RE = re.compile(r"^\s*(?:______|/\s*____/|\\\s*____/|\|\s*/\s*\\|___/)")
_FORK_NOTICE_LINE_RE = re.compile(
    r"Not an official community-scripts repository|Review the source code if this is not your own fork"
)

_RATE_LIMIT_PATTERNS = (
    ("http_429", re.compile(r"(?i)(?:\bHTTP(?:/[0-9.]+|\s+Error)?\s*429\b|\b429\s+Too Many Requests\b|\bToo Many Requests\b|\btoomanyrequests\b)")),
    ("curl_429", re.compile(r"(?i)curl:\s*\(22\).{0,120}\b429\b")),
    ("github_rate_limit", re.compile(r"(?i)(?:API rate limit exceeded|secondary rate limit|x-ratelimit-remaining:\s*0)")),
)

_TRANSIENT_5XX_PATTERNS = (
    ("curl_5xx", re.compile(r"(?i)curl:\s*\(22\).{0,120}\b50[234]\b")),
    ("http_5xx", re.compile(r"(?i)\bHTTP(?:/[0-9.]+|\s+Error)?\s*50[234]\b")),
    ("gateway_5xx", re.compile(r"(?i)(?:\b(?:502\s+)?Bad Gateway\b|\b(?:503\s+)?Service Unavailable\b|\b(?:504\s+)?Gateway Time-?out\b)")),
)

_SYSTEMD_PATTERNS = (
    ("systemd_exit_150", re.compile(r"(?i)\bexit code 150\b")),
    ("systemd_failed_msg", re.compile(r"(?i)Systemd:\s*Service failed to start")),
    ("systemd_job_failed", re.compile(r"(?i)Job for [^\s]+\.service failed")),
)

_HARDWARE_PATTERNS = (
    ("required_hardware", re.compile(r"(?i)\bRequired hardware not detected\b")),
    ("xdna_device", re.compile(r"(?i)XDNA 2 device node|device node under //dev/accel|/dev/accel/accel\d+")),
    (
        "hardware_requirement",
        re.compile(r"(?i)(?:requires? (?:an? )?(?:GPU|NPU|XDNA)|hardware (?:acceleration|passthrough) (?:is )?required)"),
    ),
    (
        "no_usable_gpu",
        re.compile(r"(?i)no graphics card that [^\n]+ can use was found|needs an NVIDIA or AMD graphics card"),
    ),
)

_NOT_FOUND_PATTERNS = (
    ("http_404", re.compile(r"(?i)\bHTTP(?:/[0-9.]+|\s+Error)?\s*404\b")),
    ("requested_url_404", re.compile(r"(?i)requested URL returned error:\s*404\b")),
    ("status_404", re.compile(r"(?i)\bstatus(?:\s+code)?[\s:=]+404\b")),
    ("error_404_not_found", re.compile(r"(?i)\bERROR\s+404:\s*Not Found\b")),
    ("not_found_404", re.compile(r"(?i)\b404\s*[: -]?\s*Not Found\b")),
    ("curl_22_404", re.compile(r"(?i)curl:\s*\(22\).{0,120}\b404\b")),
    ("failed_download_404", re.compile(r"(?i)failed to (?:download|fetch).{0,120}\b404\b")),
    ("http_error_404", re.compile(r"(?i)\bHTTPError\b.{0,60}\b404\b")),
)

_APT_PATTERNS = (
    ("apt_no_package", re.compile(r"(?i)Unable to locate package\b")),
    ("apt_no_candidate", re.compile(r"(?i)has no installation candidate\b")),
    ("apt_no_release", re.compile(r"(?i)does not have a Release file\b")),
    ("apt_failed_fetch", re.compile(r"(?i)E:\s*Failed to fetch\b")),
    ("apt_unmet_deps", re.compile(r"(?i)(?:unmet dependencies|you have held broken packages)")),
    ("dpkg_error", re.compile(r"(?i)Sub-process /usr/bin/dpkg returned an error code")),
    ("apt_exit_100", re.compile(r"(?i)APT:\s*Package manager error")),
)

_BUILD_PATTERNS = (
    ("npm_error", re.compile(r"(?i)(?:\bnpm error\b|npm/pnpm/yarn:\s*install or build step failed)")),
    ("node_heap_oom", re.compile(r"(?i)(?:FATAL ERROR:\s*Reached heap limit|JavaScript heap out of memory|NODE_OPTIONS=.*max-old-space-size)")),
    ("pnpm_error", re.compile(r"\bERR_PNPM\w*")),
    ("cargo_error", re.compile(r"(?i)(?:\bcargo build\b|error\[E\d+\])")),
    ("go_error", re.compile(r"(?m)(?:^\s*go:\s+\S)|(?:\bgo build\b)")),
    ("pip_error", re.compile(r"(?i)(?:\buv pip\b|\bpip\b[^\n]*\berror\b)")),
    ("composer_error", re.compile(r"(?i)\bcomposer\b[^\n]*\bfailed\b")),
    ("make_error", re.compile(r"(?m)^make:\s+\*\*\*")),
)

_STDIN_PATTERNS = (
    ("would_you_like", re.compile(r"(?i)would you like\b")),
    ("yes_no_prompt", re.compile(r"(?i)(?:<|\[)y(?:es)?\s*/\s*n(?:o)?(?:>|\])")),
    ("press_enter", re.compile(r"(?i)press (?:enter|any key)")),
    ("enter_prompt", re.compile(r"(?im)^\s*(?:enter|input)\b[^\n]{0,80}:\s*$")),
    ("select_prompt", re.compile(r"(?im)^\s*select\b[^\n]{0,80}:\s*$")),
    ("read_builtin", re.compile(r"(?i)\bread\s+-(?:r|p|t|n|s|a|e|u)\b")),
    ("eof_error", re.compile(r"(?i)(?:\bEOFError\b|EOF when reading a line|unexpected EOF)")),
    ("not_a_tty", re.compile(r"(?i)(?:(?:stdin: )?(?:is )?not a tty|no (?:controlling )?tty|not a terminal)")),
    ("tty_path", re.compile(r"/dev/tty")),
    ("whiptail", re.compile(r"(?i)(?:\bwhiptail\b|\bdialog:\s)")),
    ("termios", re.compile(r"(?i)\btermios\b|\btcgetattr\b|\btcsetattr\b")),
    (
        "cannot_ask",
        re.compile(
            r"(?i)(?:cannot ask the user|cannot prompt|no terminal to confirm"
            r"|non-interactive(?: mode)?.*(?:required|needs) input)"
        ),
    ),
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


def _strip_header_info_404s(text: str) -> str:
    """Remove preamble and standalone header_info /headers/ banner 404 noise."""
    has_failing_stanza = bool(_FAILING_BLOCK_RE.search(text))
    banner_match = _BUILD_BANNER_RE.search(text)
    banner_offset = banner_match.start() if banner_match else None

    lines = text.splitlines(keepends=True)
    cleaned: list[str] = []
    offset = 0
    for idx, line in enumerate(lines):
        stripped = line.rstrip("\r\n")
        in_preamble = banner_offset is not None and offset < banner_offset
        offset += len(line)

        if _CURL_404_LINE_RE.match(stripped):
            if in_preamble:
                continue
            prev_window = "\n".join(l.rstrip("\r\n") for l in lines[max(0, idx - 5) : idx])
            next_window = "\n".join(l.rstrip("\r\n") for l in lines[idx + 1 : min(len(lines), idx + 6)])
            is_banner_404 = bool(
                _FORK_NOTICE_LINE_RE.search(prev_window)
                or any(_ASCII_BANNER_LINE_RE.match(l) for l in next_window.splitlines())
            )
            if is_banner_404:
                continue

        if not has_failing_stanza and _HEADERS_404_LINE_RE.search(stripped):
            continue

        cleaned.append(line)
    return "".join(cleaned)


def _clean_ansi(text: str) -> str:
    """Strip ANSI escape sequences and normalize CRLF/CR line breaks."""
    cleaned = _ANSI_RE.sub("", text)
    cleaned = cleaned.replace("\r\n", "\n").replace("\r", "\n")
    return cleaned


def _extract_failure_window(log_text: str) -> tuple[str, str]:
    """Return ``(failure_window, diagnostics_footer)`` from raw log text."""
    if not log_text:
        return "", ""

    normalized = _clean_ansi(log_text)
    diag_match = _DIAG_FOOTER_RE.search(normalized)
    if diag_match:
        pre_diag = normalized[: diag_match.start()]
        diag_footer = normalized[diag_match.start() :]
    else:
        pre_diag = normalized
        diag_footer = ""

    menu_match = _RECOVERY_MENU_RE.search(pre_diag)
    if menu_match:
        pre_diag = pre_diag[: menu_match.start()]

    pre_diag = _strip_header_info_404s(pre_diag)

    parts: list[str] = []
    for block in _FAILING_BLOCK_RE.findall(pre_diag):
        stripped_block = block.strip()
        if stripped_block:
            parts.append(stripped_block)

    in_lines = _IN_LINE_RE.findall(pre_diag)
    if in_lines:
        parts.append("\n".join(in_lines))

    error_lines = _ERROR_LINE_RE.findall(pre_diag)
    if error_lines:
        parts.append("\n".join(error_lines))

    tail = pre_diag[-4000:]
    if tail:
        parts.append(tail)

    return "\n".join(parts), diag_footer


def analyze_failure(
    log_text: str = "",
    exit_code: int = 0,
    timed_out: bool = False,
    probe_failed: bool = False,
    install_rc: int | None = None,
    update_rc: int | None = None,
) -> Classification:
    """Return a :class:`Classification` for one harness run."""

    if timed_out or exit_code in (124, 137):
        return Classification(FAIL_TIMEOUT, "timeout budget exceeded", "timeout")

    window, diag_footer = _extract_failure_window(log_text or "")

    if probe_failed:
        found_hw = _first_match(window, _HARDWARE_PATTERNS) or _first_match(diag_footer, _HARDWARE_PATTERNS)
        if found_hw:
            return Classification(
                FAIL_HARDWARE,
                "required hardware is unavailable on the test shard",
                found_hw[0],
            )
        return Classification(FAIL_PROBE, "service or port probe failed", "probe")
    if exit_code == 0 and (install_rc in (None, 0)) and (update_rc in (None, 0)):
        return Classification(PASS, "all phases succeeded")

    found_rate = _first_match(window, _RATE_LIMIT_PATTERNS)
    if found_rate:
        return Classification(FAIL_RATE_LIMIT, "upstream rate limit (429/403)", found_rate[0])

    found_5xx = _first_match(window, _TRANSIENT_5XX_PATTERNS)
    if found_5xx:
        return Classification(FAIL_TRANSIENT_5XX, "upstream transient 502/503/504 error", found_5xx[0])

    if exit_code == 150 or install_rc == 150 or _first_match(window, _SYSTEMD_PATTERNS):
        found_systemd = _first_match(window, _SYSTEMD_PATTERNS)
        return Classification(
            FAIL_SYSTEMD,
            "systemd service failed to start",
            found_systemd[0] if found_systemd else "exit_code_150",
        )

    found_hardware = _first_match(window, _HARDWARE_PATTERNS)
    if found_hardware:
        return Classification(
            FAIL_HARDWARE,
            "required hardware is unavailable on the test shard",
            found_hardware[0],
        )

    found_404 = _first_match(window, _NOT_FOUND_PATTERNS)
    if found_404:
        return Classification(FAIL_404, "upstream URL/asset returned 404", found_404[0])

    found_apt = _first_match(window, _APT_PATTERNS)
    if found_apt:
        return Classification(FAIL_APT, "APT/dpkg package manager error", found_apt[0])

    found_build = _first_match(window, _BUILD_PATTERNS)
    if found_build:
        return Classification(FAIL_BUILD, "application build/package manager error", found_build[0])

    found_stdin = _first_match(window, _STDIN_PATTERNS)
    if found_stdin:
        return Classification(FAIL_STDIN, "interactive prompt/stdin required", found_stdin[0])

    if install_rc == 0 and update_rc is not None and update_rc != 0:
        return Classification(FAIL_UPDATE, f"update_script failed with exit code {update_rc}", "update_rc")

    # Only fall back to diagnostics footer if no earlier failure signature existed.
    if diag_footer:
        found_diag_hw = _first_match(diag_footer, _HARDWARE_PATTERNS)
        if found_diag_hw:
            return Classification(
                FAIL_HARDWARE,
                "required hardware is unavailable on the test shard",
                found_diag_hw[0],
            )
        found_diag_systemd = _first_match(diag_footer, _SYSTEMD_PATTERNS)
        if found_diag_systemd:
            return Classification(FAIL_SYSTEMD, "systemd service failed to start", found_diag_systemd[0])

    return Classification(FAIL_OTHER, f"non-zero exit code {exit_code} without a known signature")


def classify_failure(
    log_text: str = "",
    exit_code: int = 0,
    timed_out: bool = False,
    probe_failed: bool = False,
    install_rc: int | None = None,
    update_rc: int | None = None,
) -> str:
    """Return one of :data:`CATEGORIES` for the given run evidence."""

    return analyze_failure(
        log_text,
        exit_code=exit_code,
        timed_out=timed_out,
        probe_failed=probe_failed,
        install_rc=install_rc,
        update_rc=update_rc,
    ).category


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


def extract_failure_excerpt(log_text: str, limit: int = 4000) -> str:
    """Return a bounded excerpt focused on real failure lines, not diagnostics."""
    if not log_text or limit <= 0:
        return ""
    normalized = _clean_ansi(log_text)
    diag_match = _DIAG_FOOTER_RE.search(normalized)
    pre_diag = normalized[: diag_match.start()] if diag_match else normalized
    menu_match = _RECOVERY_MENU_RE.search(pre_diag)
    if menu_match:
        pre_diag = pre_diag[: menu_match.start()]
    pre_diag = _strip_header_info_404s(pre_diag)

    collected: list[str] = []
    for block in _FAILING_BLOCK_RE.findall(pre_diag):
        if block.strip():
            collected.append(block.strip())
    collected.extend(_IN_LINE_RE.findall(pre_diag))
    collected.extend(_ERROR_LINE_RE.findall(pre_diag))
    head = "\n".join(dict.fromkeys(line for line in collected if line.strip()))
    if not head:
        return pre_diag[-limit:]
    if len(head) >= limit:
        return head[:limit]
    remain = limit - len(head) - 6
    tail = pre_diag[-remain:] if remain > 0 else ""
    return f"{head}\n---\n{tail}" if tail else head


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log_file_pos", nargs="?", help="Optional log file path")
    parser.add_argument("--log", dest="log_file", help="Run log file path")
    parser.add_argument("--exit-code", type=int, default=0)
    parser.add_argument("--install-rc", type=int, default=None)
    parser.add_argument("--update-rc", type=int, default=None)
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
        install_rc=args.install_rc,
        update_rc=args.update_rc,
    )
    if args.json:
        payload = asdict(result)
        print(json.dumps(payload, sort_keys=True))
    else:
        print(result.category)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

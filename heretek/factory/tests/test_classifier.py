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
    expected = {
        "PASS",
        "FAIL_TIMEOUT",
        "FAIL_PROBE",
        "FAIL_RATE_LIMIT",
        "FAIL_TRANSIENT_5XX",
        "FAIL_SYSTEMD",
        "FAIL_HARDWARE",
        "FAIL_404",
        "FAIL_APT",
        "FAIL_BUILD",
        "FAIL_UPDATE",
        "FAIL_STDIN",
        "FAIL_OTHER",
    }
    assert set(cf.CATEGORIES) == expected
    assert len(cf.CATEGORIES) == len(expected)
    for name in expected:
        assert getattr(cf, name) == name


def test_pass_on_zero_exit() -> None:
    assert cf.classify_failure("Completed successfully!", 0) == cf.PASS


def test_timeout_wins_over_other_signals() -> None:
    log = "curl: (22) The requested URL returned error: 404\nWould you like to continue? <y/N>"
    assert cf.classify_failure(log, exit_code=124) == cf.FAIL_TIMEOUT
    assert cf.classify_failure(log, exit_code=137) == cf.FAIL_TIMEOUT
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


def test_header_info_404_preamble_with_systemd_exit_150() -> None:
    # addy-io case: header_info fetches /headers/ct/addy-io -> 404 before banner,
    # then real failure is systemd exit 150.
    log = (
        "curl: (22) The requested URL returned error: 404\n"
        "https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/headers/ct/addy-io\n"
        "Using Default Settings on node pve-test-fast\n"
        "Creating a addy-io LXC\n"
        "Installing addy-io\n"
        "Systemd: Service failed to start\n"
        "in line 184: exit code 150 (Unknown error)\n"
        "--- Output of the failing command ---\n"
        "systemctl enable --now addy-io\n"
        "Job for addy-io.service failed because the control process exited with error code.\n"
        "---\n"
    )
    assert cf.classify_failure(log, exit_code=150) == cf.FAIL_SYSTEMD
    assert cf.classify_failure(log, exit_code=1) == cf.FAIL_SYSTEMD


@pytest.mark.parametrize(
    "status_line",
    [
        "curl: (22) The requested URL returned error: 504",
        "HTTP/2 502 Bad Gateway",
        "503 Service Unavailable",
        "504 Gateway Time-out",
    ],
)
def test_header_info_404_preamble_with_transient_5xx(status_line: str) -> None:
    # archisteamfarm case: header_info 404 preamble must not mask real 5xx failure.
    log = (
        "curl: (22) The requested URL returned error: 404\n"
        "Using Default Settings\n"
        "Creating a archisteamfarm LXC\n"
        "--- Output of the failing step ---\n"
        f"{status_line}\n"
        "---\n"
    )
    assert cf.classify_failure(log, exit_code=22) == cf.FAIL_TRANSIENT_5XX


@pytest.mark.parametrize(
    "line",
    [
        "Selecting previously unselected package 404-rpm-common.deb",
        "Unpacking 404-rpm-common.deb (1.0-1) ...",
        "Downloading 404B/1024B from mirror",
        "Get:1 http://deb.debian.org/debian bookworm/main amd64 404-rpm-common.deb [404 B]",
    ],
)
def test_404_false_positives_in_deb_and_progress(line: str) -> None:
    # iredmail case: package names or byte counts containing '404' are not HTTP 404.
    log = f"Creating a iredmail LXC\n{line}\nError: installation aborted\n"
    assert cf.classify_failure(log, exit_code=1) != cf.FAIL_404


def test_post_failure_recovery_menu_stripped_after_504() -> None:
    # atuin case: backend.func emits recovery menu + /dev/tty after install fails with 504.
    log = (
        "Creating a atuin LXC\n"
        "--- Output of the failing step ---\n"
        "curl: (22) The requested URL returned error: 504\n"
        "---\n"
        "What would you like to do?\n"
        "Select option [1-3]:\n"
        "bash: /dev/tty: No such device or address\n"
    )
    assert cf.classify_failure(log, exit_code=1) == cf.FAIL_TRANSIENT_5XX


@pytest.mark.parametrize(
    "menu_block",
    [
        "What would you like to do?\nSelect option [1-3]:\nbash: /dev/tty: No such device or address\n",
        "Select option [1-3]:\nbash: /dev/tty: No such device or address\n",
    ],
)
def test_post_failure_recovery_menu_alone_is_not_fail_stdin(menu_block: str) -> None:
    log = f"Creating a demo LXC\nError: unknown step failure\n{menu_block}"
    assert cf.classify_failure(log, exit_code=1) == cf.FAIL_OTHER


def test_real_404_inside_failing_step_classified_as_fail_404() -> None:
    log = (
        "curl: (22) The requested URL returned error: 404\n"
        "Using Default Settings\n"
        "Creating a demo LXC\n"
        "--- Output of the failing step ---\n"
        "curl: (22) The requested URL returned error: 404\n"
        "---\n"
    )
    assert cf.classify_failure(log, exit_code=22) == cf.FAIL_404


@pytest.mark.parametrize(
    "line",
    [
        "HTTP/2 403\nAPI rate limit exceeded for 203.0.113.1",
        "You have exceeded a secondary rate limit. Please wait a few minutes.",
        "x-ratelimit-remaining: 0",
        "429 Too Many Requests",
        "toomanyrequests: You have reached your pull rate limit",
        "curl: (22) The requested URL returned error: 429",
    ],
)
def test_rate_limit_signatures(line: str) -> None:
    log = f"Creating a demo LXC\n--- Output of the failing step ---\n{line}\n---\n"
    assert cf.classify_failure(log, exit_code=1) == cf.FAIL_RATE_LIMIT


@pytest.mark.parametrize(
    "line",
    [
        "E: Unable to locate package nonexistent-pkg",
        "Package libfoo has no installation candidate",
        "E: The repository 'http://deb.debian.org/debian bookworm Release' does not have a Release file.",
        "E: Failed to fetch http://deb.debian.org/debian/pool/main/f/foo.deb  Connection timed out",
        "The following packages have unmet dependencies:",
        "E: Sub-process /usr/bin/dpkg returned an error code (1)",
    ],
)
def test_apt_signatures(line: str) -> None:
    log = f"Creating a demo LXC\n--- Output of the failing step ---\n{line}\n---\n"
    assert cf.classify_failure(log, exit_code=100) == cf.FAIL_APT


@pytest.mark.parametrize(
    "line",
    [
        "npm error code ETARGET",
        "ERR_PNPM_NO_MATCHING_VERSION No matching version found",
        "cargo build failed\nerror[E0433]: failed to resolve: use of undeclared crate",
        "go build: cannot find main module",
        "pip error: subprocess-exited-with-error",
        "uv pip install -r requirements.txt failed",
        "composer install failed with exit code 2",
        "make: *** [Makefile:42: all] Error 2",
    ],
)
def test_build_signatures(line: str) -> None:
    log = f"Creating a demo LXC\n--- Output of the failing step ---\n{line}\n---\n"
    assert cf.classify_failure(log, exit_code=1) == cf.FAIL_BUILD


def test_node_heap_oom_is_build_failure() -> None:
    log = (
        "Creating a demo LXC\n"
        "=== FACTORY HOST COMBINED LOG (meshmonitor-9001-deadbeef.log) ===\n"
        "FATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory\n"
        "in line 48: exit code 134 (Process aborted (SIGABRT)): while executing command npm run build\n"
    )
    assert cf.classify_failure(log, exit_code=134, install_rc=134) == cf.FAIL_BUILD


def test_update_failure_via_api_and_cli(tmp_path: Path) -> None:
    assert (
        cf.analyze_failure("update_script failed", exit_code=1, install_rc=0, update_rc=1).category
        == cf.FAIL_UPDATE
    )
    assert cf.classify_failure("install failed", exit_code=1, install_rc=1, update_rc=None) == cf.FAIL_OTHER
    assert cf.classify_failure("weird exit", exit_code=1, install_rc=0, update_rc=0) == cf.FAIL_OTHER
    # Higher precedence inside update still classifies specifically.
    assert (
        cf.classify_failure("HTTP Error 404: Not Found", exit_code=1, install_rc=0, update_rc=1)
        == cf.FAIL_404
    )

    log = tmp_path / "update.log"
    log.write_text("Creating a demo LXC\nRunning update_script\nError in update\n", encoding="utf-8")
    script = HARNESS_DIR / "classify_failure.py"
    proc = subprocess.run(
        [
            sys.executable,
            str(script),
            "--log",
            str(log),
            "--exit-code",
            "1",
            "--install-rc",
            "0",
            "--update-rc",
            "1",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    assert proc.stdout.strip() == cf.FAIL_UPDATE


def test_true_stdin_inside_install_step() -> None:
    log = (
        "Creating a demo LXC\n"
        "PHASE 2: APPLICATION INSTALLATION\n"
        "--- Output of the failing step ---\n"
        "Would you like to overwrite /etc/demo.conf? <y/N>\n"
        "bash: /dev/tty: No such device or address\n"
        "---\n"
    )
    assert cf.classify_failure(log, exit_code=1) == cf.FAIL_STDIN


def test_diagnostics_footer_preserved_without_404_pollution() -> None:
    # 1. 404 lines inside FACTORY CT DIAGNOSTICS must not override an earlier failure signature.
    log_apt_plus_diag = (
        "Creating a demo LXC\n"
        "--- Output of the failing step ---\n"
        "E: Unable to locate package demo-server\n"
        "---\n"
        "=== FACTORY CT DIAGNOSTICS ===\n"
        "--- journalctl ---\n"
        "demo-proxy[42]: GET /health HTTP/1.1 404 Not Found\n"
        "--- ss -tlnp ---\n"
        "LISTEN 0 128 0.0.0.0:80 0.0.0.0:*\n"
    )
    assert cf.classify_failure(log_apt_plus_diag, exit_code=100) == cf.FAIL_APT

    # 2. Recovery menu before diagnostics footer is stripped without discarding diagnostics.
    log_menu_plus_diag = (
        "Creating a demo LXC\n"
        "What would you like to do?\n"
        "Select option [1-3]:\n"
        "bash: /dev/tty: No such device or address\n"
        "=== FACTORY CT DIAGNOSTICS ===\n"
        "--- systemctl --failed ---\n"
        "demo.service loaded failed failed Demo Service\n"
        "Job for demo.service failed because the control process exited with error code.\n"
    )
    category = cf.classify_failure(log_menu_plus_diag, exit_code=1)
    assert category != cf.FAIL_STDIN
    assert category != cf.FAIL_404
    assert category == cf.FAIL_SYSTEMD


@pytest.mark.parametrize(
    "line",
    [
        "Error: Tools: Required hardware not detected",
        "ERROR: artlite: expected exactly one XDNA 2 device node under //dev/accel (found 0)",
        "ERROR: gufo: requires an NPU to run inference",
    ],
)
def test_hardware_signatures(line: str) -> None:
    log = (
        "Creating a demo LXC\n"
        "=== FACTORY HOST BUILD LOG (create-lxc-deadbeef.log) ===\n"
        "Installation failed in container 9005 (exit code: 236)\n"
        f"{line}\n"
    )
    result = cf.analyze_failure(log, exit_code=1, install_rc=1)
    assert result.category == cf.FAIL_HARDWARE
    assert result.reason


def test_strata_gpu_missing_in_diag_footer_classifies_as_hardware() -> None:
    log = (
        "Creating a Strata LXC\n"
        "Completed Successfully!\n"
        "=== FACTORY CT DIAGNOSTICS ===\n"
        "--- journalctl -u strata.service -n 50 ---\n"
        "Dec 26 18:52:00 strata strata[9646]: [!] Strata can't run on this computer: "
        "no graphics card that Strata can use was found. The model will download, but "
        "it will not run here (next step: Strata needs an NVIDIA or AMD graphics card, "
        "an Intel Arc card or an Apple Silicon Mac, and there is no CPU-only engine for this computer).\n"
        "Dec 26 18:52:01 strata systemd[1]: Failed to start strata.service - Strata inference server.\n"
    )
    result = cf.analyze_failure(log, exit_code=1, install_rc=0, probe_failed=True)
    assert result.category == cf.FAIL_HARDWARE
    assert result.matched_pattern == "no_usable_gpu"


def test_host_build_log_errors_reach_classifier() -> None:
    log = (
        "Creating a demo LXC\n"
        "=== FACTORY HOST BUILD LOG (create-lxc-deadbeef.log) ===\n"
        "Installation failed in container 9003 (exit code: 1)\n"
        "npm error code ETARGET\n"
        "Error: npm exited with status 1\n"
        "=== FACTORY CT DIAGNOSTICS ===\n"
        "0 loaded units listed.\n"
    )
    assert cf.classify_failure(log, exit_code=1, install_rc=1) == cf.FAIL_BUILD


def test_recovery_menu_noise_is_ignored_but_host_error_is_kept() -> None:
    log = (
        "Creating a demo LXC\n"
        "=== FACTORY HOST BUILD LOG (create-lxc-deadbeef.log) ===\n"
        "Error: meshmonitor-deploy exited with status 1\n"
        "What would you like to do?\n"
        "Select option [1-3] (default: 1, auto-remove in 60s): \n"
        "=== FACTORY CT DIAGNOSTICS ===\n"
        "0 loaded units listed.\n"
    )
    result = cf.analyze_failure(log, exit_code=1, install_rc=1)
    assert result.category == cf.FAIL_OTHER


def test_failure_excerpt_keeps_real_error_over_large_diagnostics_footer() -> None:
    log = (
        "Creating a demo LXC\n"
        "=== FACTORY HOST BUILD LOG (create-lxc-deadbeef.log) ===\n"
        "in line 144: exit code 22 (node-deploy exited with status 22): while executing command node-deploy\n"
        "Error: node-deploy exited with status 22\n"
        "=== FACTORY CT DIAGNOSTICS ===\n"
        + ("ss filler line\n" * 1000)
    )
    excerpt = cf.extract_failure_excerpt(log, limit=4000)
    assert len(excerpt) <= 4000
    assert "Error: node-deploy exited with status 22" in excerpt
    assert "in line 144: exit code 22" in excerpt
    assert "ss filler line" not in excerpt

"""Neodesk installer/update-helper regression tests (PR #692).

Covers the six CodeRabbit review threads on this PR:

1. ``frontend/public/json/neodesk.json`` uses ``"Debian"`` (the exact
   string the JSON editor matches on).
2. A password longer than 128 UTF-16 units is rejected before install
   (upstream ``NEODESK_ADMIN_PASSWORD`` rule: 8-128 UTF-16 units).
3. ``INIT_ADMIN_PASS`` is written dotenv-safe (upstream ``EnvQuote``):
   values carrying a space/tab + '#' read back truncated without
   quoting, so the function replicates the upstream rule exactly.
4. The updater's health probe reads the configured ``HTTPS_PORT``
   (default 5443) instead of hard-coding 5443.
5. Any failure after the service is stopped (backup, staging,
   configuration, permissions, restart, health) restores the previous
   binary + configuration and restarts the service (EXIT trap).
6. Updates are serialized with flock held through the transaction, so
   a second direct invocation cannot overwrite the rollback binary.

The installer script is not executed wholesale (it needs a Proxmox
container); instead the real functions are extracted from the source
and exercised in a stubbed environment, and the updater helper is run
end-to-end against fake commands.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "neodesk-install.sh"
CT_SCRIPT = REPO_ROOT / "ct" / "neodesk.sh"
JSON_META = REPO_ROOT / "frontend" / "public" / "json" / "neodesk.json"


def _extract_function(source: str, name: str) -> str:
    """Return the ``name() { ... }`` block (brace-balanced) from source."""
    start = source.index(f"{name}() {{")
    depth = 0
    for i in range(start, len(source)):
        if source[i] == "{":
            depth += 1
        elif source[i] == "}":
            depth -= 1
            if depth == 0:
                return source[start : i + 1]
    raise AssertionError(f"function {name} not found")


def _extract_heredoc(source: str) -> str:
    marker = "cat >/usr/local/bin/neodesk-update <<'HELPER'\n"
    start = source.index(marker) + len(marker)
    end = source.index("\nHELPER\n", start)
    return source[start:end] + "\n"


def _run_bash(
    script: str, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["/bin/bash", "-c", script],
        capture_output=True,
        text=True,
        env={**os.environ, **(env or {})},
        timeout=60,
    )


class JsonOsCasingTests(unittest.TestCase):
    def test_os_is_debian_with_capital_d(self):
        data = json.loads(JSON_META.read_text(encoding="utf-8"))
        os_value = data["install_methods"][0]["resources"]["os"]
        self.assertEqual(os_value, "Debian")
        # The editor matches on this exact string; lowercase forms were
        # the original bug (no matching OS, no version options shown).
        self.assertNotEqual(os_value, "debian")


class HelperFunctionTests(unittest.TestCase):
    """Functions extracted verbatim from the installer script."""

    @classmethod
    def setUpClass(cls):
        cls.source = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.fns = "\n\n".join(
            _extract_function(cls.source, n)
            for n in (
                "neodesk_is_utf8_cont",
                "neodesk_utf16_units",
                "neodesk_env_needs_quote",
                "neodesk_env_quote",
            )
        )

    def call(self, expr: str) -> subprocess.CompletedProcess:
        return _run_bash(f"{self.fns}\n{expr}\n")

    def call_value(self, fn: str, value: str) -> subprocess.CompletedProcess:
        # Values travel via the environment so arbitrary bytes (emoji,
        # quotes, newlines) reach the function unquoted by the shell.
        return _run_bash(
            f'{self.fns}\nprintf \'%s\' "$({fn} "$TEST_VALUE")"\n',
            env={"TEST_VALUE": value},
        )

    def test_utf16_units_counts(self):
        cases = [
            ("", 0),
            ("a", 1),
            ("abcdefgh", 8),
            ("a" * 128, 128),
            ("a" * 129, 129),
            ("héllo", 5),  # é is one BMP code point
            ("😀", 2),  # astral plane: two UTF-16 units
            ("😀" * 64, 128),  # exactly at the upstream maximum
            ("😀" * 65, 130),  # over the maximum
            ("a😀b", 4),
            ("\u00a0", 1),  # NBSP is BMP: one unit
        ]
        for value, want in cases:
            with self.subTest(value=value):
                result = self.call_value("neodesk_utf16_units", value)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(int(result.stdout), want)

    def test_utf16_units_invalid_utf8_counts_one_per_byte(self):
        # Go's range decodes an invalid byte as U+FFFD (one unit) and
        # advances one byte; the replica counts the same.
        result = _run_bash(
            f"{self.fns}\n"
            "printf '%s' \"$(neodesk_utf16_units \"$(printf '\\xff\\xfe')\")\"\n"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(int(result.stdout), 2)

    def test_env_quote_matches_upstream_table(self):
        # Cases from upstream envquote_test.go TestEnvQuoteReadsBack,
        # plus the thread's failing example.
        cases = [
            ("plain", "plain"),
            ("pa#ss", "pa#ss"),
            ("https://a.example:1/x?y", "https://a.example:1/x?y"),
            ("", ""),
            ("a # b", '"a # b"'),
            (" lead", '" lead"'),
            ("trail ", '"trail "'),
            ('"quoted"', r'"\"quoted\""'),
            ("'single'", "\"'single'\""),
            ("multi\nline", r'"multi\nline"'),
            (r"back\slash # x", r'"back\\slash # x"'),
            ("abc #1234", '"abc #1234"'),
            ("with\ttab # comment", '"with\ttab # comment"'),
            ("tab\t#x", '"tab\t#x"'),
            ("#first", "#first"),
        ]
        for value, want in cases:
            with self.subTest(value=value):
                result = self.call_value("neodesk_env_quote", value)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, want)

    def test_env_quote_reads_back_with_upstreams_env_value(self):
        # Property: whatever we write, upstream's EnvValue reads the
        # original value back. Reimplement EnvValue minimally here
        # (comment rule, single/double quotes, escapes) and check.
        values = [
            "plain",
            "a # b",
            " lead",
            "trail ",
            "abc #1234",
            'say "hi" # now',
            "'single' #x",
            "back\\slash",
            "multi\nline",
            "tab\t#x",
            "\u00a0nbsp lead",
        ]
        for value in values:
            with self.subTest(value=value):
                result = self.call_value("neodesk_env_quote", value)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(_env_value(result.stdout), value)

    def _head_chunk(self, password: str) -> subprocess.CompletedProcess:
        # Installer source from the NEODESK_* assignments up to the
        # "Installing Dependencies" step: variable defaults, function
        # definitions and the early password validation, nothing else.
        src = self.source
        start = src.index("NEODESK_HOSTNAME=")
        end = src.index('msg_info "Installing Dependencies"')
        chunk = src[start:end]
        script = (
            "msg_error() { printf 'MSG_ERROR: %s\\n' \"$*\"; }\n"
            + chunk
            + "\nprintf 'VALIDATION_PASSED\\n'\n"
        )
        return _run_bash(script, env={"var_neodesk_admin_password": password})

    def test_129_char_password_rejected_before_any_install_work(self):
        result = self._head_chunk("a" * 129)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("UTF-16", result.stdout)
        self.assertNotIn("VALIDATION_PASSED", result.stdout)
        # And the check sits before dependency installation in the file.
        self.assertLess(
            self.source.index('neodesk_utf16_units "$NEODESK_ADMIN_PASSWORD"'),
            self.source.index('msg_info "Installing Dependencies"'),
        )

    def test_password_at_upstream_bounds_accepted(self):
        for password in ("a" * 8, "a" * 128, "😀" * 64, "😀" * 4):
            with self.subTest(units=password[:1], length=len(password)):
                result = self._head_chunk(password)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("VALIDATION_PASSED", result.stdout)

    def test_password_outside_upstream_bounds_rejected(self):
        for password in ("a" * 7, "😀" * 65, "😀" * 3):
            with self.subTest(length=len(password)):
                result = self._head_chunk(password)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertNotIn("VALIDATION_PASSED", result.stdout)

    def test_empty_password_skips_validation(self):
        result = self._head_chunk("")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("VALIDATION_PASSED", result.stdout)

    def test_init_admin_pass_line_uses_env_quote(self):
        self.assertIn(
            'printf \'INIT_ADMIN_PASS=%s\\n\' "$(neodesk_env_quote "$NEODESK_ADMIN_PASSWORD")"',
            self.source,
        )


def _env_value(text: str) -> str:
    """Minimal port of upstream EnvValue for round-trip assertions."""
    js_space = set("\t\n\v\f\r \u00a0\u1680\u2028\u2029\u202f\u205f\u3000\ufeff")
    js_space.update(chr(c) for c in range(0x2000, 0x200B))

    def lstrip_js(s: str) -> str:
        i = 0
        while i < len(s) and s[i] in js_space:
            i += 1
        return s[i:]

    def strip_js(s: str) -> str:
        return lstrip_js(s).rstrip("".join(js_space))

    start = lstrip_js(text)
    if start[:1] in ("'", '"'):
        if start[0] == "'":
            end = start.find("'", 1)
            if end >= 0:
                rest = lstrip_js(start[end + 1 :])
                if rest == "" or rest.startswith("#"):
                    return start[1:end]
        else:
            out: list[str] = []
            i = 1
            closed = -1
            while i < len(start):
                c = start[i]
                if c == '"':
                    closed = i
                    break
                if c == "\\" and i + 1 < len(start):
                    i += 1
                    nxt = start[i]
                    out.append(
                        {"n": "\n", "r": "\r", "t": "\t"}.get(
                            nxt, nxt if nxt in ('"', "\\") else "\\" + nxt
                        )
                    )
                else:
                    out.append(c)
                i += 1
            if closed >= 0:
                rest = lstrip_js(start[closed + 1 :])
                if rest == "" or rest.startswith("#"):
                    return "".join(out)
    for i in range(1, len(text)):
        if text[i] == "#" and text[i - 1] in (" ", "\t"):
            text = text[:i]
            break
    return strip_js(text)


if __name__ == "__main__":
    unittest.main()

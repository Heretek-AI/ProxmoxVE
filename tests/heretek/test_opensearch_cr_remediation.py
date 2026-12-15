"""Regression tests for OpenSearch CodeRabbit remediation on PR #804.

Covers:
- EWLK8: the packaged .deb leaves OPENSEARCH_JAVA_HOME commented out in
  /etc/default/opensearch and the launcher falls back to the bundled
  JDK, so the update must accept an unset/commented value and only
  validate an explicitly assigned non-empty directory.
- EWLLF: http.port parsing must accept YAML-quoted numbers
  (http.port: "19200" / '19200') in both ct and install scripts.
- EWLLL: the ct readiness probe must target the effective bind host
  (http.host, else network.host, else loopback) instead of hardcoded
  127.0.0.1, with loopback as the default fallback.
"""

from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "opensearch.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "opensearch-install.sh"


def _ct_port_bind_block() -> str:
    text = CT_SCRIPT.read_text(encoding="utf-8")
    start = text.index('local OPENSEARCH_PORT="9200"')
    end = text.index('msg_info "Restarting OpenSearch Service"', start)
    return text[start:end]


def _ct_java_block() -> str:
    text = CT_SCRIPT.read_text(encoding="utf-8")
    start = text.index("if [[ -f /etc/default/opensearch ]]")
    end = text.index("# Readiness must target", start)
    return text[start:end]


def _run_block(block: str, *, config_text: str | None) -> tuple[str, str, str, int]:
    """Run the extracted ct parser block inside a function."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        conf = root / "opensearch.yml"
        if config_text is None:
            conf_path = root / "missing.yml"
        else:
            conf.write_text(config_text, encoding="utf-8")
            conf_path = conf
        bindir = root / "bin"
        bindir.mkdir()
        hostname = bindir / "hostname"
        hostname.write_text(
            '#!/bin/sh\nif [ "$1" = "-I" ]; then echo "192.168.99.5 10.0.0.5"; fi\n',
            encoding="utf-8",
        )
        hostname.chmod(hostname.stat().st_mode | stat.S_IXUSR)
        harness = root / "harness.sh"
        harness.write_text(
            "#!/usr/bin/env bash\n"
            'msg_ok() { printf "OK %s\\n" "$*"; }\n'
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
            "parse_cfg() {\n"
            + block.replace("/etc/opensearch/opensearch.yml", str(conf_path))
            + 'printf "PORT=%s\\nHOST=%s\\nPROBE=%s\\n"'
            ' "$OPENSEARCH_PORT" "$OPENSEARCH_HOST" "$OPENSEARCH_PROBE_HOST"\n'
            "}\n"
            "parse_cfg\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
        result = subprocess.run(
            ["bash", str(harness)],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
            check=False,
        )
        values = {}
        for line in result.stdout.splitlines():
            if "=" in line and line.split("=", 1)[0] in ("PORT", "HOST", "PROBE"):
                key, val = line.split("=", 1)
                values[key] = val
        return (
            values.get("PORT", ""),
            values.get("HOST", ""),
            values.get("PROBE", ""),
            result.returncode,
        )


def _run_java_block(
    *, default_text: str | None, jdk_dir: Path | None
) -> subprocess.CompletedProcess:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        default_file = root / "opensearch-default"
        if default_text is not None:
            default_file.write_text(default_text, encoding="utf-8")
        block = _ct_java_block().replace("/etc/default/opensearch", str(default_file))
        harness = root / "harness.sh"
        harness.write_text(
            "#!/usr/bin/env bash\n"
            'msg_ok() { printf "OK %s\\n" "$*"; }\n'
            'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
            "check_java() {\n" + block + 'printf "RESULT ok\\n"\n'
            "}\n"
            "check_java\n",
            encoding="utf-8",
        )
        return subprocess.run(
            ["bash", str(harness)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )


class OpenSearchJavaHomeTests(unittest.TestCase):
    def test_commented_java_home_accepted_bundled_jdk(self):
        # Packaged default: assignment shipped commented out.
        result = _run_java_block(
            default_text="#OPENSEARCH_JAVA_HOME=/usr/share/opensearch/jdk\n",
            jdk_dir=None,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("bundled JDK", result.stdout + result.stderr)

    def test_missing_default_file_accepted(self):
        result = _run_java_block(default_text=None, jdk_dir=None)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("bundled JDK", result.stdout + result.stderr)

    def test_no_assignment_line_accepted(self):
        result = _run_java_block(
            default_text="# OpenSearch defaults\nFOO=bar\n", jdk_dir=None
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_explicit_valid_dir_accepted(self):
        with tempfile.TemporaryDirectory() as tmp:
            jdk = Path(tmp) / "jdk"
            jdk.mkdir()
            result = _run_java_block(
                default_text=f'OPENSEARCH_JAVA_HOME="{jdk}"\n', jdk_dir=jdk
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Confirmed explicit OPENSEARCH_JAVA_HOME", result.stdout)

    def test_explicit_empty_accepted_as_fallback(self):
        # OpenSearch 3.10.1 treats OPENSEARCH_JAVA_HOME="" like unset:
        # JAVA_HOME applies, else the bundled JDK. Only non-empty
        # overrides are validated.
        for text in ("OPENSEARCH_JAVA_HOME=\n", 'OPENSEARCH_JAVA_HOME=""\n'):
            result = _run_java_block(default_text=text, jdk_dir=None)
            self.assertEqual(result.returncode, 0, text + result.stdout + result.stderr)
            self.assertIn("empty", result.stdout + result.stderr)

    def test_quoted_hash_preserved_in_java_home(self):
        # systemd EnvironmentFile: '#' inside quotes is literal.
        # The old parser truncated at the first '#', rejecting a
        # valid JDK directory containing '#'.
        with tempfile.TemporaryDirectory() as tmp:
            jdk = Path(tmp) / "java#jdk"
            jdk.mkdir()
            for text in (
                f'OPENSEARCH_JAVA_HOME="{jdk}"\n',
                f"OPENSEARCH_JAVA_HOME='{jdk}'\n",
            ):
                result = _run_java_block(default_text=text, jdk_dir=jdk)
                self.assertEqual(
                    result.returncode, 0, text + result.stdout + result.stderr
                )
                self.assertIn("Confirmed explicit OPENSEARCH_JAVA_HOME", result.stdout)

    def test_quoted_value_with_trailing_comment_suffix_preserved(self):
        # systemd EnvironmentFile keeps text after the closing
        # quote: `"<jdk>" # note` reaches the service as
        # `<jdk># note` (verified against systemd), NOT `<jdk>`.
        # When that effective path exists it must be confirmed.
        with tempfile.TemporaryDirectory() as tmp:
            effective = Path(tmp) / "jdk# note"
            effective.mkdir()
            jdk = Path(tmp) / "jdk"
            for text in (
                f'OPENSEARCH_JAVA_HOME="{jdk}" # note\n',
                f"OPENSEARCH_JAVA_HOME='{jdk}' # note\n",
            ):
                result = _run_java_block(default_text=text, jdk_dir=effective)
                self.assertEqual(
                    result.returncode, 0, text + result.stdout + result.stderr
                )
                self.assertIn("Confirmed explicit OPENSEARCH_JAVA_HOME", result.stdout)

    def test_quoted_hash_with_trailing_comment_suffix_rejected(self):
        # Same suffix semantics with a '#' inside the quotes: the
        # effective value is `<jdk># system jdk`, which does not
        # exist here, so the update must be refused naming it.
        with tempfile.TemporaryDirectory() as tmp:
            jdk = Path(tmp) / "java#jdk"
            jdk.mkdir()
            for text in (
                f'OPENSEARCH_JAVA_HOME="{jdk}" # system jdk\n',
                f"OPENSEARCH_JAVA_HOME='{jdk}' # system jdk\n",
            ):
                result = _run_java_block(default_text=text, jdk_dir=jdk)
                self.assertNotEqual(
                    result.returncode, 0, text + result.stdout + result.stderr
                )
                self.assertIn(f"{jdk}# system jdk", result.stdout + result.stderr)

    def test_quoted_value_trailing_comment_suffix_rejected(self):
        # A plain quoted directory followed by ` # comment` is NOT
        # accepted as the quoted directory: systemd appends the
        # suffix, so the effective path is `<jdk># system jdk`.
        with tempfile.TemporaryDirectory() as tmp:
            jdk = Path(tmp) / "jdk"
            jdk.mkdir()
            result = _run_java_block(
                default_text=f'OPENSEARCH_JAVA_HOME="{jdk}" # system jdk\n',
                jdk_dir=jdk,
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f"{jdk}# system jdk", result.stdout + result.stderr)

    def test_unquoted_interior_hash_preserved(self):
        # systemd EnvironmentFile keeps an interior unquoted '#':
        # it is not an inline comment, so /opt/java#jdk unquoted is
        # a valid path and must not be truncated at the '#'.
        with tempfile.TemporaryDirectory() as tmp:
            jdk = Path(tmp) / "java#jdk"
            jdk.mkdir()
            result = _run_java_block(
                default_text=f"OPENSEARCH_JAVA_HOME={jdk}\n", jdk_dir=jdk
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Confirmed explicit OPENSEARCH_JAVA_HOME", result.stdout)

    def test_unquoted_space_hash_suffix_preserved(self):
        # systemd EnvironmentFile has no inline comments: an
        # unquoted value containing ` #` is literal (verified
        # against systemd), so a directory literally named
        # `java # jdk` is the effective path and must confirm.
        with tempfile.TemporaryDirectory() as tmp:
            jdk = Path(tmp) / "java # jdk"
            jdk.mkdir()
            result = _run_java_block(
                default_text=f"OPENSEARCH_JAVA_HOME={jdk}\n", jdk_dir=jdk
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Confirmed explicit OPENSEARCH_JAVA_HOME", result.stdout)

    def test_unquoted_trailing_suffix_not_stripped_rejected(self):
        # With only the prefix directory present, the literal
        # suffix makes the effective path missing: refuse and
        # name the full effective value.
        with tempfile.TemporaryDirectory() as tmp:
            jdk = Path(tmp) / "jdk"
            jdk.mkdir()
            result = _run_java_block(
                default_text=f"OPENSEARCH_JAVA_HOME={jdk} # system jdk\n", jdk_dir=jdk
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f"{jdk} # system jdk", result.stdout + result.stderr)

    def test_explicit_missing_dir_rejected(self):
        result = _run_java_block(
            default_text="OPENSEARCH_JAVA_HOME=/no/such/opensearch-jdk\n", jdk_dir=None
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)


class OpenSearchPortBindParserTests(unittest.TestCase):
    CASES = [
        # (config, expected_port, expected_host, expected_probe)
        ("", "9200", "127.0.0.1", "127.0.0.1"),
        ("http.port: 9201\n", "9201", "127.0.0.1", "127.0.0.1"),
        ('http.port: "19200"\n', "19200", "127.0.0.1", "127.0.0.1"),
        ("http.port: '19201'\n", "19201", "127.0.0.1", "127.0.0.1"),
        ('http.port: "19202" # lan\n', "19202", "127.0.0.1", "127.0.0.1"),
        ("  http.port:   19203\n", "19203", "127.0.0.1", "127.0.0.1"),
        ("#http.port: 1111\nhttp.port: 19204\n", "19204", "127.0.0.1", "127.0.0.1"),
        ("#http.port: 1111\n", "9200", "127.0.0.1", "127.0.0.1"),
        ('http.port: 9205\nhttp.port: "19205"\n', "19205", "127.0.0.1", "127.0.0.1"),
        ("http.port: 0\n", "9200", "127.0.0.1", "127.0.0.1"),
        ("http.port: 99999\n", "9200", "127.0.0.1", "127.0.0.1"),
        ('http.port: "abc"\n', "9200", "127.0.0.1", "127.0.0.1"),
        ("network.host: 192.168.31.50\n", "9200", "192.168.31.50", "192.168.31.50"),
        ('network.host: "192.168.31.51"\n', "9200", "192.168.31.51", "192.168.31.51"),
        (
            'network.host: ["192.168.31.52", "10.0.0.1"]\n',
            "9200",
            "192.168.31.52",
            "192.168.31.52",
        ),
        (
            "network.host: 192.168.31.53 # lan\n",
            "9200",
            "192.168.31.53",
            "192.168.31.53",
        ),
        (
            "network.host: 192.168.31.54\nhttp.host: 192.168.31.55\n",
            "9200",
            "192.168.31.55",
            "192.168.31.55",
        ),
        (
            "#http.host: 192.168.31.56\nnetwork.host: 192.168.31.57\n",
            "9200",
            "192.168.31.57",
            "192.168.31.57",
        ),
        ("network.host: 0.0.0.0\n", "9200", "127.0.0.1", "127.0.0.1"),
        ("network.host: _local_\n", "9200", "127.0.0.1", "127.0.0.1"),
        # _global_ resolves to global addresses and excludes loopback;
        # the fake `hostname -I` fixture yields 192.168.99.5 first.
        ("network.host: _global_\n", "9200", "192.168.99.5", "192.168.99.5"),
        ("network.host: localhost\n", "9200", "127.0.0.1", "127.0.0.1"),
        ("network.host: _site_\n", "9200", "192.168.99.5", "192.168.99.5"),
        ("network.host: [::1]\n", "9200", "::1", "[::1]"),
        ("network.host: ::1\n", "9200", "::1", "[::1]"),
        (
            'http.port: "19206"\nnetwork.host: "192.168.31.58"\n',
            "19206",
            "192.168.31.58",
            "192.168.31.58",
        ),
    ]

    def test_port_bind_cases(self):
        block = _ct_port_bind_block()
        for config, port, host, probe in self.CASES:
            with self.subTest(config=config):
                got_port, got_host, got_probe, rc = _run_block(
                    block, config_text=config
                )
                self.assertEqual(rc, 0)
                self.assertEqual(got_port, port, config)
                self.assertEqual(got_host, host, config)
                self.assertEqual(got_probe, probe, config)

    def test_missing_config_falls_back_to_loopback(self):
        got_port, got_host, got_probe, rc = _run_block(
            _ct_port_bind_block(), config_text=None
        )
        self.assertEqual(rc, 0)
        self.assertEqual(
            (got_port, got_host, got_probe), ("9200", "127.0.0.1", "127.0.0.1")
        )

    def test_no_hardcoded_loopback_probe_remains(self):
        text = CT_SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn('"http://127.0.0.1:', text)
        self.assertNotIn('"https://127.0.0.1:', text)
        self.assertIn("OPENSEARCH_PROBE_HOST", text)
        self.assertIn("http.host", text)
        self.assertIn("network.host", text)


class OpenSearchInstallPortParserTests(unittest.TestCase):
    def _install_port_sed_pattern(self) -> str:
        text = INSTALL_SCRIPT.read_text(encoding="utf-8")
        match = re.search(r"OPENSEARCH_PARSED_PORT=\"\$\(sed -n '([^']+)'", text)
        self.assertIsNotNone(match, "install port sed pattern not found")
        return match.group(1)

    def test_install_parser_accepts_quoted_port(self):
        pattern = self._install_port_sed_pattern()
        cases = {
            'http.port: "19200"\n': "19200",
            "http.port: '19201'\n": "19201",
            "http.port: 19202 # c\n": "19202",
            'http.port: 9200\nhttp.port: "19203"\n': "19203",
            "#http.port: 1111\n": "",
        }
        for config, expected in cases.items():
            with tempfile.TemporaryDirectory() as tmp:
                conf = Path(tmp) / "opensearch.yml"
                conf.write_text(config, encoding="utf-8")
                result = subprocess.run(
                    ["sed", "-n", pattern, str(conf)],
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                got = result.stdout.strip().splitlines()
                self.assertEqual(got[-1] if got else "", expected, config)

    def test_scripts_parse(self):
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"bash -n {path}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression tests for Lookyloo CodeRabbit remediation (PR #783).

Covers: abort_update restarting the service after a failed update,
the health probe using the configured listen endpoint (wildcard ->
127.0.0.1) instead of a hard-coded port 5100, the vendor-asset
validation that rejects CDN error pages saved by upstream
tools/3rdparty.py before SRI generation / version markers (the
validator Python is executed against synthetic asset trees), the
SaneJS privacy disclosure, the https share-link caveat, and the
AGENTS.md install-script bootstrap exception.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "lookyloo.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "lookyloo-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "lookyloo.json"
AGENTS = REPO_ROOT / "AGENTS.md"

VENDOR_ASSETS = [
    "d3.min.js",
    "jquery.min.js",
    "datatables.min.js",
    "datatables.min.css",
    "jquery.json-viewer.js",
    "jquery.json-viewer.css",
]


def _heredoc_python(text: str) -> str:
    start = text.index("python3 - <<'PYEOF'\nimport pathlib\nimport sys")
    body_start = text.index("\n", start) + 1
    body_end = text.index("\nPYEOF\n", body_start)
    return text[body_start:body_end] + "\n"


def _run_validator(
    script_text: str, files: dict[str, bytes]
) -> subprocess.CompletedProcess:
    code = _heredoc_python(script_text)
    with tempfile.TemporaryDirectory() as tmp:
        vendor = Path(tmp) / "website" / "web" / "static" / "vendor"
        vendor.mkdir(parents=True)
        for name, data in files.items():
            (vendor / name).write_bytes(data)
        code = code.replace(
            'pathlib.Path("/opt/lookyloo/website/web/static/vendor")',
            f'pathlib.Path("{vendor}")',
        )
        return subprocess.run(
            ["python3", "-c", code], capture_output=True, text=True, timeout=30
        )


class LookylooCr783Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    # --- abort_update restarts the service ------------------------------
    def test_abort_update_restarts_service_before_exiting(self) -> None:
        abort = self.ct[self.ct.index("abort_update() {") :]
        abort = abort[: abort.index('msg_info "Stopping Service"')]
        self.assertIn("restore_version_file", abort)
        self.assertIn("systemctl start lookyloo", abort)
        self.assertLess(abort.index("systemctl start lookyloo"), abort.index("exit 1"))

    def test_abort_update_reports_marker_and_checked_restart(self) -> None:
        # Only the ~/.lookyloo marker is restored (deployed sources are
        # not rolled back) and the restart result must be checked, not
        # claimed unconditionally via `|| true`.
        abort = self.ct[self.ct.index("abort_update() {") :]
        abort = abort[: abort.index('msg_info "Stopping Service"')]
        self.assertIn("previous version marker restored", abort)
        self.assertNotIn("previous version restored and service restarted", abort)
        self.assertNotIn("systemctl start lookyloo >/dev/null 2>&1 || true", abort)
        self.assertIn("service restart attempted but failed", abort)
        self.assertIn("service restarted", abort)

    # --- health probe uses configured listen endpoint -------------------
    def test_probe_uses_configured_listen_endpoint(self) -> None:
        self.assertIn("website_listen_ip", self.ct)
        self.assertIn("website_listen_port", self.ct)
        # Sonar shell:S5332: the probe URL takes its scheme from the
        # validated LOOKYLOO_PROBE_SCHEME knob (default http for the
        # plain-HTTP in-container listener), not a hard-coded
        # clear-text literal, and curl pins that scheme.
        self.assertIn("${probe_scheme}://${probe_ip}:${probe_port}/", self.ct)
        self.assertIn('local probe_scheme="${LOOKYLOO_PROBE_SCHEME:-http}"', self.ct)
        self.assertIn("http | https) ;;", self.ct)
        self.assertIn(
            'curl --proto "$probe_scheme" --proto-redir "$probe_scheme"', self.ct
        )
        self.assertNotIn("http://", self.ct)
        self.assertNotIn('"http://127.0.0.1:5100/"', self.ct)
        # Wildcard bind maps to a local probe address.
        self.assertIn("0.0.0.0", self.ct)
        self.assertIn('probe_ip="127.0.0.1"', self.ct)

    def test_sonar_regressions(self) -> None:
        # Sonar shell:S5332 (banner): the completion address is
        # printed scheme-less (host:port only) for the plain-HTTP
        # listener; the trusted-network warning stays.
        self.assertNotIn("http://${IP}:5100", self.ct)
        self.assertIn("${IP}:5100", self.ct)
        self.assertIn("Keep port 5100 on a trusted network", self.ct)
        # Sonar shell:S1066: the Valkey clone guard is merged into
        # the enclosing if instead of a nested if.
        self.assertIn("if [[ ! -d /opt/valkey/.git ]] && ! $STD git clone", self.ct)
        self.assertNotIn("if [[ ! -d /opt/valkey/.git ]]; then\n        if !", self.ct)
        # Sonar shell:S1192: no repeated comma literals in the
        # embedded Python (vendor assets list or the config probes).
        for text in (self.ct, self.install):
            code = _heredoc_python(text)
            self.assertIn(").split()", code)
            self.assertNotIn('"d3.min.js",', code)
        self.assertNotIn("import json,sys", self.ct)
        self.assertIn("type(v) is int", self.ct)
        # No suppressions anywhere.
        self.assertNotIn("NOSONAR", self.ct)
        self.assertNotIn("NOSONAR", self.install)

    def test_scripts_parse(self) -> None:
        for path in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")

    def test_ipv6_wildcard_probe_uses_ipv6_loopback(self) -> None:
        # With bindv6only=1 an [::] listener accepts IPv6 only, so
        # probing 127.0.0.1 would fail a healthy service. Map IPv6
        # wildcards to [::1] (bracketed for the URL) and keep IPv4
        # wildcards on 127.0.0.1; unbracketed IPv6 literals get []
        # added so the probe URL is well-formed.
        self.assertIn(':: | "[::]") probe_ip="[::1]"', self.ct)
        self.assertIn('"" | 0.0.0.0) probe_ip="127.0.0.1"', self.ct)
        self.assertNotIn('"" | 0.0.0.0 | :: | "[::]") probe_ip="127.0.0.1"', self.ct)
        self.assertIn('probe_ip="[${_cfg_ip}]"', self.ct)

    # --- vendor asset validation ---------------------------------------
    def test_ct_validates_vendor_assets_between_download_and_sri(self) -> None:
        download = self.ct.index("tools/3rdparty.py")
        validate = self.ct.index("check_vendor_assets; then")
        sri = self.ct.index("tools/generate_sri.py")
        self.assertLess(download, validate)
        self.assertLess(validate, sri)

    def test_install_validates_vendor_assets_before_sri_and_marker(self) -> None:
        download = self.install.index("tools/3rdparty.py")
        validate = self.install.index("vendor asset validation failed")
        sri = self.install.index("tools/generate_sri.py", download)
        marker = self.install.index("""printf '%s\\n' "$LOOKYLOO_NEW_VERSION\"""")
        self.assertLess(download, validate)
        self.assertLess(validate, sri)
        self.assertLess(validate, marker)

    def test_validator_rejects_html_error_page(self) -> None:
        files = {name: b"x" * 5000 for name in VENDOR_ASSETS}
        files["d3.min.js"] = (
            b"<html><head><title>404</title></head></html>" + b" " * 500
        )
        result = _run_validator(self.ct, files)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("d3.min.js", result.stderr)

    def test_validator_rejects_missing_and_tiny_assets(self) -> None:
        files = {name: b"x" * 5000 for name in VENDOR_ASSETS}
        del files["jquery.min.js"]
        files["datatables.min.css"] = b"body{}"
        result = _run_validator(self.install, files)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("jquery.min.js", result.stderr)
        self.assertIn("datatables.min.css", result.stderr)

    def test_validator_accepts_plausible_assets(self) -> None:
        files = {name: b"/* asset */\n" + b"x" * 5000 for name in VENDOR_ASSETS}
        result = _run_validator(self.ct, files)
        self.assertEqual(result.returncode, 0, result.stderr)

    # --- SaneJS disclosure ----------------------------------------------
    def test_catalog_discloses_sanejs_hash_lookups(self) -> None:
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("SaneJS", notes)
        self.assertIn("SHA-512", notes)
        self.assertNotIn("searches no external service", notes)

    # --- https share-link caveat -----------------------------------------
    def test_https_share_link_caveat_documented(self) -> None:
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("https://<public_domain>/", notes)
        self.assertIn("443", notes)
        self.assertIn("https://{public_domain}/tree/", self.install)

    # --- bootstrap exception documented ----------------------------------
    def test_agents_documents_install_bootstrap_exception(self) -> None:
        agents = AGENTS.read_text(encoding="utf-8")
        self.assertIn("source /dev/stdin", agents)
        self.assertIn("FUNCTIONS_FILE_PATH", agents)
        self.assertIn("must not load the host-side core files", agents)


if __name__ == "__main__":
    unittest.main()

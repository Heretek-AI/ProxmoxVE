#!/usr/bin/env python3
"""Regression tests for Oxidized CodeRabbit remediation (PR #785).

Covers: the readiness probe parsing the effective YAML (decoded
port such as 9_999, flow-style mappings, configured listen address
with wildcard mapping, url_prefix) instead of truncating text,
both gem targets being resolved/checked before "no update", the
pending marker recording both targets and being kept after a
partial gem-install failure, runtime dependencies being staged
before `--local` installs and before stopping the service, the
empty-router.db install path not requiring readiness, and the
catalog endpoint/git-crypt documentation.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HAVE_RUBY = shutil.which("ruby") is not None

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "oxidized.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "oxidized-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "oxidized.json"


def _ruby_probe_body(text: str) -> str:
    start = text.index("ruby - \"$1\" 2>/dev/null <<'RUBY'\n")
    body_start = text.index("\n", start) + 1
    body_end = text.index("\nRUBY\n", body_start)
    return text[body_start:body_end] + "\n"


def _run_probe(text: str, config: str) -> str:
    code = _ruby_probe_body(text)
    with tempfile.TemporaryDirectory() as tmp:
        script = Path(tmp) / "probe.rb"
        script.write_text(code, encoding="utf-8")
        cfg_path = Path(tmp) / "config.yaml"
        cfg_path.write_text(config, encoding="utf-8")
        check = subprocess.run(
            ["ruby", "-c", str(script)], capture_output=True, text=True, timeout=30
        )
        if check.returncode != 0:
            raise AssertionError(f"probe ruby syntax failed: {check.stderr}")
        result = subprocess.run(
            ["ruby", str(script), str(cfg_path)],
            capture_output=True,
            text=True,
            timeout=30,
        )
    if result.returncode != 0:
        raise AssertionError(f"probe ruby failed: {result.stderr}")
    return result.stdout.strip()


class OxidizedCr785Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))

    # --- YAML-effective probe parsing (behavioral, needs ruby) ----------
    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_probe_decodes_underscored_port(self) -> None:
        out = _run_probe(
            self.ct,
            "extensions:\n  oxidized-web:\n    listen: 0.0.0.0\n    port: 9_999\n",
        )
        self.assertEqual(out.split("\t"), ["127.0.0.1", "9999", "/"])

    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_probe_reads_flow_style_mapping_and_prefix(self) -> None:
        out = _run_probe(
            self.ct,
            "extensions: {oxidized-web: {listen: 192.0.2.10, port: 8888, url_prefix: /oxidized}}\n",
        )
        self.assertEqual(out.split("\t"), ["192.0.2.10", "8888", "/oxidized"])

    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_probe_plain_port_still_works(self) -> None:
        out = _run_probe(
            self.ct,
            "extensions:\n  oxidized-web:\n    port: 9999\n",
        )
        self.assertEqual(out.split("\t"), ["127.0.0.1", "9999", "/"])

    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_probe_defaults_on_missing_config(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            code = _ruby_probe_body(self.ct)
            result = subprocess.run(
                ["ruby", "-", str(Path(tmp) / "absent")],
                input=code,
                capture_output=True,
                text=True,
                timeout=30,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip().split("\t"), ["127.0.0.1", "8888", "/"])

    # --- probe usage in the verifier -------------------------------------
    def test_verifier_probes_configured_endpoint_and_prefix(self) -> None:
        self.assertIn("oxidized_web_probe", self.ct)
        self.assertIn('"http://${_probe_ip}:${_port}${_path}"', self.ct)
        self.assertIn('_path="${_prefix}/"', self.ct)
        self.assertNotIn('"http://127.0.0.1:${_port}/"', self.ct)

    # --- both-gem version check -------------------------------------------
    def test_both_targets_resolved_before_no_update_exit(self) -> None:
        web_fetch = self.ct.index("api/v1/gems/oxidized-web.json")
        no_update = self.ct.index('msg_ok "No update required.')
        self.assertLess(web_fetch, no_update)
        condition = self.ct[no_update - 400 : no_update]
        self.assertIn('"$CURRENT_VERSION" == "$LATEST_VERSION"', condition)
        self.assertIn('"$CURRENT_WEB_VERSION" == "$WEB_VERSION"', condition)

    # --- pending marker: both targets, kept on partial failure ------------
    def test_marker_records_both_targets(self) -> None:
        marker = self.ct[self.ct.index('msg_info "Stopping Service"') :]
        self.assertIn("printf '%s\\n' \"$LATEST_VERSION\"", marker)
        self.assertIn("printf '%s\\n' \"$WEB_VERSION\"", marker)

    def test_recovery_reads_and_checks_both_targets(self) -> None:
        recovery = self.ct[self.ct.index('if [[ -f "$PENDING_FILE"') :]
        recovery = recovery[: recovery.index("# Resolve the versions")]
        self.assertIn("sed -n '2p'", recovery)  # web target line
        self.assertIn("INSTALLED_WEB_VERSION", recovery)
        self.assertIn("PENDING_WEB_VERSION", recovery)

    def test_gem_install_failure_keeps_marker(self) -> None:
        fail_block = self.ct[
            self.ct.index("Failed to install updated Oxidized gems") - 600 :
        ]
        fail_block = fail_block[: fail_block.index("exit 1") + len("exit 1")]
        self.assertNotIn('rm -f "$PENDING_FILE"', fail_block)
        self.assertIn("pending marker kept", self.ct)

    # --- dependency staging ------------------------------------------------
    def test_ct_stages_dependencies_before_stopping_service(self) -> None:
        stage = self.ct.index("Staging runtime dependencies")
        stop = self.ct.index('msg_info "Stopping Service"')
        self.assertLess(stage, stop)
        self.assertIn("api/v2/rubygems/", self.ct)

    def test_install_stages_dependencies_before_local_install(self) -> None:
        stage = self.install.index("Staging Oxidized runtime dependencies")
        local = self.install.index("gem install --local")
        self.assertLess(stage, local)

    # --- empty router.db install path --------------------------------------
    def test_install_does_not_require_readiness_with_empty_source(self) -> None:
        self.assertIn("No devices configured yet", self.install)
        ready_gate = self.install.index(
            "if [[ -s /home/oxidized/.config/oxidized/router.db ]]"
        )
        motd = self.install.rindex("motd_ssh")
        self.assertLess(ready_gate, motd)
        self.assertNotIn("systemctl enable -q --now oxidized", self.install)

    # --- catalog documentation ----------------------------------------------
    def test_catalog_documents_next_endpoint_and_gitcrypt_deps(self) -> None:
        notes = " ".join(n["text"] for n in self.catalog["notes"])
        self.assertIn("PUT /node/next/<node> requests an immediate backup", notes)
        self.assertIn("returns the stored configuration", notes)
        self.assertIn("gem install git", notes)
        self.assertIn("/usr/bin/git-crypt", notes)
        self.assertIn("gem install oxidized-script", notes)


if __name__ == "__main__":
    unittest.main()

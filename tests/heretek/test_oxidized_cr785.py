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


def _ruby_probe_body(text: str, func: str = "oxidized_web_probe_ruby") -> str:
    func_start = text.index(f"function {func}() {{")
    # The ruby heredoc follows the local-variable assignment of $1
    # (Sonar shell:S7679); locate it by its heredoc marker instead.
    start = text.index("<<'RUBY'\n", func_start)
    body_start = start + len("<<'RUBY'\n")
    body_end = text.index("\nRUBY\n", body_start)
    return text[body_start:body_end] + "\n"


def _run_ruby_func(text: str, config: str, func: str) -> tuple[str, str]:
    code = _ruby_probe_body(text, func)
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
        cfg_dir = str(cfg_path.parent)
    if result.returncode != 0:
        raise AssertionError(f"probe ruby failed: {result.stderr}")
    return result.stdout.strip(), cfg_dir


def _run_probe(text: str, config: str, func: str = "oxidized_web_probe_ruby") -> str:
    return _run_ruby_func(text, config, func)[0]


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
    def test_probe_still_reads_config_with_regexp_prompt(self) -> None:
        # The shipped config uses `prompt: !ruby/regexp ...`: the
        # restricted load must keep permitting Regexp so the
        # endpoint values are still read from such a config.
        out = _run_probe(
            self.ct,
            "prompt: !ruby/regexp /^([\\w.@-]+[#>]\\s?)$/\n"
            "extensions:\n  oxidized-web:\n    listen: 192.0.2.10\n    port: 9999\n",
        )
        self.assertEqual(out.split("\t"), ["192.0.2.10", "9999", "/"])

    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_probe_rejects_disallowed_object_tag_to_defaults(self) -> None:
        # A service-writable config carrying a disallowed object tag
        # must not be instantiated by the root probe: the restricted
        # load rejects it and the probe falls back to defaults.
        out = _run_probe(
            self.ct,
            "prompt: !ruby/object:Gem::Installer {}\n"
            "extensions:\n  oxidized-web:\n    listen: 192.0.2.10\n    port: 9999\n",
        )
        self.assertEqual(out.split("\t"), ["127.0.0.1", "8888", "/"])

    def test_root_probe_has_no_unsafe_yaml_fallback(self) -> None:
        # The oxidized service user can write the config the root
        # updater parses; an unsafe_load fallback would instantiate
        # arbitrary tagged objects as root.
        self.assertNotIn("unsafe_load", self.ct)
        self.assertIn("permitted_classes: [Regexp, Symbol, Date, Time]", self.ct)

    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_probe_reads_endpoint_with_unquoted_date_scalar(self) -> None:
        # A valid Oxidized config may carry unrelated unquoted YAML
        # dates (parsed as Date scalars). The restricted load must
        # permit those plain scalars instead of discarding the whole
        # web section and probing the default endpoint.
        out = _run_probe(
            self.ct,
            "last_reviewed: 2026-12-15\nextensions:\n  oxidized-web:\n    port: 9999\n",
        )
        self.assertEqual(out.split("\t"), ["127.0.0.1", "9999", "/"])

    # --- effective CSV source file (behavioral, needs ruby) ---------------
    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_effective_source_file_uses_configured_csv_file(self) -> None:
        out = _run_probe(
            self.ct,
            "source:\n  default: csv\n  csv:\n    file: /custom/devices.csv\n",
            func="oxidized_source_file_ruby",
        )
        self.assertEqual(out, "/custom/devices.csv")

    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_effective_source_file_defaults_to_router_db(self) -> None:
        out, cfg_dir = _run_ruby_func(
            self.ct,
            "source:\n  default: csv\n  csv:\n    delimiter: ':'\n",
            "oxidized_source_file_ruby",
        )
        self.assertEqual(out, f"{cfg_dir}/router.db")

    @unittest.skipUnless(HAVE_RUBY, "ruby not installed on this host")
    def test_effective_source_file_empty_for_non_csv_source(self) -> None:
        out = _run_probe(
            self.ct,
            "source:\n  default: sql\n  csv:\n    file: /custom/devices.csv\n",
            func="oxidized_source_file_ruby",
        )
        self.assertEqual(out, "")

    def test_verifier_bypass_uses_effective_source_file(self) -> None:
        verifier = self.ct[
            self.ct.index("function oxidized_start_and_verify") : self.ct.index(
                "function update_script"
            )
        ]
        # The empty-source bypass must key on the configured CSV
        # source, not the installer-created router.db sibling: with
        # a populated custom source.csv.file the empty router.db
        # must not skip startup.
        self.assertIn("oxidized_effective_source_file", verifier)
        self.assertIn(
            'if [[ -n "$_router_db" && -f "$_router_db" && ! -s "$_router_db" ]]',
            verifier,
        )
        self.assertNotIn('_router_db="$(dirname', verifier)
        self.assertLess(
            verifier.index("oxidized_effective_source_file"),
            verifier.index("systemctl start oxidized"),
        )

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
        # Scheme-less probe (Sonar shell:S5332): oxidized-web serves
        # plain HTTP only on its local listen address; curl defaults
        # to http for a bare host:port.
        self.assertIn('"${_probe_ip}:${_port}${_path}"', self.ct)
        self.assertNotIn('"http://${_probe_ip}', self.ct)
        self.assertIn('_path="${_prefix}/"', self.ct)
        self.assertNotIn('"http://127.0.0.1:${_port}/"', self.ct)

    def test_verifier_brackets_ipv6_and_preserves_empty_source(self) -> None:
        verifier = self.ct[
            self.ct.index("function oxidized_start_and_verify") : self.ct.index(
                "function update_script"
            )
        ]
        # IPv6 literals are bracketed for curl; already-bracketed
        # and IPv4/hostname values pass through unchanged.
        self.assertIn('_probe_ip="[${_probe_ip}]"', verifier)
        self.assertIn("\\[*\\]) ;;", verifier)
        # Empty router.db is the installer's device-setup state:
        # the verifier (used by update completion and pending
        # recovery) keeps the unit enabled and returns without
        # requiring the service or endpoint.
        self.assertIn("_router_db", verifier)
        self.assertIn("systemctl enable oxidized", verifier)
        self.assertIn("No devices configured yet", verifier)
        self.assertLess(
            verifier.index("_router_db"), verifier.index("systemctl start oxidized")
        )

    # --- both-gem version check -------------------------------------------
    def test_both_targets_resolved_before_no_update_exit(self) -> None:
        web_fetch = self.ct.index("api/v1/gems/oxidized-web.json")
        no_update = self.ct.index('msg_ok "No update required.')
        self.assertLess(web_fetch, no_update)
        condition = self.ct[no_update - 400 : no_update]
        self.assertIn('"$CURRENT_VERSION" == "$LATEST_VERSION"', condition)
        self.assertIn('"$current_web_version" == "$WEB_VERSION"', condition)

    # --- pending marker: both targets, kept on partial failure ------------
    def test_marker_records_both_targets(self) -> None:
        marker = self.ct[self.ct.index('msg_info "Stopping Service"') :]
        self.assertIn("printf '%s\\n' \"$LATEST_VERSION\"", marker)
        self.assertIn("printf '%s\\n' \"$WEB_VERSION\"", marker)

    def test_recovery_reads_and_checks_both_targets(self) -> None:
        recovery = self.ct[self.ct.index('if [[ -f "$pending_file"') :]
        recovery = recovery[: recovery.index("# Resolve the versions")]
        self.assertIn("sed -n '2p'", recovery)  # web target line
        self.assertIn("installed_web_version", recovery)
        self.assertIn("pending_web_version", recovery)

    def test_gem_install_failure_keeps_marker(self) -> None:
        fail_block = self.ct[
            self.ct.index("Failed to install updated Oxidized gems") - 600 :
        ]
        fail_block = fail_block[: fail_block.index("exit 1") + len("exit 1")]
        self.assertNotIn('rm -f "$pending_file"', fail_block)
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

    def test_dependency_staging_excludes_application_gems(self) -> None:
        # oxidized-web depends on `oxidized >= ...`, so without the
        # exclusion the staging loop installs the application gem
        # itself (in ct/ before the pending marker is recorded,
        # bypassing recovery). Both loops must skip both targets.
        for text in (self.ct, self.install):
            self.assertIn("oxidized | oxidized-web) continue ;;", text)

    # --- Sonar shell findings (S7689/S131/S7679/S7684/S1192) ----------------
    def test_sonar_shell_findings_resolved(self) -> None:
        for text in (self.ct, self.install):
            # S7689: no backticks anywhere in either shell script.
            self.assertNotIn("`", text)
            # S1192: the https-only proto literal is hoisted into
            # CURL_HTTPS_PROTO (pinned here so the variable form
            # cannot weaken the restriction); no bare '=https' repeats.
            self.assertIn('CURL_HTTPS_PROTO="=https"', text)
            self.assertNotIn("'=https'", text)
            self.assertIn('"${CURL_HTTPS_PROTO}"', text)
            # S131: every case has a default clause.
            self.assertIn("\n  *) ;;", text)
        self.assertIn("\n    *) ;;", self.ct)
        # S7679: both ruby probe functions assign $1 to a local first.
        self.assertEqual(self.ct.count('local _config="$1"'), 2)
        self.assertNotIn('ruby - "$1"', self.ct)
        # S7684: update_script locals use lower_case names.
        for old in (
            "PENDING_FILE",
            "PENDING_VERSION",
            "PENDING_WEB_VERSION",
            "INSTALLED_VERSION",
            "INSTALLED_WEB_VERSION",
            "CURRENT_WEB_VERSION",
            "OXIDIZED_TMP",
        ):
            self.assertNotIn(old, self.ct)
        for new in (
            "pending_file",
            "pending_version",
            "pending_web_version",
            "installed_version",
            "installed_web_version",
            "current_web_version",
            "oxidized_tmp",
        ):
            self.assertIn(new, self.ct)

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

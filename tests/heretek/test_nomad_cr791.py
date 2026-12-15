#!/usr/bin/env python3
"""Regression tests for CodeRabbit remediation on PR #791 (Nomad).

Covers:
- catalogue HA note: new servers must clear /var/lib/nomad before
  joining (never merge independently bootstrapped Raft state);
- catalogue client example: `servers` inside a multi-line
  `client { ... }` block (RPC 4647), not a top-level assignment;
- catalogue security note: ACLs enabled on every client too;
- installer unit uses Type=notify and waits for /v1/status/leader;
- the update path rewrites an existing (possibly Type=simple) unit
  to Type=notify and daemon-reloads before stopping/starting, so a
  failed start reaches rollback instead of reporting success, and
  restore_previous checks its restart and readiness.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "nomad.sh"
INSTALLER = REPO_ROOT / "install" / "nomad-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "nomad.json"


class TestNomadCr791(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text()
        cls.installer = INSTALLER.read_text()
        cls.catalog = json.loads(CATALOG.read_text())
        cls.notes = "\n".join(n["text"] for n in cls.catalog["notes"])

    def test_ha_note_clears_new_server_data_dir(self) -> None:
        self.assertIn("remove the contents of /var/lib/nomad", self.notes)
        self.assertIn("bootstrap_expect=3", self.notes)
        self.assertIn("server_join", self.notes)

    def test_client_example_is_multiline_block(self) -> None:
        self.assertIn("client {\n", self.notes)
        self.assertIn('servers = ["<IP>:4647"]', self.notes)
        self.assertIn("enabled = true", self.notes)

    def test_acl_note_covers_every_client(self) -> None:
        self.assertIn("AND on every client", self.notes)

    def test_installer_unit_notify_and_http_readiness(self) -> None:
        self.assertRegex(self.installer, r"(?m)^Type=notify$")
        self.assertIn("/v1/status/leader", self.installer)

    def test_update_rewrites_unit_to_notify_before_start(self) -> None:
        self.assertRegex(self.ct, r"(?m)^Type=notify$")
        self.assertIn("/etc/systemd/system/nomad.service", self.ct)
        self.assertIn("systemctl daemon-reload", self.ct)
        # The rewrite + reload must happen before the service is
        # stopped for the binary swap, so the start that follows
        # (and any rollback restart) uses the notify unit.
        rewrite = self.ct.index("systemctl daemon-reload")
        stop = self.ct.index('msg_info "Stopping Service"')
        self.assertLess(rewrite, stop)

    def test_restore_previous_checks_restart_and_readiness(self) -> None:
        restore = self.ct.split("restore_previous() {", 1)[1].split("\n  }\n", 1)[0]
        self.assertIn("if ! systemctl restart nomad", restore)
        self.assertIn("nomad_ready", restore)

    def test_catalogue_update_replaces_binary_and_unit(self) -> None:
        self.assertIn("/etc/systemd/system/nomad.service", self.notes)
        self.assertNotIn("replaces only the /usr/local/bin/nomad binary", self.notes)
        self.assertIn("preserves /etc/nomad.d and /var/lib/nomad", self.notes)

    def test_probe_setup_runs_before_service_stop(self) -> None:
        self.assertLess(
            self.ct.index("nomad_probe_setup"),
            self.ct.index('msg_info "Stopping Service"'),
        )
        self.assertIn("NOMAD_ADDR", self.ct)


def extract_indented_function(text: str, name: str) -> str:
    start = text.index(f"{name}() {{")
    end = text.index("\n  }\n", start) + len("\n  }\n")
    return text[start:end]


PLAIN_CONFIG = """data_dir  = "/var/lib/nomad"
bind_addr = "0.0.0.0"
datacenter = "dc1"

server {
  enabled          = true
  bootstrap_expect = 1
}
"""


class TestNomadTlsProbeExecution(unittest.TestCase):
    """Execute the probe-setup/ready functions from ct/nomad.sh with
    stubbed systemctl/curl against temp HCL configs."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT.read_text()

    def _run_probe(self, config_text: str, extra_files=(), env_extra=None):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        config = root / "nomad.hcl"
        config.write_text(config_text, encoding="utf-8")
        for name in extra_files:
            (root / name).write_text("fake-pem\n", encoding="utf-8")
        bindir = root / "bin"
        bindir.mkdir()
        curl_log = root / "curl.log"

        def stub(name: str, body: str) -> None:
            p = bindir / name
            p.write_text("#!/usr/bin/env bash\n" + body, encoding="utf-8")
            p.chmod(0o755)

        stub("systemctl", "exit 0\n")
        stub("curl", f'echo "$*" >> {shlex.quote(str(curl_log))}\nexit 0\n')
        funcs = "\n".join(
            extract_indented_function(self.ct, name)
            for name in (
                "nomad_hcl_value",
                "nomad_hcl_bool_true",
                "nomad_probe_setup",
                "nomad_ready",
            )
        )
        script = root / "probe.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            'msg_error() { echo "ERROR $*" >&2; }\n'
            f'export PATH="{bindir}:$PATH"\n'
            f"NOMAD_CONFIG_FILE={shlex.quote(str(config))}\n"
            + funcs
            + "\nif nomad_probe_setup; then echo SETUP_OK; else echo SETUP_FAIL; exit 3; fi\n"
            + "if nomad_ready; then echo READY_OK; else echo READY_FAIL; exit 4; fi\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        for var in (
            "NOMAD_ADDR",
            "NOMAD_CACERT",
            "NOMAD_CLIENT_CERT",
            "NOMAD_CLIENT_KEY",
            "NOMAD_TOKEN",
        ):
            env.pop(var, None)
        if env_extra:
            env.update(env_extra)
        # Substitute temp paths into the config text after generation:
        # callers embed {root} placeholders.
        result = subprocess.run(
            ["bash", str(script)],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
            env=env,
        )
        curl_calls = curl_log.read_text(encoding="utf-8") if curl_log.exists() else ""
        return result, curl_calls, str(root)

    def _tls_config(self, root_hint: str) -> str:
        return (
            PLAIN_CONFIG
            + "\ntls {\n  http = true\n  rpc = true\n"
            + f'  ca_file = "{root_hint}/ca.pem"\n'
            + f'  cert_file = "{root_hint}/cert.pem"\n'
            + f'  key_file = "{root_hint}/key.pem"\n'
            + "  verify_client = true\n}\n"
        )

    def test_plaintext_default_probe_unchanged(self) -> None:
        result, curl_calls, _root = self._run_probe(PLAIN_CONFIG)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("READY_OK", result.stdout)
        self.assertIn("http://127.0.0.1:4646/v1/status/leader", curl_calls)
        self.assertNotIn("--cacert", curl_calls)

    def test_tls_probe_uses_configured_ca_and_client_credentials(self) -> None:
        # First pass with a placeholder root to learn the temp dir is
        # awkward; instead render the config inside _run_probe call by
        # using a relative-free trick: write files under a fixed subdir
        # of the config location via env-independent absolute paths is
        # not possible, so build the harness manually here.
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        for name in ("ca.pem", "cert.pem", "key.pem"):
            (root / name).write_text("fake-pem\n", encoding="utf-8")
        config_text = self._tls_config(str(root))
        result, curl_calls, _ = self._run_probe(config_text, extra_files=())
        # _run_probe uses its own temp root for the config file, but the
        # PEM paths above are absolute, so setup must still succeed.
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("https://127.0.0.1:4646/v1/status/leader", curl_calls)
        self.assertIn(f"--cacert {root}/ca.pem", curl_calls)
        self.assertIn(f"--cert {root}/cert.pem", curl_calls)
        self.assertIn(f"--key {root}/key.pem", curl_calls)

    def test_tls_missing_ca_file_fails_setup_before_stop(self) -> None:
        config_text = (
            PLAIN_CONFIG
            + '\ntls {\n  http = true\n  ca_file = "/nonexistent/ca.pem"\n}\n'
        )
        result, curl_calls, _root = self._run_probe(config_text)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SETUP_FAIL", result.stdout)
        self.assertEqual(curl_calls, "")

    def test_tls_cert_without_key_fails_setup(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "cert.pem").write_text("fake-pem\n", encoding="utf-8")
        config_text = (
            PLAIN_CONFIG
            + "\ntls {\n  http = true\n"
            + f'  cert_file = "{root}/cert.pem"\n'
            + "}\n"
        )
        result, _curl_calls, _root = self._run_probe(config_text)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SETUP_FAIL", result.stdout)

    def test_nomad_addr_overrides_probe_endpoint(self) -> None:
        result, curl_calls, _root = self._run_probe(
            PLAIN_CONFIG,
            env_extra={"NOMAD_ADDR": "https://nomad.example.com:4646"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("https://nomad.example.com:4646/v1/status/leader", curl_calls)


if __name__ == "__main__":
    unittest.main()

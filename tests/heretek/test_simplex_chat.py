#!/usr/bin/env python3
"""Regression tests for the SimpleX Chat LXC installer (PR #734).

CodeRabbit threads covered:

- The default ``simplex-chat`` databases are NOT encrypted at rest: in
  v7.1.7 ``--key`` defaults to ``""`` and the store skips ``PRAGMA key``
  for that value, and neither the documented run command nor the
  unattended profile command passes ``--key``. Installer comments, the
  ct completion banner and catalog text must not describe the default
  databases as encrypted; database encryption (explicit ``--key``) is
  distinguished from message transport encryption.
- The in-container updater helper is written once at install time.
  ``update_script`` must pass the current pinned version and matching
  per-asset digests to it so a pin bump takes effect on existing
  containers instead of reinstalling the stale pin and reporting
  success. Checksum verification must stay before ``dpkg``.
- The ct missing-installation branch exits 1, like the updater-failure
  branch, instead of a bare ``exit`` that reports success.
"""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "simplex-chat.json"
INSTALL_PATH = REPO_ROOT / "install" / "simplex-chat-install.sh"
CT_PATH = REPO_ROOT / "ct" / "simplex-chat.sh"

VERSION = "v7.1.7"
SHA_X86 = "febcf69f281a0a239873084341c61259c775430521c9df998d7aff9e36ea13e9"
SHA_ARM = "7970c8db0b5d5ad4a304e79ef04957f17feb229c2b769fd5480b40b06afdd54f"


def extract_helper(install_text: str) -> str:
    start = install_text.index("cat >/usr/local/bin/simplex-chat-update <<'UPDATEEOF'")
    body_start = install_text.index("#!/usr/bin/env bash", start)
    end = install_text.index("\nUPDATEEOF\n", body_start)
    return install_text[body_start:end] + "\n"


class SimplexChatStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        cls.helper = extract_helper(cls.install)

    def test_pins_consistent_across_files(self):
        for text in (self.install, self.ct):
            self.assertIn(VERSION, text)
            self.assertIn(SHA_X86, text)
            self.assertIn(SHA_ARM, text)

    def test_ct_passes_pins_to_helper(self):
        self.assertIn(
            'simplex-chat-update "${SIMPLEX_CHAT_VERSION}" "${SIMPLEX_CHAT_SHA256_X86_64}" "${SIMPLEX_CHAT_SHA256_AARCH64}"',
            self.ct,
        )

    def test_helper_takes_pins_as_arguments(self):
        self.assertIn('VERSION="${1:-', self.helper)
        self.assertIn('SHA256_X86_64="${2:-', self.helper)
        self.assertIn('SHA256_AARCH64="${3:-', self.helper)

    def test_helper_verifies_checksum_before_dpkg(self):
        verify_at = self.helper.index("sha256sum -c")
        dpkg_at = self.helper.index("dpkg -i")
        self.assertLess(verify_at, dpkg_at)
        self.assertIn("refusing to install", self.helper[verify_at:dpkg_at])
        self.assertIn("exit 1", self.helper[verify_at:dpkg_at])

    def test_ct_missing_installation_exits_failure(self):
        block = self.ct.index("No ${APP} Installation Found!")
        snippet = self.ct[block : block + 200]
        self.assertIn("exit 1", snippet)

    def test_no_encrypted_database_claims(self):
        combined = self.install + self.ct + json.dumps(self.data)
        for phrase in (
            "encrypted databases",
            "encrypted chat databases",
            "encrypted chat/agent databases",
        ):
            self.assertNotIn(phrase, combined)
        # Honest wording is present instead.
        self.assertIn("--key", combined)
        self.assertIn("not encrypted at rest", combined)
        self.assertIn("no database-level encryption", combined)

    def test_transport_encryption_distinguished(self):
        combined = self.install + self.ct + json.dumps(self.data)
        self.assertIn("message transport encryption", combined)

    def test_key_only_for_new_databases_not_existing_plaintext(self):
        # CR PRRT_kwDOT3k7I87EUsva: --key sets the key for a new
        # database; starting with --key on the pre-created plaintext
        # databases does not encrypt them. Both instructions must say
        # so and point at the in-app procedure for existing databases.
        combined = self.install + self.ct + json.dumps(self.data)
        self.assertIn("--key sets the key", combined)
        self.assertIn("does not encrypt", combined)
        self.assertIn("in-app database encryption procedure", combined)
        for phrase in (
            "pass --key to enable database encryption",
            "use simplex-chat --key",
            "to encrypt the databases at rest",
            "database encryption needs explicit --key",
            "database encryption requires explicit --key",
        ):
            self.assertNotIn(phrase, combined)


class SimplexHelperBehaviorTests(unittest.TestCase):
    """Run the extracted helper with fake curl/dpkg/apt-get."""

    @classmethod
    def setUpClass(cls):
        cls.helper = extract_helper(INSTALL_PATH.read_text(encoding="utf-8"))

    def _run_helper(self, args: list[str], payload: bytes):
        fake_curl = (
            "#!/usr/bin/env bash\n"
            "out=''\n"
            "url=''\n"
            "while [[ $# -gt 0 ]]; do\n"
            '  case "$1" in\n'
            '    -o) out="$2"; shift 2 ;;\n'
            '    http*) url="$1"; shift ;;\n'
            "    *) shift ;;\n"
            "  esac\n"
            "done\n"
            'printf \'URL=%s\\n\' "$url" >>"$FAKE_LOG"\n'
            'cat "$FAKE_PAYLOAD" >"$out"\n'
        )
        # Fake dpkg must still answer --print-architecture (the helper
        # uses it for arch detection); installs are logged instead.
        fake_dpkg = (
            "#!/usr/bin/env bash\n"
            'if [[ "$*" == *"print-architecture"* ]]; then echo amd64; exit 0; fi\n'
            'if [[ "$*" == *"print-architecture"* ]]; then echo amd64; exit 0; fi\n'
            'printf \'DPKG %s\\n\' "$*" >>"$FAKE_LOG"\n'
            "exit 0\n"
        )
        fake_apt = "#!/usr/bin/env bash\nexit 0\n"

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bindir = root / "bin"
            bindir.mkdir()
            fake_simplex = root / "simplex-chat"
            fake_simplex.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            fake_simplex.chmod(0o755)
            # Helper checks /usr/bin/simplex-chat; point it at the fake via
            # a patch of that literal for this test run only.
            helper = self.helper.replace("/usr/bin/simplex-chat", str(fake_simplex))
            helper_path = root / "helper.sh"
            helper_path.write_text(helper, encoding="utf-8")
            payload_path = root / "payload.deb"
            payload_path.write_bytes(payload)
            log_path = root / "fake.log"
            log_path.write_text("", encoding="utf-8")
            for name, body in (
                ("curl", fake_curl),
                ("dpkg", fake_dpkg),
                ("apt-get", fake_apt),
            ):
                p = bindir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)
            import hashlib
            import os

            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["FAKE_LOG"] = str(log_path)
            env["FAKE_PAYLOAD"] = str(payload_path)
            env["FAKE_BIN"] = str(fake_simplex)
            env["FAKE_RELEASE_URL"] = ""
            result = subprocess.run(
                ["bash", str(helper_path), *args],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            log = log_path.read_text(encoding="utf-8")
            return result, log, hashlib

    def test_passed_pins_drive_release_url_and_verify(self):
        payload = b"fake-deb-payload"
        import hashlib

        good = hashlib.sha256(payload).hexdigest()
        result, log, _ = self._run_helper(["v9.9.9-test", good, SHA_ARM], payload)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("releases/download/v9.9.9-test/", log)
        self.assertIn("DPKG", log)

    def test_stale_digest_rejected_before_dpkg(self):
        payload = b"fake-deb-payload"
        result, log, _ = self._run_helper(["v9.9.9-test", "0" * 64, SHA_ARM], payload)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("refusing to install", result.stderr)
        self.assertNotIn("DPKG", log)


if __name__ == "__main__":
    unittest.main()

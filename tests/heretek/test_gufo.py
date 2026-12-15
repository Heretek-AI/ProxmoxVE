#!/usr/bin/env python3
"""Focused checks for the Gufo container and installer scripts.

Covers the generated service unit and environment defaults, the tap-first
install path with Nix fallback, the tap update path in ct/gufo.sh, and the
frontend resource mirror. These are static contract checks; they do not
run Gufo or require Strix Halo hardware.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "gufo.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "gufo-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "gufo.json"
README = REPO_ROOT / ".github" / "README.md"


def _service_unit(install_text: str) -> str:
    match = re.search(
        r"cat <<'EOF' >/etc/systemd/system/gufo\.service\n(.*?)\nEOF",
        install_text,
        re.DOTALL,
    )
    assert match is not None, "gufo.service heredoc not found in install script"
    return match.group(1)


def _env_default(install_text: str, name: str) -> str:
    match = re.search(rf"cat <<'EOF' >/opt/gufo/gufo\.env\n(.*?)\nEOF", install_text, re.DOTALL)
    assert match is not None, "gufo.env heredoc not found in install script"
    body = match.group(1)
    line = re.search(rf"^{re.escape(name)}=(.*)$", body, re.MULTILINE)
    assert line is not None, f"{name} missing from generated gufo.env"
    return line.group(1)


class GufoServiceContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.unit = _service_unit(cls.install)

    def test_unit_has_memlock_and_keeps_execstart_order(self):
        self.assertIn("LimitMEMLOCK=infinity", self.unit)
        self.assertIn("LimitNOFILE=65535", self.unit)
        # Server options stay before the modality; model options after it.
        # Upstream accepts server options on either side (add_server_options).
        self.assertIn(
            "ExecStart=/usr/local/bin/gufo serve --host ${GUFO_HOST} --port ${GUFO_PORT} "
            "$GUFO_SERVER_ARGS $GUFO_MODALITY --model ${GUFO_MODEL} $GUFO_ARGS",
            self.unit,
        )

    def test_unit_and_env_have_no_default_api_key(self):
        self.assertNotIn("--api-key", self.unit)
        # No generated key is passed on the command line or in the env file.
        # A prose mention that the option does not exist is allowed.
        self.assertNotIn("GUFO_SERVER_ARGS=--api-key", self.install)
        self.assertNotIn("GUFO_API_KEY=$(random_password", self.install)
        self.assertNotIn("gufo.creds", self.install)
        self.assertEqual(_env_default(self.install, "GUFO_SERVER_ARGS"), "")
        env_text = _env_default(self.install, "GUFO_MODEL")
        self.assertIn("Qwen3.8-27B-UD-Q4_K_XL.gguf", env_text)

    def test_env_states_api_keys_are_ignored_and_override_is_commented(self):
        # The env heredoc itself must carry the note, not just comments elsewhere.
        match = re.search(r"cat <<'EOF' >/opt/gufo/gufo\.env\n(.*?)\nEOF", self.install, re.DOTALL)
        self.assertIsNotNone(match)
        body = match.group(1)
        self.assertIn("ignores API keys", body)
        self.assertIn("# HSA_OVERRIDE_GFX_VERSION=11.5.1", body)
        # No uncommented hard-coded override.
        self.assertIsNone(re.search(r"^HSA_OVERRIDE_GFX_VERSION=", body, re.MULTILINE))

    def test_service_runs_as_root_without_new_user(self):
        self.assertNotIn("User=", self.unit)
        self.assertNotIn("useradd", self.install)
        self.assertNotIn("groupadd", self.install.lower())


class GufoTapInstallTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")

    def test_install_saves_tap_helper_and_installs_zstd(self):
        self.assertIn("zstd", self.install)
        self.assertIn("/usr/local/lib/heretek/tap-pkg.func", self.install)
        self.assertIn("tap_pkg_install rocm-runtime", self.install)
        self.assertIn("tap_pkg_install gufo", self.install)
        self.assertIn("/usr/local/bin/gufo", self.install)

    def test_install_verifies_binary_loads_before_accepting_tap(self):
        self.assertIn("ldd", self.install)
        self.assertIn("not found", self.install)

    def test_install_falls_back_to_nix_when_tap_unavailable(self):
        # Nix fallback must remain reachable and is only attempted when the
        # tap path did not succeed.
        self.assertIn("GUFO_TAP_OK", self.install)
        self.assertIn("gufo-build", self.install)
        self.assertIn("github:gufo-org/gufo/${tag}#release", self.install)
        tap_pos = self.install.index("tap_pkg_install gufo")
        nix_pos = self.install.index("gufo-build")
        self.assertLess(tap_pos, nix_pos)

    def test_ct_update_prefers_tap_and_keeps_nix_path(self):
        self.assertIn("tap_pkg_update rocm-runtime", self.ct)
        self.assertIn("tap_pkg_update gufo", self.ct)
        self.assertIn("systemctl restart gufo", self.ct)
        self.assertIn("gufo-build", self.ct)
        self.assertIn("check_for_gh_release", self.ct)
        # Tap branch comes before the Nix-only existence check.
        self.assertLess(self.ct.index("tap_pkg_update gufo"), self.ct.index("gufo-build"))

    def test_gpu_device_warning_without_group_remapping(self):
        for text in (self.ct, self.install):
            self.assertIn("/dev/kfd", text)
            self.assertIn("/dev/dri/renderD", text)
            self.assertNotIn("usermod", text)
            self.assertNotIn("gpasswd", text)


class GufoSizingMetadataTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        cls.readme = README.read_text(encoding="utf-8")

    def test_container_defaults_are_49152_ram_and_120_disk(self):
        self.assertIn('var_ram="${var_ram:-49152}"', self.ct)
        self.assertIn('var_disk="${var_disk:-120}"', self.ct)

    def test_frontend_resources_match_container_defaults(self):
        resources = self.catalog["install_methods"][0]["resources"]
        self.assertEqual(resources["ram"], 49152)
        self.assertEqual(resources["hdd"], 120)
        self.assertEqual(resources["cpu"], 8)

    def test_frontend_and_readme_state_no_api_key_auth(self):
        text = (self.catalog["description"] + " " + " ".join(n["text"] for n in self.catalog["notes"])).lower()
        self.assertIn("ignores api keys", text)
        self.assertNotIn("requires a key", text)
        self.assertIn("48GB RAM", self.readme)
        self.assertNotIn("32GB RAM + Strix Halo GPU |", self.readme.splitlines()[86] if len(self.readme.splitlines()) > 86 else "")

    def test_ct_completion_note_states_no_key_generated(self):
        self.assertIn("ignores API keys", self.ct)
        self.assertNotIn("gufo.creds", self.ct)
        self.assertNotIn("--api-key", self.ct)


if __name__ == "__main__":
    unittest.main()

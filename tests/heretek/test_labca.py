#!/usr/bin/env python3
"""Regression tests for LabCA LXC installer (issue #63).

1. The .deb asset (labca-gui_*.deb) is only the GUI component of the
   multi-container compose stack; the installer must deploy the pinned
   upstream docker-compose.yml (v26.04) with SHA-256 verification, not a
   standalone .deb-only server.
2. LABCA_FQDN is required upstream (IP-only refuses): the installer must
   prompt / take var_labca_fqdn, validate it, write /opt/labca/.env with
   LABCA_FQDN + pinned LABCA_IMAGE_VERSION, and pass --env-file to compose.
3. Update path must propagate failures (no swallowed `|| true`), the stub
   updater helper must be executable, and the frontend interface_port must
   be 443 (nginx https), not the internal GUI port 3000.
4. CodeRabbit threads on PR #729:
   - Installer bootstrap header: the Heretek COMMUNITY_SCRIPTS_URL default
     must be present like every Heretek install script, while the guest
     initialization contract (host-exported FUNCTIONS_FILE_PATH sourced via
     /dev/stdin) stays intact. ct-style core/build.func loads must NOT be
     copied into the guest script: on the host they would re-run the whole
     container-creation flow inside the container.
   - Docker must be installed through setup_docker (official Docker apt
     repository) before any `docker compose` use; apt-get install docker-ce
     without the repository fails on a fresh Debian 13 container.
   - An IP address is not a recoverable FQDN fallback: upstream saves the
     first value in persistent config.json (ldata volume) and get_fqdn()
     keeps the saved value, so editing .env alone never fixes an IP
     install. The installer must require a DNS name (with a dot) before
     persistent configuration exists, and the failure guidance must name
     the config.json recovery step.
   - Individual DNS labels must be validated before saving the FQDN
     (a second PR #729 round): ca..example.com has an empty label and
     previously passed every check, and the saved value then wins over
     later .env edits. The recovery file is config.json at the ROOT of
     the labca_ldata volume (container path /opt/labca/data/config.json),
     not data/config.json inside that volume.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "labca.json"
INSTALL_PATH = REPO_ROOT / "install" / "labca-install.sh"
CT_PATH = REPO_ROOT / "ct" / "labca.sh"


class LabcaMetadataTests(unittest.TestCase):
    def test_interface_port_is_443_https(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(
            data["interface_port"],
            443,
            "LabCA is served by nginx on 443; frontend must point at https",
        )

    def test_resources_match_ct_defaults(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["cpu"], 2)
        self.assertEqual(resources["ram"], 4096)
        self.assertEqual(resources["hdd"], 16)
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")


class LabcaStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")
        cls.ct = CT_PATH.read_text(encoding="utf-8")

    def test_pinned_compose_with_sha256_verification(self):
        self.assertIn('LABCA_TAG="v26.04"', self.install)
        self.assertIn("build/docker-compose.yml", self.install)
        self.assertRegex(self.install, r"sha256sum -c")
        self.assertIn("--remove-on-error", self.install)

    def test_fqdn_prompt_validation_and_env(self):
        self.assertIn("var_labca_fqdn", self.install)
        self.assertIn("LABCA_FQDN=${LABCA_FQDN}", self.install)
        self.assertIn("LABCA_IMAGE_VERSION=${LABCA_VERSION}", self.install)
        self.assertIn("--env-file", self.install)

    def test_no_standalone_deb_install_claim(self):
        # The .deb is the GUI binary for its image; the installer must not
        # present dpkg -i labca-gui.deb as the whole server.
        self.assertNotIn("dpkg -i", self.install)

    def test_update_failure_not_swallowed(self):
        for line in self.install.splitlines():
            if "docker compose pull" in line:
                self.assertNotIn("|| true", line, line.strip())
        self.assertRegex(
            self.ct,
            r"if !\s+/opt/labca/labca-update\.src",
            "ct update_script must guard the updater so failure exits non-zero",
        )

    def test_first_three_lines_fixed(self):
        lines = self.ct.splitlines()
        self.assertEqual(
            lines[1],
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
        )
        self.assertIn("/core/build.func", lines[2])
        self.assertIn("community-scripts/core", lines[4])

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        # Heretek install scripts carry the repo URL default in the header
        # block (before the source line), so the guest script identifies
        # its repository; the host-exported FUNCTIONS_FILE_PATH source must
        # stay. ct-style build.func loads would re-run container creation
        # inside the guest and must not appear here.
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)

    def test_docker_installed_via_official_repo_helper(self):
        # docker-ce/docker-ce-cli/containerd.io/docker-compose-plugin only
        # exist in Docker's apt repository; setup_docker configures it
        # (and installs the packages itself, so the installer must not ask
        # apt-get for them directly).
        self.assertRegex(self.install, r"(?m)^setup_docker$")
        for pkg in (
            "docker-ce",
            "docker-ce-cli",
            "containerd.io",
            "docker-compose-plugin",
        ):
            self.assertNotRegex(
                self.install,
                rf"(?m)^\s+{re.escape(pkg)}\s*\\?$",
                f"{pkg} must come from setup_docker, not a bare apt-get list",
            )
        deps = self.install.index('msg_info "Installing Dependencies"')
        docker = self.install.index("\nsetup_docker\n")
        compose = self.install.index("docker compose")
        self.assertLess(deps, docker)
        self.assertLess(docker, compose)

    def test_fqdn_requires_dot_is_not_an_ip(self):
        # Upstream has_domain() requires a dot; an IP fallback is persisted
        # into config.json and cannot be fixed by editing .env alone. The
        # installer must refuse IP / dot-less values instead of warning.
        self.assertNotIn('LABCA_FQDN="${IP:-', self.install)
        self.assertIn(
            "msg_error \"Invalid FQDN '${LABCA_FQDN}': a DNS name containing a dot is required",
            self.install,
        )

    def test_fqdn_recovery_names_config_json(self):
        # For installs that already saved an IP into config.json, the
        # documented recovery must also fix the saved value in the ldata
        # volume; editing .env alone leaves LabCA on the IP.
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("config.json", notes)
        self.assertIn("ldata", notes)
        # The file sits at the volume root (container /opt/labca/data/
        # config.json), not at data/config.json inside the volume.
        self.assertIn("config.json at the root of the labca_ldata volume", notes)
        self.assertIn("/opt/labca/data/config.json", notes)
        self.assertNotIn("data/config.json in the labca_ldata", notes)
        self.assertNotIn("data/config.json inside the labca_ldata", notes)
        self.assertNotIn("edit data/config.json", self.install)
        self.assertIn(
            "config.json at the root of the labca_ldata volume (/opt/labca/data/config.json in the control container",
            self.install,
        )


def extract_fqdn_block(install_text: str) -> str:
    start = install_text.index('LABCA_FQDN="${var_labca_fqdn:-}"')
    end = install_text.index('msg_info "Installing LabCA')
    return install_text[start:end]


class LabcaFqdnBlockTests(unittest.TestCase):
    """Run the installer FQDN block against fake prompts/IPs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        preamble = (
            "#!/usr/bin/env bash\n"
            'msg_warn() { echo "WARN $*" >&2; }\n'
            'msg_error() { echo "ERROR $*" >&2; }\n'
            'msg_info() { echo "INFO $*" >&2; }\n'
            'LABCA_DIR="/opt/labca"\n'
            'TAB3="  "\n'
        )
        block = extract_fqdn_block(INSTALL_PATH.read_text(encoding="utf-8"))
        self.script = root / "fqdn.sh"
        self.script.write_text(
            preamble + block + "\nprintf 'FQDN=%s\\n' \"$LABCA_FQDN\"\n",
            encoding="utf-8",
        )

    def run_block(self, stdin_text="", **env_extra):
        env = dict(os.environ)
        for key in ("IP", "var_labca_fqdn"):
            env.pop(key, None)
        env.update(env_extra)
        return subprocess.run(
            ["bash", str(self.script)],
            input=stdin_text,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def last_fqdn(self, result):
        lines = [ln for ln in result.stdout.splitlines() if ln.startswith("FQDN=")]
        self.assertTrue(lines, result.stderr)
        return lines[-1][len("FQDN=") :]

    def test_prompted_dns_name_accepted(self):
        result = self.run_block("ca.example.com\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_fqdn(result), "ca.example.com")

    def test_var_dns_name_accepted_without_prompt(self):
        result = self.run_block("", var_labca_fqdn="ca.lab.example.org")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_fqdn(result), "ca.lab.example.org")

    def test_ip_is_refused(self):
        result = self.run_block("", var_labca_fqdn="192.0.2.10")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("config.json", result.stderr)

    def test_dotless_name_is_refused(self):
        result = self.run_block("", var_labca_fqdn="myca")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("config.json", result.stderr)

    def test_empty_answer_is_refused_not_ip_fallback(self):
        result = self.run_block("", IP="192.0.2.10")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("config.json", result.stderr)

    def test_empty_label_is_refused(self):
        # ca..example.com passed the pre-fix checks and upstream then
        # persisted it into config.json, winning over later .env edits.
        result = self.run_block("", var_labca_fqdn="ca..example.com")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("config.json", result.stderr)

    def test_leading_and_trailing_dot_are_refused(self):
        for value in (".ca.example.com", "ca.example.com."):
            result = self.run_block("", var_labca_fqdn=value)
            self.assertNotEqual(result.returncode, 0, value)

    def test_hyphen_edge_labels_are_refused(self):
        for value in ("-ca.example.com", "ca-.example.com", "ca.-example.com"):
            result = self.run_block("", var_labca_fqdn=value)
            self.assertNotEqual(result.returncode, 0, value)

    def test_63_char_label_accepted_64_refused(self):
        ok = "a" * 63 + ".example.com"
        result = self.run_block("", var_labca_fqdn=ok)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.last_fqdn(result), ok)
        too_long = "a" * 64 + ".example.com"
        result = self.run_block("", var_labca_fqdn=too_long)
        self.assertNotEqual(result.returncode, 0)

    def test_total_length_over_253_refused(self):
        value = ".".join(["a" * 63] * 4 + ["com"])  # 63*4+3+4 dots = 259
        self.assertGreater(len(value), 253)
        result = self.run_block("", var_labca_fqdn=value)
        self.assertNotEqual(result.returncode, 0)

    def test_underscore_label_is_refused(self):
        result = self.run_block("", var_labca_fqdn="ca_1.example.com")
        self.assertNotEqual(result.returncode, 0)

    def test_hyphenated_and_numeric_labels_accepted(self):
        for value in ("ca-1.example.com", "123.example.com", "a.example.co"):
            result = self.run_block("", var_labca_fqdn=value)
            self.assertEqual(result.returncode, 0, value + ": " + result.stderr)
            self.assertEqual(self.last_fqdn(result), value)


if __name__ == "__main__":
    unittest.main()

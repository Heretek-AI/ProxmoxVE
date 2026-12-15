#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #726 (AgentsView).

1. Update must download, SHA-256-verify and stage the release before
   stopping the service; a rejected update must leave the running
   installation untouched, and a failure after the stop must restart the
   existing service instead of leaving it stopped.
2. The bearer token must never be entered over plaintext HTTP: the
   service binds 127.0.0.1 only, the completion banner and catalog notes
   give the encrypted SSH-tunnel / HTTPS-proxy path (covering LAN, not
   only internet exposure), and the frontend must not render a plain
   http://<ip>:8080 URL (interface_port null).
3. The catalog OS name must be the editor's "Debian", while the shell
   script keeps var_os="debian".
4. Installer bootstrap: the Heretek COMMUNITY_SCRIPTS_URL default must
   be present like every Heretek install script, while the guest
   initialization contract (host-exported FUNCTIONS_FILE_PATH sourced
   via /dev/stdin) stays intact. ct-style core/build.func loads must NOT
   be copied into the guest script: on the host they would re-run the
   whole container-creation flow inside the container (same contract as
   PR #729's LabCA fix).
5. The printed SSH tunnel assumed root SSH access, but a default
    container is created with SSH=no (misc/build.func SSH=${var_ssh:-no})
    and no authorized key, so the tunnel fails. The banner and catalog
    must state the SSH=yes + supplied-key prerequisite, keeping the
    loopback bind. No Proxmox-host tunnel alternative may be printed:
    forwarding host->container-IP is refused because the service binds
    the container's loopback only (--host 127.0.0.1).
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "agentsview.json"
INSTALL_PATH = REPO_ROOT / "install" / "agentsview-install.sh"
CT_PATH = REPO_ROOT / "ct" / "agentsview.sh"


class AgentsviewMetadataTests(unittest.TestCase):
    def test_os_name_is_editor_debian(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        resources = data["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")

    def test_interface_port_null_no_plain_http_url(self):
        # The service binds loopback only; a non-null port would render
        # http://<ip>:8080, sending the token over plaintext HTTP.
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        self.assertIsNone(data["interface_port"])

    def test_notes_cover_encrypted_access_and_lan(self):
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(n.get("text", "") for n in data.get("notes", []))
        self.assertIn("127.0.0.1:8080", notes)
        self.assertIn("ssh -L 8080:127.0.0.1:8080", notes)
        self.assertIn("LAN", notes)
        self.assertIn("HTTPS", notes)
        self.assertIn("SSH=yes", notes)
        self.assertIn("authorized key", notes)
        self.assertIn("SSH=no", notes)
        self.assertNotIn("binds 0.0.0.0:8080", notes)
        # The service binds container loopback only, so a host-side
        # forward to the container IP would be refused — never print it.
        self.assertNotIn("root@<proxmox-host>", notes)


class AgentsviewStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ct = CT_PATH.read_text(encoding="utf-8")
        cls.install = INSTALL_PATH.read_text(encoding="utf-8")

    def test_ct_keeps_lowercase_var_os(self):
        self.assertIn('var_os="${var_os:-debian}"', self.ct)

    def test_update_verifies_before_stopping_service(self):
        # Order: download + checksum + staged extract all precede the stop.
        stop = self.ct.index("systemctl stop agentsview")
        download = self.ct.index("agentsview_${LATEST_RELEASE#v}")
        verify = self.ct.index("sha256sum -c --quiet")
        stage = self.ct.index('tar -xzf "$AGENTS_TARBALL" -C "$AGENTS_STAGE_DIR"')
        self.assertLess(download, stop)
        self.assertLess(verify, stop)
        self.assertLess(stage, stop)

    def test_update_restarts_service_if_swap_fails(self):
        swap = self.ct.index('mv "$AGENTS_STAGE_DIR/agentsview"')
        restart = self.ct.index("systemctl start agentsview", swap)
        self.assertLess(swap, restart)
        guard = self.ct[swap:restart]
        self.assertIn("|| {", guard)
        self.assertIn("systemctl start agentsview || true", self.ct[swap : swap + 400])

    def test_banner_gives_encrypted_access_not_plain_url(self):
        banner = self.ct[self.ct.index('msg_ok "Completed Successfully!') :]
        self.assertIn("ssh -L 8080:127.0.0.1:8080", banner)
        self.assertIn("HTTPS reverse proxy", banner)
        self.assertIn("never enter the token over plaintext HTTP on the LAN", banner)
        self.assertIn("SSH tunnel prerequisite", banner)
        self.assertIn("SSH enabled (SSH=yes)", banner)
        self.assertIn("authorized key", banner)
        self.assertIn("Default installs (SSH=no, no key)", banner)
        self.assertNotIn("root@<proxmox-host>", banner)
        self.assertNotIn("8080:${IP}:8080", banner)
        # The pre-fix banner printed http://<ip>:8080 as the access URL.
        self.assertNotIn("printf '%s%s%shttp://%s:8080", banner)

    def test_installer_binds_loopback_only(self):
        self.assertIn('host = "127.0.0.1"', self.install)
        self.assertIn("--host 127.0.0.1 --port 8080 --require-auth", self.install)
        self.assertNotIn("0.0.0.0", self.install)

    def test_installer_bootstrap_header_keeps_guest_contract(self):
        self.assertIn(
            'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"',
            self.install,
        )
        header = self.install.split("source /dev/stdin", 1)[0]
        self.assertIn("COMMUNITY_SCRIPTS_URL", header)
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn('source "$_cs_boot"', self.install)
        self.assertNotIn("core/build.func", self.install)


if __name__ == "__main__":
    unittest.main()

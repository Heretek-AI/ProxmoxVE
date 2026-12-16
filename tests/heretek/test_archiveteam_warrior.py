#!/usr/bin/env python3
"""Static contract tests for the ArchiveTeam Warrior VM installer (issue #304).

The homebrew-tap assessment (Heretek-AI/homebrew-tap PR #220,
docs/archiveteam-warrior-assessment.md) proved a tap formula cannot ship
ArchiveTeam Warrior: the official artifact is a VM disk image, and the
container-only form hardcodes port 8001 and /home/warrior paths while its
grab scripts run runtime-downloaded code that must stay isolated
container-in-VM. The supported shape is the official Warrior 4 qcow2
appliance imported into Proxmox. These tests pin that shape without a
Proxmox host, root, or network:

- The appliance archive is pinned (version, URL, SHA-256, exact size)
  and verified through vm_fetch_image before any import.
- The operator-supplied WARRIOR_DOWNLOADER value is validated (and only
  ever echoed as a first-boot web UI step, never injected), and refused
  values fail closed before the download.
- The appliance disk is imported as scsi0 boot and its fixed virtual
  size is never resized.
- x86_64-only gating and the clean-network precondition (no VPN/proxy,
  unimpeded Quad9 DNS) are documented in the script and catalog JSON.
- install/archiveteam-warrior-install.sh stays a never-executed
  in-guest reference, following the FUNCTIONS_FILE_PATH contract.
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
VM_SCRIPT = REPO_ROOT / "vm" / "archiveteam-warrior.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "archiveteam-warrior-install.sh"
CATALOG_JSON = REPO_ROOT / "frontend" / "public" / "json" / "archiveteam-warrior.json"

WARRIOR_VERSION = "4.2.0"
WARRIOR_ARCHIVE = "archiveteam-warrior-v4.2-20251022-204656.qcow2.gz"
WARRIOR_SHA256 = "16b0cad47a0cdff099081d5d159c8aaf83a661c27c531600ceaf4898fff60e21"
WARRIOR_BYTES = "169287489"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class TestArchiveTeamWarriorVm(unittest.TestCase):
    def setUp(self) -> None:
        self.vm = read(VM_SCRIPT)
        self.inst = read(INSTALL_SCRIPT)

    def _index_of_first(self, lines: list[str], needle: str) -> int:
        for position, text in enumerate(lines):
            if needle in text:
                return position
        self.fail(f"no line containing {needle!r}")
        return -1

    def test_scripts_parse_and_vm_header_order(self) -> None:
        syntax_failures: list[str] = []
        for candidate in (VM_SCRIPT, INSTALL_SCRIPT):
            checked = subprocess.run(
                ["bash", "-n", str(candidate)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            if checked.returncode != 0:
                syntax_failures.append(f"{candidate}: {checked.stderr}")
        self.assertEqual(syntax_failures, [])
        header = self.vm.splitlines()
        self.assertTrue("bash" in header[0] and header[0].startswith("#!"), header[0])
        self.assertEqual(header[1], "")
        self.assertTrue(header[2].startswith("# Author: BillyOutlast"), header[2])
        comm = self._index_of_first(header, "COMMUNITY_SCRIPTS_URL=")
        core = self._index_of_first(header, "source <(curl")
        self.assertIn("Heretek-AI/ProxmoxVE", header[comm])
        self.assertLess(comm, core)

    def test_webui_addresses_carry_no_cleartext_scheme_literal(self) -> None:
        # The appliance serves plain HTTP only (no TLS listener), so the
        # probe and operator addresses are scheme-less host:port (curl
        # defaults to HTTP) with the plain-HTTP warning kept in prose.
        for script_text in (self.vm, self.inst):
            self.assertNotIn("http://", script_text)
        self.assertIn('"${VM_IP}:8001/"', self.vm)
        self.assertIn("<VM-IP>:8001 (plain HTTP)", self.vm)
        self.assertIn("<VM-IP>:8001 (plain HTTP;", self.inst)

    def test_appliance_artifact_is_pinned_and_verified(self) -> None:
        self.assertIn(f'WARRIOR_VERSION="{WARRIOR_VERSION}"', self.vm)
        self.assertIn(
            "https://github.com/ArchiveTeam/warrior4-vm/releases/download/"
            "v${WARRIOR_VERSION}/${WARRIOR_ARCHIVE}",
            self.vm,
        )
        self.assertIn(f'WARRIOR_ARCHIVE="{WARRIOR_ARCHIVE}"', self.vm)
        self.assertIn(f'WARRIOR_ARCHIVE_SHA256="{WARRIOR_SHA256}"', self.vm)
        self.assertIn(f'WARRIOR_ARCHIVE_BYTES="{WARRIOR_BYTES}"', self.vm)
        self.assertIn("--exact-bytes", self.vm)
        self.assertIn(
            'vm_fetch_image "$URL" "$CACHE_FILE" --cache '
            '--exact-bytes "$WARRIOR_ARCHIVE_BYTES" --sha256 "$WARRIOR_ARCHIVE_SHA256"',
            self.vm,
        )

    def test_downloader_name_validated_before_download(self) -> None:
        self.assertIn('DOWNLOADER="${WARRIOR_DOWNLOADER:-}"', self.vm)
        self.assertIn("check_downloader_name", self.vm)
        check_at = self.vm.index("check_downloader_name\n")
        fetch_at = self.vm.index("vm_fetch_image")
        self.assertLess(check_at, fetch_at)

    def test_appliance_disk_imported_without_resize(self) -> None:
        self.assertEqual(
            len(re.findall(r"^\s*vm_import_disk ", self.vm, re.MULTILINE)), 1
        )
        self.assertIn("--scsi0", self.vm)
        self.assertIn("--boot order=scsi0", self.vm)
        self.assertNotIn("vm_resize_disk", self.vm)

    def test_x86_64_gate_before_download(self) -> None:
        self.assertIn("vm_require_arch amd64", self.vm)
        arch_at = self.vm.index("vm_require_arch amd64")
        fetch_at = self.vm.index("vm_fetch_image")
        self.assertLess(arch_at, fetch_at)

    def test_clean_network_precondition_documented(self) -> None:
        for needle in ("Quad9", "9.9.9.9", "VPN", "proxy", "8001"):
            self.assertIn(needle, self.vm)

    def test_guest_install_is_reference_only(self) -> None:
        default_at = self.inst.index('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-')
        load_at = self.inst.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, load_at)
        self.assertNotIn("vm_fetch_image", self.inst)
        self.assertNotIn("qm create", self.inst)
        self.assertIn("archiveteam-warrior", self.inst)


class TestArchiveTeamWarriorCatalog(unittest.TestCase):
    def setUp(self) -> None:
        self.data = json.loads(read(CATALOG_JSON))
        self.vm = read(VM_SCRIPT)

    def test_catalog_identity(self) -> None:
        self.assertEqual(self.data["slug"], "archiveteam-warrior")
        self.assertEqual(self.data["type"], "vm")
        self.assertEqual(self.data["interface_port"], 8001)
        self.assertFalse(self.data["privileged"])

    def test_resources_match_script_defaults(self) -> None:
        method = self.data["install_methods"][0]
        self.assertEqual(method["script"], "vm/archiveteam-warrior.sh")
        self.assertTrue((REPO_ROOT / method["script"]).exists())

        def vm_resource(var: str) -> int | None:
            m = re.search(rf'^\s*{var}="(\d+)G?"', self.vm, re.MULTILINE)
            return int(m.group(1)) if m else None

        resources = method["resources"]
        self.assertEqual(resources["cpu"], vm_resource("CORE_COUNT"))
        self.assertEqual(resources["ram"], vm_resource("RAM_SIZE"))
        self.assertEqual(resources["hdd"], vm_resource("DISK_SIZE"))
        self.assertEqual(resources["os"], "Alpine")
        self.assertEqual(resources["version"], WARRIOR_VERSION)

    def test_notes_document_network_downloader_and_e2e_waiver(self) -> None:
        text = " ".join(note["text"] for note in self.data["notes"])
        for needle in (
            "Quad9",
            "9.9.9.9",
            "WARRIOR_DOWNLOADER",
            "8001",
            "E2E waiver",
            WARRIOR_SHA256,
        ):
            self.assertIn(needle, text)


if __name__ == "__main__":
    unittest.main()

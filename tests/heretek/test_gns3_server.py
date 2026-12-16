#!/usr/bin/env python3
"""Static contract tests for the GNS3 Server VM installer (issue #258).

The homebrew-tap assessment (Heretek-AI/homebrew-tap PR #196,
docs/gns3-server-assessment.md) proved a tap formula cannot ship GNS3
Server: ubridge needs root/setuid/CAP_NET_RAW, QEMU nodes need /dev/kvm,
and the API/console/VNC/UDP ranges are LAN-facing. The supported shape
is the official GNS3 VM KVM appliance imported into Proxmox. These
tests pin that shape without a Proxmox host, root, or network:

- The appliance archive is pinned (version, URL, SHA-256, exact size)
  and verified through vm_fetch_image before any import.
- The host nested-virtualization check fails closed before the
  download, with an explicit operator override only.
- Both appliance disks are imported (scsi0 boot, scsi1 data) and the
  fixed virtual disk sizes are never resized.
- The guest CPU is host passthrough (portable models cannot nest),
  and the unauthenticated-by-default API plus the operator firewall
  port ranges are documented in the script and the catalog JSON.
- install/gns3-server-install.sh stays a never-executed in-guest
  reference, following the FUNCTIONS_FILE_PATH contract.
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
VM_SCRIPT = REPO_ROOT / "vm" / "gns3-server.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "gns3-server-install.sh"
CATALOG_JSON = REPO_ROOT / "frontend" / "public" / "json" / "gns3-server.json"

GNS3_VERSION = "2.2.63"
GNS3_ARCHIVE = f"GNS3.VM.KVM.{GNS3_VERSION}.tar.xz"
GNS3_SHA256 = "621e96da9b675374f079fbd80c2a21fbaabb38fea18aef638cc213a6b5f9b964"
GNS3_BYTES = "688128744"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class TestGns3ServerVm(unittest.TestCase):
    def setUp(self) -> None:
        self.vm = read(VM_SCRIPT)
        self.inst = read(INSTALL_SCRIPT)

    def test_bash_syntax(self) -> None:
        for path in (VM_SCRIPT, INSTALL_SCRIPT):
            proc = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(proc.returncode, 0, f"{path}: {proc.stderr}")

    def test_vm_header_variant(self) -> None:
        lines = self.vm.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertEqual(lines[1], "")
        self.assertTrue(lines[2].startswith("# Author: BillyOutlast"))
        comm = next(
            i
            for i, line in enumerate(lines)
            if line.startswith("COMMUNITY_SCRIPTS_URL=")
        )
        core_src = next(i for i, line in enumerate(lines) if "source <(curl" in line)
        self.assertIn("Heretek-AI/ProxmoxVE", lines[comm])
        self.assertLess(comm, core_src)

    def test_appliance_artifact_is_pinned_and_verified(self) -> None:
        self.assertIn(f'GNS3_VERSION="{GNS3_VERSION}"', self.vm)
        self.assertIn(
            "https://github.com/GNS3/gns3-gui/releases/download/"
            "v${GNS3_VERSION}/GNS3.VM.KVM.${GNS3_VERSION}.tar.xz",
            self.vm,
        )
        self.assertIn(f'GNS3_ARCHIVE_SHA256="{GNS3_SHA256}"', self.vm)
        self.assertIn(f'GNS3_ARCHIVE_BYTES="{GNS3_BYTES}"', self.vm)
        self.assertIn("--exact-bytes", self.vm)
        self.assertIn('--sha256 "$GNS3_ARCHIVE_SHA256"', self.vm)
        self.assertIn(
            'vm_fetch_image "$URL" "$CACHE_FILE" --cache '
            '--exact-bytes "$GNS3_ARCHIVE_BYTES" --sha256 "$GNS3_ARCHIVE_SHA256"',
            self.vm,
        )

    def test_nested_virtualization_check_fails_closed_before_download(self) -> None:
        self.assertIn("/sys/module/kvm_intel/parameters/nested", self.vm)
        self.assertIn("/sys/module/kvm_amd/parameters/nested", self.vm)
        self.assertIn("GNS3_ALLOW_NO_NESTED_VIRT", self.vm)
        self.assertIn("check_nested_virtualization", self.vm)
        check_at = self.vm.index("check_nested_virtualization\n")
        fetch_at = self.vm.index("vm_fetch_image")
        self.assertLess(check_at, fetch_at)

    def test_both_appliance_disks_imported_without_resize(self) -> None:
        self.assertEqual(
            len(re.findall(r"^\s*vm_import_disk ", self.vm, re.MULTILINE)), 2
        )
        self.assertIn("gns3vm-disk1.qcow2", self.vm)
        self.assertIn("gns3vm-disk2.qcow2", self.vm)
        self.assertIn("--scsi1", self.vm)
        self.assertIn("--boot order=scsi0", self.vm)
        self.assertNotIn("vm_resize_disk", self.vm)

    def test_host_cpu_passthrough_is_fixed(self) -> None:
        self.assertIn('CPU_TYPE="host"', self.vm)
        self.assertIn('-cpu "$CPU_TYPE"', self.vm)
        self.assertNotIn("vm_prompt_cpu_model", self.vm)

    def test_auth_warning_and_port_ranges_documented(self) -> None:
        for needle in (
            "auth = True",
            "gns3_server.conf",
            "3080",
            "5000-10000",
            "5900-10000",
            "20000-30000",
        ):
            self.assertIn(needle, self.vm)

    def test_guest_install_is_reference_only(self) -> None:
        default_at = self.inst.index('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-')
        load_at = self.inst.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, load_at)
        self.assertNotIn("vm_fetch_image", self.inst)
        self.assertNotIn("qm create", self.inst)
        self.assertIn("gns3-server", self.inst)


class TestGns3ServerCatalog(unittest.TestCase):
    def setUp(self) -> None:
        self.data = json.loads(read(CATALOG_JSON))
        self.vm = read(VM_SCRIPT)

    def test_catalog_identity(self) -> None:
        self.assertEqual(self.data["slug"], "gns3-server")
        self.assertEqual(self.data["type"], "vm")
        self.assertEqual(self.data["interface_port"], 3080)
        self.assertFalse(self.data["privileged"])

    def test_resources_match_script_defaults(self) -> None:
        method = self.data["install_methods"][0]
        self.assertEqual(method["script"], "vm/gns3-server.sh")
        self.assertTrue((REPO_ROOT / method["script"]).exists())

        def vm_resource(var: str) -> int | None:
            m = re.search(rf'^\s*{var}="(\d+)G?"', self.vm, re.MULTILINE)
            return int(m.group(1)) if m else None

        resources = method["resources"]
        self.assertEqual(resources["cpu"], vm_resource("CORE_COUNT"))
        self.assertEqual(resources["ram"], vm_resource("RAM_SIZE"))
        self.assertEqual(resources["hdd"], vm_resource("DISK_SIZE"))
        self.assertEqual(resources["os"], "Ubuntu")
        self.assertEqual(resources["version"], GNS3_VERSION)

    def test_notes_document_auth_ports_and_e2e_waiver(self) -> None:
        text = " ".join(note["text"] for note in self.data["notes"])
        for needle in (
            "auth = True",
            "gns3_server.conf",
            "5000-10000",
            "20000-30000",
            "nested",
            "E2E waiver",
            GNS3_SHA256,
        ):
            self.assertIn(needle, text)


if __name__ == "__main__":
    unittest.main()

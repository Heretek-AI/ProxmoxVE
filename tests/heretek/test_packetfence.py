#!/usr/bin/env python3
"""Static contract tests for the PacketFence VM installer (issue #620)
and the CodeRabbit remediation round on PR #852.

Pin without a Proxmox host, root, or network:

- Guest installer keeps the COMMUNITY_SCRIPTS_URL default before the
  FUNCTIONS_FILE_PATH load.
- Second-NIC examples use Proxmox trunks= (semicolon VLAN list) with a
  VLAN-aware bridge prerequisite, not a single tag=.
- The launcher EXIT trap removes customize_vm_image's WORK_FILE on
  every exit path before chaining core cleanup (which only removes
  TEMP_DIR), preserving the exit code.
- SIGINT/SIGTERM traps exit nonzero (130/143) after reporting, so
  provisioning cannot continue after termination.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
PF_VM = REPO_ROOT / "vm" / "packetfence-vm.sh"
PF_INSTALL = REPO_ROOT / "install" / "packetfence-install.sh"
PF_JSON = REPO_ROOT / "frontend" / "public" / "json" / "packetfence-vm.json"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class TestPacketFenceCr852(unittest.TestCase):
    def setUp(self) -> None:
        self.vm = read(PF_VM)
        self.inst = read(PF_INSTALL)

    def test_bash_syntax(self) -> None:
        for path in (PF_VM, PF_INSTALL):
            proc = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(proc.returncode, 0, f"{path}: {proc.stderr}")

    def test_guest_url_default_before_functions_load(self) -> None:
        default_at = self.inst.index('COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-')
        load_at = self.inst.index('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"')
        self.assertLess(default_at, load_at)

    def test_second_nic_example_uses_trunks(self) -> None:
        self.assertIn(
            "virtio,bridge=vmbr0,trunks=<registration-vlan>;<isolation-vlan>",
            self.vm,
        )
        self.assertNotIn("tag=<trunk-vlan>", self.vm)
        self.assertIn("VLAN-aware", self.vm)

    def test_exit_trap_removes_work_file_then_chains_cleanup(self) -> None:
        self.assertIn("trap packetfence_cleanup EXIT", self.vm)
        wrapper_at = self.vm.index("packetfence_cleanup() {")
        rm_at = self.vm.index('rm -f "${WORK_FILE}"', wrapper_at)
        chain_at = self.vm.index("cleanup", rm_at)
        self.assertLess(rm_at, chain_at)
        self.assertNotIn("trap cleanup EXIT", self.vm)

    def test_signal_traps_exit_nonzero(self) -> None:
        self.assertIn(
            """trap 'post_update_to_api "failed" "INTERRUPTED" || true; exit 130' SIGINT""",
            self.vm,
        )
        self.assertIn(
            """trap 'post_update_to_api "failed" "TERMINATED" || true; exit 143' SIGTERM""",
            self.vm,
        )

    def test_vm_only_shape_kept(self) -> None:
        self.assertIn('OS_TYPE="debian"', self.vm)
        self.assertIn("customize_vm_image", self.vm)


class TestPacketFenceFrontendJsonCr852(unittest.TestCase):
    def test_second_nic_note_uses_trunks_and_vlan_aware_bridge(self) -> None:
        data = json.loads(read(PF_JSON))
        text = " ".join(n["text"] for n in data["notes"])
        self.assertIn("trunks=<registration-vlan>;<isolation-vlan>", text)
        self.assertNotIn("tag=<trunk-vlan>", text)
        self.assertIn("VLAN-aware", text)


if __name__ == "__main__":
    unittest.main()

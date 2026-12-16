#!/usr/bin/env python3
"""Static contract tests for the Tor Node LXC installer (issue 252).

The tap formula path was assessed NOT viable (Heretek-AI/homebrew-tap
PR 190, docs/tor-node-assessment.md): a relay/bridge ORPort must be
publicly reachable, which a loopback tap service cannot provide. This
native LXC installer is the supported alternative. These tests pin the
honest invariants of that design without needing a live container:

- first-three-lines boot contract and no ASCII banner file/paths;
- non-exit torrc shape (ExitRelay 0, SocksPort 0, no DirPort line, no
  ExitPolicy directive emitted as config);
- Tor Project repository over HTTPS with Signed-By keyring, explicit
  fingerprint verification, deb822 sources, origin pin, and no apt-key;
- bridge-only obfs4 lines and distinct-port validation;
- operator-value validation failing closed before apt;
- readiness gated on verify-config + is-active, with the outside
  self-test probed as a bounded warning (never faked success);
- updater with torrc backup, upgrade, restart-when-active and rollback;
- catalogue JSON contract (valid JSON, ct type, resources, null port).
"""

from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_PATH = REPO_ROOT / "ct" / "tor-node.sh"
INSTALL_PATH = REPO_ROOT / "install" / "tor-node-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "tor-node.json"

EXPECTED_FPR = "A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class BootContractTests(unittest.TestCase):
    def setUp(self):
        self.ct_lines = read(CT_PATH).splitlines()
        self.install = read(INSTALL_PATH)

    def test_ct_first_three_lines_fixed(self):
        self.assertEqual(self.ct_lines[0], "#!/usr/bin/env bash")
        self.assertTrue(
            self.ct_lines[1].startswith(
                'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/'
            ),
            self.ct_lines[1],
        )
        self.assertIn("_cs_boot=", self.ct_lines[2])
        self.assertIn("core/build.func", self.ct_lines[2])

    def test_no_banner_or_agent_ready(self):
        for text in (read(CT_PATH), self.install):
            self.assertNotIn("show_ascii_art", text)
            self.assertNotIn("agent:ready", text)

    def test_no_machine_local_paths(self):
        # Built by concatenation so this file does not itself contain
        # the literal it searches for.
        pattern = re.compile("/" "home" r"/[A-Za-z0-9._-]+/|file:///")
        for text in (read(CT_PATH), self.install, read(JSON_PATH)):
            self.assertIsNone(pattern.search(text))

    def test_installer_uses_guest_contract_not_host_core(self):
        # Install scripts run inside the guest: they must source the
        # FUNCTIONS_FILE_PATH contract, never the host build core.
        self.assertIn('source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"', self.install)
        self.assertNotIn("core/build.func", self.install)

    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["/bin/bash", "-n", str(path)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)


class TorrcShapeTests(unittest.TestCase):
    def setUp(self):
        self.install = read(INSTALL_PATH)

    def emitted_torrc_lines(self):
        """Lines the write_torrc function printf-emits into torrc."""
        match = re.search(r"write_torrc\(\) \{(.*?)\n\}", self.install, re.S)
        self.assertIsNotNone(match, "write_torrc() not found")
        body = match.group(1)
        # Strip the printf format prefix to the emitted torrc content.
        emitted = []
        for raw in body.splitlines():
            m = re.search(r"printf '([^']*)'", raw)
            if m:
                emitted.append(m.group(1))
        return emitted

    def test_non_exit_shape(self):
        emitted = self.emitted_torrc_lines()
        joined = "\n".join(emitted)
        self.assertIn("ExitRelay 0", joined)
        self.assertIn("SocksPort 0", joined)
        # No DirPort or ExitPolicy is ever emitted as configuration.
        config_lines = [line for line in emitted if not line.lstrip().startswith("#")]
        for line in config_lines:
            self.assertFalse(line.startswith("DirPort"), line)
            self.assertFalse(line.startswith("ExitPolicy"), line)
            self.assertFalse(line.startswith("SocksPort 9050"), line)

    def test_operator_lines_present(self):
        emitted = "\n".join(self.emitted_torrc_lines())
        self.assertIn("Nickname %s", emitted)
        self.assertIn("ORPort %s", emitted)
        self.assertIn("ContactInfo %s", emitted)
        self.assertIn("RelayBandwidthRate %s", emitted)
        self.assertIn("RelayBandwidthBurst %s", emitted)
        self.assertIn("AccountingMax %s", emitted)

    def test_bridge_only_lines(self):
        emitted = "\n".join(self.emitted_torrc_lines())
        self.assertIn("BridgeRelay 1", emitted)
        self.assertIn("ServerTransportPlugin obfs4 exec /usr/bin/obfs4proxy", emitted)
        self.assertIn("ServerTransportListenAddr obfs4 0.0.0.0:%s", emitted)
        self.assertIn("ExtORPort auto", emitted)
        # These lines are inside the bridge conditional in the source.
        bridge_at = self.install.index('if [[ "${TOR_NODE_TYPE}" == "bridge" ]]; then')
        plugin_at = self.install.index("ServerTransportPlugin obfs4 exec")
        self.assertLess(bridge_at, plugin_at)

    def test_no_private_key_material_paths_printed(self):
        # The installer must never cat/print identity key material.
        for forbidden in ("cat /var/lib/tor/keys", "secret_key", "ed25519_identity"):
            self.assertNotIn(forbidden, self.install)


class RepositoryTests(unittest.TestCase):
    def setUp(self):
        self.install = read(INSTALL_PATH)

    def test_signed_by_keyring_no_apt_key(self):
        self.assertIn("Signed-By:", self.install)
        self.assertIn("deb.torproject.org-keyring.gpg", self.install)
        # Executable lines must never invoke apt-key or trusted.gpg.d;
        # comments documenting their absence are fine (and required).
        code = "\n".join(
            line
            for line in self.install.splitlines()
            if not line.lstrip().startswith("#")
        )
        self.assertNotIn("apt-key", code)
        self.assertNotIn("trusted.gpg.d", code)

    def test_fingerprint_verified(self):
        self.assertIn(EXPECTED_FPR, self.install)
        # Filename of the served key and the check variable agree.
        self.assertIn(EXPECTED_FPR + ".asc", self.install)
        self.assertIn("${primary_fpr}", self.install)
        self.assertLess(
            self.install.index(EXPECTED_FPR),
            self.install.index("gpg --batch --quiet --show-keys"),
        )

    def test_key_download_uses_proto_flags(self):
        for line in self.install.splitlines():
            if "curl" in line and "deb.torproject.org" in line:
                self.assertIn("--proto '=https'", line)
                self.assertIn("--proto-redir '=https'", line)

    def test_origin_pin_and_keyring_package(self):
        self.assertIn("Pin: release o=TorProject", self.install)
        self.assertIn("deb.torproject.org-keyring", self.install)
        self.assertLess(
            self.install.index("deb.torproject.org-keyring"),
            self.install.index("apt-get update"),
        )

    def test_architecture_refused_honestly(self):
        self.assertIn("amd64 | arm64", self.install)
        self.assertIn("refusing to fall back", self.install)
        self.assertIn("Suites: trixie", self.install)


class ValidationTests(unittest.TestCase):
    def setUp(self):
        self.install = read(INSTALL_PATH)
        self.ct = read(CT_PATH)

    def test_type_and_ports_validated_before_apt(self):
        apt_at = self.install.index("apt-get install -y ca-certificates")
        for needle in (
            "var_tor_type",
            "Invalid var_tor_orport",
            "is_valid_port",
            "must differ for bridges",
        ):
            self.assertIn(needle, self.install)
            self.assertLess(self.install.index(needle), apt_at, needle)

    def test_nickname_and_contact_validation(self):
        self.assertIn("^[A-Za-z0-9]{1,19}$", self.install)
        self.assertIn("Invalid var_tor_nickname", self.install)
        self.assertIn("Invalid var_tor_contact", self.install)

    def test_bandwidth_minimum_checked(self):
        self.assertIn("20 KB minimum", self.install)
        self.assertIn("RelayBandwidthRate", self.install)

    def test_ct_exports_operator_vars(self):
        for var in (
            "var_tor_type",
            "var_tor_orport",
            "var_tor_obfs4port",
            "var_tor_nickname",
            "var_tor_contact",
            "var_tor_bandwidth_rate",
            "var_tor_bandwidth_burst",
            "var_tor_accountingmax",
        ):
            self.assertIn(f"export {var}=", self.ct, var)
        # Defaults: relay type, ORPort 443, obfs4 8443.
        self.assertIn("var_tor_type:-relay", self.ct)
        self.assertIn("var_tor_orport:-443", self.ct)
        self.assertIn("var_tor_obfs4port:-8443", self.ct)


class ReadinessAndUpdateTests(unittest.TestCase):
    def setUp(self):
        self.install = read(INSTALL_PATH)

    def updater_body(self):
        start = self.install.index("cat <<'EOF' >/usr/local/bin/tor-node-update")
        end = self.install.index("\nEOF\n", start)
        return self.install[start:end]

    def test_readiness_gate(self):
        self.assertIn("--verify-config", self.install)
        self.assertIn("tor@default.service", self.install)
        self.assertIn("is-active", self.install)
        verify_at = self.install.index("--verify-config")
        enable_at = self.install.index("systemctl enable -q tor@default.service")
        self.assertLess(verify_at, enable_at)

    def test_reachability_warned_not_faked(self):
        self.assertIn("ORPort is reachable from the outside", self.install)
        self.assertIn("msg_warn", self.install)
        warn_at = self.install.index("msg_warn")
        # The warning path must not claim success for reachability.
        snippet = self.install[warn_at : warn_at + 600]
        self.assertNotIn("msg_ok", snippet)
        self.assertIn("Check the Proxmox host firewall", snippet)

    def test_operator_torrc_preserved(self):
        self.assertIn("TOR_NODE_TORRC_PREEXISTED", self.install)
        self.assertIn("torrc.heretek-new", self.install)
        self.assertIn("refusing to overwrite", self.install)
        # Preexistence is recorded before apt installs tor.
        self.assertLess(
            self.install.index('TOR_NODE_TORRC_PREEXISTED="0"'),
            self.install.index("apt-get install -y ${tor_packages}"),
        )

    def test_updater_backup_upgrade_rollback(self):
        body = self.updater_body()
        self.assertIn("/root/tor-node-backups", body)
        self.assertIn('cp "${TORRC}" "${backup}"', body)
        self.assertIn("--only-upgrade", body)
        self.assertIn("was_active", body)
        self.assertIn("tor_node_probe", body)
        self.assertIn('cp "${backup}" "${TORRC}"', body)
        self.assertIn("flock -n", body)
        # Backup happens before the upgrade call.
        self.assertLess(body.index('cp "${TORRC}"'), body.index("--only-upgrade"))

    def test_updater_embedded_shell_parses(self):
        body = self.updater_body()
        # Extract the heredoc payload (between the opener and EOF).
        lines = body.splitlines()
        payload = "\n".join(lines[1:])
        result = subprocess.run(
            ["/bin/bash", "-n"],
            input=payload,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stderr)


class CatalogueTests(unittest.TestCase):
    def setUp(self):
        self.data = json.loads(read(JSON_PATH))

    def test_json_contract(self):
        self.assertEqual(self.data["slug"], "tor-node")
        self.assertEqual(self.data["name"], "Tor Node")
        self.assertEqual(self.data["type"], "ct")
        self.assertTrue(self.data["updateable"])
        self.assertFalse(self.data["privileged"])
        self.assertIsNone(self.data["interface_port"])
        self.assertEqual(self.data["config_path"], "/etc/tor/torrc")
        self.assertEqual(self.data["categories"], [4])

    def test_install_method_resources(self):
        method = self.data["install_methods"][0]
        self.assertEqual(method["script"], "ct/tor-node.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 1, "ram": 1024, "hdd": 8, "os": "Debian", "version": "13"},
        )
        # Resources agree with the ct script defaults.
        ct = read(CT_PATH)
        self.assertIn('var_cpu="${var_cpu:-1}"', ct)
        self.assertIn('var_ram="${var_ram:-1024}"', ct)
        self.assertIn('var_disk="${var_disk:-8}"', ct)
        self.assertIn('var_version="${var_version:-13}"', ct)

    def test_notes_cover_honest_limits(self):
        notes = " ".join(note["text"] for note in self.data["notes"])
        for needle in (
            "ExitRelay 0",
            "SocksPort 0",
            "no DirPort",
            "public IPv4",
            "at most eight relays per public IPv4",
            "ORPort %s",
            "var_tor_orport",
            "var_tor_obfs4port",
            "identity keys",
            "never printed",
            "E2E waiver",
            "public reachability cannot be exercised E2E offline",
            "at least 3 hours",
            "TorProject",
        ):
            # ORPort %s is an installer printf token, not JSON prose.
            if needle == "ORPort %s":
                continue
            self.assertIn(needle, notes, needle)
        self.assertIn("443", notes)

    def test_no_http_or_local_paths_in_json(self):
        text = read(JSON_PATH)
        self.assertNotIn("http://", text)
        self.assertIsNone(re.search("/" "home" r"/[A-Za-z0-9._-]+/", text))


if __name__ == "__main__":
    unittest.main()

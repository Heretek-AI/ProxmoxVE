"""Regression tests for the ISC Kea DHCP ct/install scripts (#179).

Covers the CR-class contracts for this installer family:

- ct first lines are the fixed Heretek template (repo URL default
  plus the two community-scripts/core loads with strict curl flags);
- NSAPP/var_install are pinned AFTER variables() (APP "Kea DHCP"
  would otherwise derive the wrong slug "keadhcp");
- JSON reports os "Debian" (ct var_os stays lowercase) with
  interface_port null (DHCP/UDP has no web UI) and resources that
  match the ct defaults;
- update_script fetches before it stops anything: apt lists and
  the --download-only upgrade (plus config validation) all happen
  before `systemctl stop`, and the version marker is written only
  after the bounded loopback-API probe passes;
- the installer fingerprint-verifies the ISC Cloudsmith key,
  records pre-existing config BEFORE apt, seeds a config whose
  active JSON has no subnet4 (commented example only), validates
  with `kea-dhcp4 -t` before restarting, and writes the version
  marker only after the verified start;
- no remote script is piped into a shell and no external curl
  lacks the strict HTTPS flags (the loopback API probe is the only
  plain-HTTP request, and it targets 127.0.0.1 only).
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
CT_PATH = REPO_ROOT / "ct" / "kea-dhcp.sh"
INSTALL_PATH = REPO_ROOT / "install" / "kea-dhcp-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "kea-dhcp.json"

EXPECTED_FPR = "9DA570BB192211885E4EB280B16C44CD45514C3C"


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def _extract_update_script(text: str) -> str:
    start = text.index("function update_script() {")
    end = text.index("\n}\n", start) + 3
    return text[start:end]


def _extract_seed_config(text: str) -> str:
    start = text.index("cat <<'EOF' >/etc/kea/kea-dhcp4.conf") + len(
        "cat <<'EOF' >/etc/kea/kea-dhcp4.conf\n"
    )
    end = text.index("\nEOF\n", start)
    return text[start:end] + "\n"


class KeaDhcpCtTemplateTests(unittest.TestCase):
    def setUp(self):
        self.ct = _read(CT_PATH)
        self.lines = self.ct.splitlines()

    def test_first_lines_are_fixed_template(self):
        self.assertEqual(self.lines[0], "#!/usr/bin/env bash")
        self.assertTrue(
            self.lines[1].startswith(
                'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE/refs/heads/main}"'
            )
        )
        self.assertIn("_cs_boot=", self.lines[2])
        self.assertIn("core/build.func", self.lines[2])
        self.assertIn("source ", self.lines[3])
        self.assertIn("curl -fsSL", self.lines[3])
        self.assertIn("--proto '=https'", self.lines[3])
        self.assertIn("--tlsv1.2", self.lines[3])

    def test_nsapp_pinned_after_variables(self):
        variables_at = self.ct.index("\nvariables\n")
        nsapp_at = self.ct.index('NSAPP="kea-dhcp"')
        self.assertGreater(nsapp_at, variables_at)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)

    def test_ct_defaults(self):
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_no_ascii_banner_art(self):
        for ch in ("█", "▄", "╭", "╰", "╔"):
            self.assertNotIn(ch, self.ct)
            self.assertNotIn(ch, _read(INSTALL_PATH))


class KeaDhcpUpdateScriptTests(unittest.TestCase):
    def setUp(self):
        self.update = _extract_update_script(_read(CT_PATH))

    def test_fetch_before_stop(self):
        stop_at = self.update.index("systemctl stop")
        self.assertLess(self.update.index("apt-get update"), stop_at)
        self.assertLess(self.update.index("--download-only"), stop_at)
        # Config validation also precedes the stop.
        self.assertLess(self.update.index("kea-dhcp4 -t"), stop_at)
        # Keyring gate precedes everything destructive.
        self.assertLess(self.update.index("archive-keyring.gpg"), stop_at)

    def test_marker_after_verified_probe(self):
        probe_at = self.update.index("127.0.0.1:8004")
        marker_at = self.update.index('>"$HOME/.kea-dhcp"')
        self.assertGreater(marker_at, probe_at)
        self.assertIn('"command":"version-get"', self.update)

    def test_stopped_service_stays_stopped(self):
        self.assertIn("was_active", self.update)
        self.assertIn("systemctl is-active", self.update)
        self.assertIn("isc-kea-dhcp4-server", self.update)
        self.assertIn("--force-confold", self.update)
        self.assertIn("isc-kea-3-0", self.update)


class KeaDhcpInstallTests(unittest.TestCase):
    def setUp(self):
        self.install = _read(INSTALL_PATH)

    def test_bash_syntax(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["bash", "-n", str(path)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(result.returncode, 0, f"{path}: {result.stderr}")

    def test_key_fingerprint_pinned_and_verified(self):
        self.assertIn(EXPECTED_FPR, self.install)
        self.assertIn("--show-keys --with-colons", self.install)
        self.assertIn("dl.cloudsmith.io/public/isc/kea-3-0", self.install)

    def test_external_curls_are_strict_https(self):
        for line in self.install.splitlines():
            if "curl -" in line and "127.0.0.1" not in line:
                self.assertIn("--proto '=https'", line, line)
                self.assertIn("--proto-redir '=https'", line, line)
                self.assertIn("--tlsv1.2", line, line)
                self.assertIn("--max-time", line, line)

    def test_no_remote_pipe_to_shell(self):
        self.assertNotRegex(_read(CT_PATH), r"\|\s*(bash|sh)\b")
        self.assertNotRegex(self.install, r"\|\s*(bash|sh)\b")

    def test_plain_http_only_loopback_probe(self):
        for path in (CT_PATH, INSTALL_PATH):
            for line in _read(path).splitlines():
                if "http://" in line:
                    self.assertIn("http://127.0.0.1:8004/", line, line)

    def test_preexisting_config_recorded_before_apt(self):
        preexisting_at = self.install.index("KEA_CONFIG_PREEXISTED")
        apt_at = self.install.index('apt-get install -y "isc-kea-dhcp4=')
        self.assertLess(preexisting_at, apt_at)

    def test_config_validated_before_restart_and_marker_after_probe(self):
        validate_at = self.install.index("kea-dhcp4 -t /etc/kea/kea-dhcp4.conf")
        restart_at = self.install.index("systemctl restart")
        self.assertLess(validate_at, restart_at)
        probe_at = self.install.index("127.0.0.1:8004")
        marker_at = self.install.index('>"$HOME/.kea-dhcp"')
        self.assertGreater(marker_at, probe_at)

    def test_pinned_candidate_install(self):
        self.assertIn("apt-cache policy isc-kea-dhcp4", self.install)
        self.assertIn('"isc-kea-dhcp4=${kea_candidate}"', self.install)

    def test_seed_config_shape(self):
        seed = _extract_seed_config(self.install)
        self.assertIn('"control-sockets"', seed)
        self.assertIn('"socket-port": 8004', seed)
        self.assertIn('"127.0.0.1"', seed)
        self.assertIn('"interfaces": [ "*" ]', seed)
        self.assertIn('"name": "kea-leases4.csv"', seed)
        # Subnet example exists but only as comments.
        self.assertIn('// "subnet4": [', seed)
        active_lines = [
            line for line in seed.splitlines() if not line.lstrip().startswith("//")
        ]
        active = "\n".join(active_lines)
        self.assertNotIn('"subnet4"', active)
        parsed = json.loads(active)
        dhcp4 = parsed["Dhcp4"]
        self.assertNotIn("subnet4", dhcp4)
        self.assertEqual(dhcp4["lease-database"]["type"], "memfile")
        self.assertTrue(dhcp4["lease-database"]["persist"])
        socket_types = {s["socket-type"] for s in dhcp4["control-sockets"]}
        self.assertEqual(socket_types, {"unix", "http"})


class KeaDhcpCatalogTests(unittest.TestCase):
    def setUp(self):
        self.catalog = json.loads(_read(JSON_PATH))
        self.ct = _read(CT_PATH)

    def test_catalog_shape(self):
        self.assertEqual(self.catalog["slug"], "kea-dhcp")
        self.assertEqual(self.catalog["type"], "ct")
        self.assertFalse(self.catalog["privileged"])
        self.assertIsNone(self.catalog["interface_port"])
        self.assertTrue(self.catalog["updateable"])
        self.assertEqual(self.catalog["config_path"], "/etc/kea/kea-dhcp4.conf")

    def test_resources_match_ct_defaults(self):
        resources = self.catalog["install_methods"][0]["resources"]
        self.assertEqual(resources["os"], "Debian")
        self.assertEqual(resources["version"], "13")
        for key, var in (("cpu", "var_cpu"), ("ram", "var_ram"), ("hdd", "var_disk")):
            match = re.search(rf'^{var}="\$\{{{var}:-(\d+)\}}"', self.ct, re.M)
            self.assertIsNotNone(match, var)
            self.assertEqual(resources[key], int(match.group(1)), key)
        script = self.catalog["install_methods"][0]["script"]
        self.assertEqual(script, "ct/kea-dhcp.sh")
        self.assertTrue((REPO_ROOT / script).is_file())

    def test_notes_cover_l2_and_e2e_waiver(self):
        notes_text = "\n".join(note["text"] for note in self.catalog["notes"])
        self.assertIn("vmbr", notes_text)
        self.assertIn("E2E waiver", notes_text)
        self.assertIn("8004", notes_text)
        self.assertIn("Stork", notes_text)
        self.assertIn("Cloudsmith", self.catalog["description"])


class KeaDhcpUpdateHarnessTests(unittest.TestCase):
    """Drive the real update_script() with stubbed core helpers/commands."""

    def _run_update(
        self, *, active: bool, download_fails: bool
    ) -> tuple[int, list[str], Path | None]:
        function_src = _extract_update_script(_read(CT_PATH))
        with tempfile.TemporaryDirectory() as tmp:
            sandbox = Path(tmp)
            bindir = sandbox / "bin"
            bindir.mkdir(parents=True)
            home = sandbox / "home"
            home.mkdir()
            etc = sandbox / "etc"
            (etc / "kea").mkdir(parents=True)
            (etc / "kea" / "kea-dhcp4.conf").write_text("{}", encoding="utf-8")
            (etc / "apt" / "sources.list.d").mkdir(parents=True)
            (etc / "os-release").write_text(
                'VERSION_CODENAME="trixie"\n', encoding="utf-8"
            )
            keyring = sandbox / "isc-kea-3-0-archive-keyring.gpg"
            keyring.write_bytes(b"fake-keyring")

            stubs = {
                "systemctl": (
                    "#!/usr/bin/env bash\n"
                    'printf "systemctl %s\\n" "$*" >> "$CALL_LOG"\n'
                    'if [[ " $* " == *" is-active "* ]]; then\n'
                    '  [[ "${FAKE_ACTIVE:-0}" == "1" ]]\n'
                    "  exit $?\n"
                    "fi\n"
                    "exit 0\n"
                ),
                "apt-get": (
                    "#!/usr/bin/env bash\n"
                    'printf "apt-get %s\\n" "$*" >> "$CALL_LOG"\n'
                    'if [[ " $* " == *" --download-only "* && "${FAKE_DL_FAIL:-0}" == "1" ]]; then\n'
                    "  exit 1\n"
                    "fi\n"
                    "exit 0\n"
                ),
                "curl": (
                    "#!/usr/bin/env bash\n"
                    'printf "curl %s\\n" "$*" >> "$CALL_LOG"\n'
                    'printf \'[{"result": 0, "text": "3.0.5"}]\\n\'\n'
                ),
                "dpkg-query": (
                    "#!/usr/bin/env bash\n"
                    'printf "dpkg-query %s\\n" "$*" >> "$CALL_LOG"\n'
                    'if [[ " $* " == *"Status"* ]]; then\n'
                    "  printf 'install ok installed\\n'\n"
                    "else\n"
                    "  printf '3.0.5-test\\n'\n"
                    "fi\n"
                ),
                "kea-dhcp4": (
                    "#!/usr/bin/env bash\n"
                    'printf "kea-dhcp4 %s\\n" "$*" >> "$CALL_LOG"\n'
                    "exit 0\n"
                ),
            }
            for name, body in stubs.items():
                stub = bindir / name
                stub.write_text(body, encoding="utf-8")
                stub.chmod(0o755)

            # Redirect host-absolute paths into the sandbox.
            function_src = function_src.replace(
                "/etc/kea/kea-dhcp4.conf", str(etc / "kea" / "kea-dhcp4.conf")
            )
            function_src = function_src.replace(
                "/usr/share/keyrings/isc-kea-3-0-archive-keyring.gpg", str(keyring)
            )
            function_src = function_src.replace(
                "/etc/apt/sources.list.d/isc-kea-3-0.list",
                str(etc / "apt" / "sources.list.d" / "isc-kea-3-0.list"),
            )
            function_src = function_src.replace(
                "/etc/os-release", str(etc / "os-release")
            )
            # os-release fixture uses quotes (real file does); awk keeps them,
            # so strip quotes the way Debian's unquoted value would arrive.
            (etc / "os-release").write_text(
                "VERSION_CODENAME=trixie\n", encoding="utf-8"
            )

            log = sandbox / "calls.log"
            harness = sandbox / "harness.sh"
            harness.write_text(
                "#!/usr/bin/env bash\n"
                "set -Ee\n"
                "trap 'exit 1' ERR\n"
                f'export CALL_LOG="{log}"\n'
                f'HOME="{home}"\n'
                'APP="Kea DHCP"\n'
                'STD=""\n'
                "YW=''\n"
                "header_info() { :; }\n"
                "check_container_storage() { :; }\n"
                "check_container_resources() { :; }\n"
                'msg_info() { printf "INFO %s\\n" "$*"; }\n'
                'msg_ok() { printf "OK %s\\n" "$*"; }\n'
                'msg_error() { printf "ERR %s\\n" "$*" >&2; }\n'
                "msg_custom() { :; }\n" + function_src + "update_script\n",
                encoding="utf-8",
            )
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["FAKE_ACTIVE"] = "1" if active else "0"
            env["FAKE_DL_FAIL"] = "1" if download_fails else "0"
            result = subprocess.run(
                ["bash", str(harness)],
                capture_output=True,
                text=True,
                env=env,
                timeout=60,
                check=False,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            marker = home / ".kea-dhcp"
            marker_text: Path | None = None
            if marker.exists():
                # Return via a sentinel path object whose text we read now:
                # encode content into the calls list tail for the caller.
                calls.append(f"__MARKER__:{marker.read_text(encoding='utf-8').strip()}")
            return result.returncode, calls, marker_text

    def test_active_service_downloads_before_stop_and_marks(self):
        rc, calls, _ = self._run_update(active=True, download_fails=False)
        self.assertEqual(rc, 0, calls)
        download_at = next(i for i, c in enumerate(calls) if "--download-only" in c)
        stop_at = next(i for i, c in enumerate(calls) if "systemctl stop" in c)
        self.assertLess(download_at, stop_at)
        self.assertTrue(any(c.startswith("systemctl start") for c in calls))
        self.assertIn("__MARKER__:3.0.5-test", calls)

    def test_failed_download_leaves_service_running_unmarked(self):
        rc, calls, _ = self._run_update(active=True, download_fails=True)
        self.assertNotEqual(rc, 0)
        self.assertFalse(any("systemctl stop" in c for c in calls), calls)
        self.assertFalse(any(c.startswith("__MARKER__") for c in calls), calls)

    def test_stopped_service_not_started_but_marked(self):
        rc, calls, _ = self._run_update(active=False, download_fails=False)
        self.assertEqual(rc, 0, calls)
        self.assertFalse(any("systemctl stop" in c for c in calls), calls)
        self.assertFalse(any(c.startswith("systemctl start") for c in calls), calls)
        self.assertIn("__MARKER__:3.0.5-test", calls)


if __name__ == "__main__":
    unittest.main()

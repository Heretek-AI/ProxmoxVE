#!/usr/bin/env python3
"""Regression tests for the JellyPlex-Watched LXC installer (issue #427).

Covers the contract the installer must keep:
  * the ct script's first three lines stay fixed and NSAPP is pinned so
    ``variables()`` cannot derive a slug that misses the install script,
  * installation consumes the homebrew-tap standalone package through
    ``tap_pkg_install jellyplex-watched`` with a pin variable (default
    9.1.0, the formula-pinned version) and the per-package release base,
    failing closed until the artifact is published; the updater pins 9.1.0
    from pkg/packages.json, discloses the releases-schema manifest
    limitation, restarts, probes and rolls back on failure,
  * the editable mode-0600 YAML config lives under the stable var tree
    outside the versioned keg, is seeded from the packaged upstream sample
    only when absent, preserves operator edits and credentials across
    reinstall/update, and never prints or regenerates them,
  * JellyPlex-Watched binds no socket (tap port 18129 reserved only), so
    install and update gate on an honest bounded process probe (service
    active with the staged libexec/app/main.py command line plus the config
    present), never a fake HTTP check,
  * the container provisions CPython 3.13 (cp313 wheels) and fails closed
    when the relocated launcher points at a missing runtime,
  * the catalog JSON metadata matches ct defaults and documents first-run
    placeholders, dryrun default true, no listening port, update pin
    limitation and GPL-3.0-only licensing.

Behavioral tests extract single functions from the scripts and run them under
bash; the rest are structural assertions on the installer, ct script and JSON
metadata. Requires: bash, python3.
"""

from __future__ import annotations

import json
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALLER = REPO_ROOT / "install" / "jellyplex-watched-install.sh"
CT = REPO_ROOT / "ct" / "jellyplex-watched.sh"
META = REPO_ROOT / "frontend" / "public" / "json" / "jellyplex-watched.json"


def _extract_function(text: str, name: str) -> str:
    """Extract a ``name() { ... }`` function by brace depth.

    Brace counting (not a naive first-``^}`` search) keeps functions whose
    shell expansions or heredoc templates contain braces intact.
    """
    lines = text.splitlines()
    start = next(
        i
        for i, line in enumerate(lines)
        if line.startswith(f"{name}() {{") or line.startswith(f"function {name}() {{")
    )
    depth = 0
    out: list[str] = []
    for line in lines[start:]:
        out.append(line)
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
    return "\n".join(out)


class JellyplexWatchedInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if shutil.which("bash") is None or shutil.which("python3") is None:
            raise unittest.SkipTest("requires bash and python3")
        cls.installer = INSTALLER.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.meta = json.loads(META.read_text(encoding="utf-8"))

    def run_bash(self, script: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True, timeout=60
        )

    # --- ct script contract -------------------------------------------

    def test_ct_header_nsapp_and_resources(self) -> None:
        lines = self.ct.splitlines()
        self.assertEqual(lines[0], "#!/usr/bin/env bash")
        self.assertTrue(
            lines[1].startswith(
                'COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-'
                "https://raw.githubusercontent.com/Heretek-AI/ProxmoxVE"
            ),
            lines[1],
        )
        self.assertTrue(
            lines[2].startswith('_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-'), lines[2]
        )
        self.assertIn('APP="JellyPlex-Watched"', self.ct)
        self.assertIn('NSAPP="jellyplex-watched"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertLess(
            self.ct.index("variables"), self.ct.index('NSAPP="jellyplex-watched"')
        )
        self.assertIn('var_cpu="${var_cpu:-1}"', self.ct)
        self.assertIn('var_ram="${var_ram:-512}"', self.ct)
        self.assertIn('var_disk="${var_disk:-8}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    # --- tap install/update pin + fail-closed -------------------------

    def test_tap_install_pin_and_fail_closed(self) -> None:
        self.assertIn(
            'JELLYPLEX_WATCHED_VERSION="${JELLYPLEX_WATCHED_VERSION:-9.1.0}"',
            self.installer,
        )
        self.assertIn('TAP_ARCH="${TAP_ARCH:-linux-x86_64}"', self.installer)
        self.assertIn("jellyplex-watched-latest", self.installer)
        self.assertIn("jellyplex-watched-${JELLYPLEX_WATCHED_VERSION}", self.installer)
        self.assertIn(
            'tap_pkg_install jellyplex-watched "$JELLYPLEX_WATCHED_VERSION" "$TAP_ARCH"',
            self.installer,
        )
        self.assertIn("if ! tap_pkg_install jellyplex-watched", self.installer)
        self.assertIn("nothing was activated", self.installer)
        self.assertIn("The standalone package must be published first", self.installer)
        self.assertIn("Invalid JELLYPLEX_WATCHED_VERSION", self.installer)
        self.assertIn("/heretek/lib/tap-pkg.func", self.installer)
        self.assertIn(
            "curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2",
            self.installer,
        )
        # The published per-package manifest is releases-shaped; the updater
        # pins the exact version from homebrew-tap pkg/packages.json.
        self.assertIn('local version="9.1.0"', self.ct)
        self.assertIn(
            'tap_pkg_update jellyplex-watched "$version" "${TAP_ARCH:-linux-x86_64}"',
            self.ct,
        )
        self.assertIn('per-package "releases" schema', self.ct)
        self.assertIn("tap_pkg_rollback jellyplex-watched", self.ct)
        self.assertIn("if ! tap_pkg_update jellyplex-watched", self.ct)

    def test_update_rollback_only_after_activation_and_probes_before_success(
        self,
    ) -> None:
        # Pre-activation fetch/checksum failure must not roll back to
        # .previous; rollback only when current actually changed.
        self.assertIn(
            "current_before=$(readlink /opt/jellyplex-watched/current", self.ct
        )
        self.assertIn(
            "current_after=$(readlink /opt/jellyplex-watched/current", self.ct
        )
        self.assertIn('if [[ "$current_after" != "$current_before" ]]', self.ct)
        update_body = _extract_function(self.ct, "update_script")
        # Restart precedes the probe; rollback and probe are checked before
        # the final success message.
        restart_idx = update_body.index("systemctl restart jellyplex-watched")
        probe_idx = update_body.index("jellyplex_watched_wait_for_running")
        success_idx = update_body.index('msg_ok "Updated successfully!"')
        self.assertLess(restart_idx, probe_idx)
        self.assertLess(probe_idx, success_idx)
        probe_fn = _extract_function(self.ct, "jellyplex_watched_wait_for_running")
        self.assertIn("sleep 3", probe_fn)
        self.assertIn("did not pass the process probe", self.ct)
        self.assertIn("Rolled back to the previous", self.ct)

    # --- config seeding behavioral ------------------------------------

    def test_seed_config_preserves_existing_and_sets_modes(self) -> None:
        fn = _extract_function(self.installer, "jellyplex_watched_seed_config")
        stub = "\nmsg_error() { printf 'ERR:%s\\n' \"$*\" >&2; }\n"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sample = tmp / "sample.yaml"
            sample.write_text("dryrun: true\nPLEX_TOKEN_HERE\n", encoding="utf-8")
            config_dir = tmp / "state" / "jellyplex-watched"
            config_file = config_dir / "config.yaml"

            # First install seeds from the sample with owner-only modes.
            script = (
                fn
                + stub
                + f'jellyplex_watched_seed_config "{sample}" "{config_dir}" "{config_file}"'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(
                config_file.read_text(encoding="utf-8"),
                "dryrun: true\nPLEX_TOKEN_HERE\n",
            )
            self.assertEqual(stat.S_IMODE(config_file.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(config_dir.stat().st_mode), 0o700)

            # Existing operator-edited config is preserved verbatim, only
            # its permissions are tightened back to 0600.
            operator_text = "dryrun: false\n# operator edited, token=secret\n"
            config_file.write_text(operator_text, encoding="utf-8")
            config_file.chmod(0o644)
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(config_file.read_text(encoding="utf-8"), operator_text)
            self.assertEqual(stat.S_IMODE(config_file.stat().st_mode), 0o600)

            # Existing config is preserved even if the sample went missing.
            sample.unlink()
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(config_file.read_text(encoding="utf-8"), operator_text)

    def test_seed_config_missing_sample_fails_closed(self) -> None:
        fn = _extract_function(self.installer, "jellyplex_watched_seed_config")
        stub = "\nmsg_error() { printf 'ERR:%s\\n' \"$*\" >&2; }\n"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sample = tmp / "missing.yaml"
            config_dir = tmp / "state"
            config_file = config_dir / "config.yaml"
            script = (
                fn
                + stub
                + f'jellyplex_watched_seed_config "{sample}" "{config_dir}" "{config_file}"'
            )
            proc = self.run_bash(script)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("Packaged sample config not found", proc.stderr)
            self.assertFalse(config_file.exists())

    def test_config_seeding_is_preserved_and_placeholders_never_printed(self) -> None:
        self.assertIn(
            'JELLYPLEX_WATCHED_CONFIG_FILE="${JELLYPLEX_WATCHED_STATE_DIR}/config.yaml"',
            self.installer,
        )
        self.assertIn(
            'JELLYPLEX_WATCHED_SAMPLE_FILE="/opt/jellyplex-watched/current/share/jellyplex-watched/config.yaml"',
            self.installer,
        )
        self.assertIn('if [[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]]', self.installer)
        self.assertIn("preserved; credentials not regenerated", self.installer)
        self.assertIn('install -m 0600 "$sample" "$config_file"', self.installer)
        self.assertIn(
            "grep -qE 'PLEX_TOKEN_HERE|JELLYFIN_API_KEY_HERE|EMBY_API_KEY_HERE'",
            self.installer,
        )
        # The file is never dumped/cat/echoed to the terminal.
        self.assertNotIn('cat "$JELLYPLEX_WATCHED_CONFIG_FILE"', self.installer)
        self.assertNotIn("cat ${JELLYPLEX_WATCHED_CONFIG_FILE}", self.installer)
        self.assertNotRegex(self.installer, r"(?m)^\s*echo\b[^\n]*PLEX_TOKEN_HERE")
        self.assertIn(
            'JELLYPLEX_WATCHED_CONFIG_FILE="/opt/jellyplex-watched/var/jellyplex-watched/config.yaml"',
            self.ct,
        )

    # --- socketless port / process probe ------------------------------

    def test_socketless_reserved_port_and_process_probe(self) -> None:
        # The app binds no socket (port 18129 reserved only): no host/port
        # validation and no fake HTTP probe. Both scripts use the bounded
        # process probe instead.
        self.assertNotIn('interface_port": 18129', META.read_text(encoding="utf-8"))
        self.assertIn("18129", self.installer)
        self.assertIn("reserved port 18129 only", self.installer)
        self.assertIn(
            "binds no local port (tap port 18129 is reserved only)", self.installer
        )
        self.assertIn("18129", self.ct)
        self.assertIn("binds no listening socket", self.ct)
        self.assertNotIn("var_jellyplex_watched_host", self.installer)
        self.assertNotIn("var_jellyplex_watched_port", self.installer)
        for name, source in (("install", self.installer), ("ct", self.ct)):
            with self.subTest(source=name):
                probe = _extract_function(source, "jellyplex_watched_wait_for_running")
                self.assertIn("SECONDS + 120", probe)
                self.assertIn("systemctl is-active --quiet jellyplex-watched", probe)
                self.assertIn(
                    "systemctl show -p MainPID --value jellyplex-watched", probe
                )
                self.assertIn('grep -aq "libexec/app/main.py"', probe)
                self.assertIn('[[ -s "$JELLYPLEX_WATCHED_CONFIG_FILE" ]]', probe)
                self.assertIn("sleep 3", probe)
                self.assertIn("return 1", probe)

    def test_process_probe_accepts_stable_service_pid(self) -> None:
        fn = _extract_function(self.installer, "jellyplex_watched_wait_for_running")
        with tempfile.TemporaryDirectory() as td:
            config = Path(td) / "config.yaml"
            config.write_text("dryrun: true\n", encoding="utf-8")
            script = (
                fn
                + "\nmsg_error() { printf 'ERR:%s\\n' \"$*\" >&2; }\n"
                + "sleep() { :; }\n"
                + "journalctl() { return 1; }\n"
                + "systemctl() {\n"
                + '  case "$1" in\n'
                + "  is-active) return 0 ;;\n"
                + "  show) printf '%s\\n' \"$FAKE_PID\" ;;\n"
                + "  *) return 1 ;;\n"
                + "  esac\n"
                + "}\n"
                + "bash -c 'exec -a \"/opt/jellyplex-watched/current/libexec/app/main.py\" sleep 30' &\n"
                + "fake_pid=$!\n"
                + "export FAKE_PID=$fake_pid\n"
                + f'JELLYPLEX_WATCHED_CONFIG_FILE="{config}"\n'
                + "if jellyplex_watched_wait_for_running; then rc=0; else rc=1; fi\n"
                + 'kill "$fake_pid" 2>/dev/null || true\n'
                + 'wait "$fake_pid" 2>/dev/null || true\n'
                + 'exit "$rc"\n'
            )
            proc = self.run_bash(script)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_installer_service_and_python_contract(self) -> None:
        self.assertIn("command -v python3.13", self.installer)
        self.assertIn("python3.13 is not on PATH", self.installer)
        self.assertIn('^JELLYPLEX_WATCHED_PYTHON="\\(.*\\)"$', self.installer)
        self.assertIn(
            "JellyPlex-Watched launcher points at nonexistent Python runtime",
            self.installer,
        )
        self.assertIn(
            "JellyPlex-Watched launcher is missing JELLYPLEX_WATCHED_PYTHON",
            self.installer,
        )
        self.assertIn("ExecStart=/usr/local/bin/jellyplex-watched", self.installer)
        self.assertIn(
            "Environment=YAML_FILE=${JELLYPLEX_WATCHED_CONFIG_FILE}", self.installer
        )
        self.assertIn("WorkingDirectory=${JELLYPLEX_WATCHED_STATE_DIR}", self.installer)
        self.assertIn("UMask=0077", self.installer)
        self.assertIn("Restart=on-failure", self.installer)
        self.assertIn("systemctl enable -q jellyplex-watched", self.installer)
        self.assertIn("systemctl restart jellyplex-watched", self.installer)
        self.assertIn("jellyplex_watched_wait_for_running", self.installer)
        self.assertIn(
            "did not pass the process probe within 120 seconds", self.installer
        )
        # No wait -n (Bash 5.1-only) and no scheme-less host:port banner.
        self.assertNotIn("wait -n", self.installer)
        self.assertNotIn("wait -n", self.ct)
        self.assertNotRegex(self.ct, r"\$\{IP\}:[0-9]+")
        self.assertNotRegex(self.installer, r"\$\{IP\}:[0-9]+")

    # --- catalog metadata ---------------------------------------------

    def test_metadata_fields_and_notes(self) -> None:
        meta = self.meta
        self.assertEqual(meta["name"], "JellyPlex-Watched")
        self.assertEqual(meta["slug"], "jellyplex-watched")
        self.assertEqual(meta["categories"], [13])
        self.assertEqual(meta["date_created"], "2026-12-16")
        self.assertEqual(meta["type"], "ct")
        self.assertIs(meta["updateable"], True)
        self.assertIs(meta["privileged"], False)
        self.assertIsNone(meta["interface_port"])
        self.assertEqual(
            meta["documentation"], "https://github.com/luigi311/JellyPlex-Watched"
        )
        self.assertEqual(
            meta["website"], "https://github.com/luigi311/JellyPlex-Watched"
        )
        self.assertIsNone(meta["logo"])
        self.assertEqual(
            meta["config_path"],
            "/opt/jellyplex-watched/var/jellyplex-watched/config.yaml",
        )
        self.assertIn("binds no listening socket", meta["description"])
        self.assertIn("18129", meta["description"])
        self.assertIn("9.1.0", meta["description"])
        self.assertEqual(
            meta["default_credentials"], {"username": None, "password": None}
        )
        self.assertEqual(len(meta["install_methods"]), 1)
        method = meta["install_methods"][0]
        self.assertEqual(method["type"], "default")
        self.assertEqual(method["script"], "ct/jellyplex-watched.sh")
        self.assertEqual(
            method["resources"],
            {"cpu": 1, "ram": 512, "hdd": 8, "os": "Debian", "version": "13"},
        )
        notes = "\n".join(note["text"] for note in meta["notes"])
        self.assertIn("no default credentials", notes)
        self.assertIn("/opt/jellyplex-watched/var/jellyplex-watched/config.yaml", notes)
        self.assertIn("PLEX_TOKEN_HERE", notes)
        self.assertIn("dryrun: false", notes)
        self.assertIn("dryrun to true", notes)
        self.assertIn("18129", notes)
        self.assertIn("no listening port", notes.lower())
        self.assertIn("process probe", notes)
        self.assertIn("9.1.0", notes)
        self.assertIn("releases schema", notes)
        self.assertIn("GPL-3.0-only", notes)
        self.assertIn("Python 3.13", notes)
        for note in meta["notes"]:
            self.assertIn(note["type"], {"info", "warning", "error", "success"})


if __name__ == "__main__":
    unittest.main()

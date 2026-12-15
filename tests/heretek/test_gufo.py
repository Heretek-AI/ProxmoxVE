#!/usr/bin/env python3
"""Focused checks for the Gufo container and installer scripts.

Covers the generated service unit and environment defaults, the tap-first
install path with Nix fallback, the tap update path in ct/gufo.sh, and the
frontend resource mirror. These are static contract checks; they do not
run Gufo or require Strix Halo hardware.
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
    match = re.search(
        rf"cat <<'EOF' >/opt/gufo/gufo\.env\n(.*?)\nEOF", install_text, re.DOTALL
    )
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
        match = re.search(
            r"cat <<'EOF' >/opt/gufo/gufo\.env\n(.*?)\nEOF", self.install, re.DOTALL
        )
        self.assertIsNotNone(match)
        body = match.group(1)
        self.assertIn("ignores API keys", body)
        self.assertIn("# HSA_OVERRIDE_GFX_VERSION=11.5.1", body)
        # No uncommented hard-coded override.
        self.assertIsNone(re.search(r"^HSA_OVERRIDE_GFX_VERSION=", body, re.MULTILINE))

    def test_no_cleartext_http_url_is_printed(self):
        # Sonar shell:S5332 flagged the completion banner
        # http://${IP}:8080/v1. Gufo serves plain HTTP on the LAN, but
        # printing a clear-text scheme asserts that protocol; print the
        # host:port/path only. No other http:// URL exists in either script.
        self.assertNotIn("http://", self.ct)
        self.assertNotIn("http://", self.install)
        self.assertIn("${IP}:8080/v1", self.ct)

    def test_service_runs_as_root_without_new_user(self):
        # The unit itself stays root (no User=). The Homebrew fallback
        # creates the linuxbrew user and the render-GID check may create
        # the render group; both are #48 behaviours preserved on the
        # tap-first line, not a service user.
        self.assertNotIn("User=", self.unit)
        self.assertIn("getent group render", self.install)

    def test_final_unit_execstart_per_backend(self):
        # Regression (CodeRabbit PR #59): the heredoc check in
        # test_unit_has_memlock_and_keeps_execstart_order reads the
        # template, not the unit the installer leaves on disk. A
        # successful tap/Nix install creates /usr/local/bin/gufo but
        # neither set GUFO_BIN to it, so the final rewrite changed
        # ExecStart to the missing /usr/bin/gufo. Simulate the rewrite
        # for each backend and check the final unit's ExecStart, plus
        # that argument order survives the path substitution.
        template_exec = next(
            ln for ln in self.unit.splitlines() if ln.startswith("ExecStart=")
        )
        self.assertTrue(template_exec.startswith("ExecStart=/usr/local/bin/gufo"))
        args = template_exec[len("ExecStart=/usr/local/bin/gufo") :]
        self.assertIn("--host ${GUFO_HOST}", args)
        self.assertLess(args.index("--host"), args.index("$GUFO_MODALITY"))
        self.assertLess(args.index("$GUFO_MODALITY"), args.index("--model"))
        # Derive each backend's GUFO_BIN from the installer text itself
        # (default assignment + backend-specific override), so deleting
        # an override — e.g. the Debian /usr/bin/gufo assignment or the
        # /usr/local/bin/gufo default the tap/Nix paths rely on — fails
        # here instead of passing on a hardcoded simulation.
        default_match = re.search(r"^GUFO_BIN=(\S+)$", self.install, re.MULTILINE)
        self.assertIsNotNone(default_match, "GUFO_BIN default assignment missing")
        default_bin = default_match.group(1)
        self.assertEqual(default_bin, "/usr/local/bin/gufo")
        deb_match = re.search(
            r"apt-get install -y gufo.*?GUFO_BIN=(\S+)",
            self.install,
            re.DOTALL,
        )
        self.assertIsNotNone(
            deb_match, "Debian backend must assign GUFO_BIN after install"
        )
        deb_bin = deb_match.group(1)
        self.assertEqual(deb_bin, "/usr/bin/gufo")
        for backend, expected_bin in (
            ("tap", "/usr/local/bin/gufo"),
            ("nix", "/usr/local/bin/gufo"),
            ("homebrew", "/usr/local/bin/gufo"),
            ("debian", "/usr/bin/gufo"),
        ):
            gufo_bin = deb_bin if backend == "debian" else default_bin
            final = (
                template_exec
                if gufo_bin == "/usr/local/bin/gufo"
                else template_exec.replace("/usr/local/bin/gufo", gufo_bin)
            )
            self.assertTrue(final.startswith(f"ExecStart={expected_bin}"), backend)
            # Argument order must survive the rewrite unchanged.
            self.assertEqual(final[len(f"ExecStart={expected_bin}") :], args, backend)

    def test_debian_repo_setup_failure_falls_through_to_homebrew(self):
        # Regression (CodeRabbit PR #59): only the final apt-get install
        # was guarded; a failed keyring download / AMD key import /
        # apt-get update aborted under errexit before Homebrew/Nix.
        # Every setup step must be checked and the install gated on
        # GUFO_DEB_REPO_OK, with Homebrew reachable afterwards.
        self.assertIn("GUFO_DEB_REPO_OK=1", self.install)
        self.assertIn("GUFO_DEB_REPO_OK=0", self.install)
        # First textual occurrence of each setup step carries the guard
        # (the keyring .deb URL also appears in the confirmation prompt).
        for needle in (
            "gpg --batch --yes --dearmor -o /etc/apt/keyrings/amdrocm.gpg",
            '-o "$GUFO_KEYRING_TMP" https://apt.gufo.blog/gufo-archive-keyring.deb',
            "$STD apt-get update",
        ):
            pos = self.install.index(needle)
            self.assertIn("|| GUFO_DEB_REPO_OK=0", self.install[pos : pos + 400])
        gate = 'if [[ "$GUFO_DEB_REPO_OK" == "1" ]] && $STD apt-get install -y gufo'
        self.assertIn(gate, self.install)
        self.assertLess(
            self.install.index(gate), self.install.index("Installing Homebrew")
        )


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
        self.assertLess(
            self.ct.index("tap_pkg_update gufo"),
            self.ct.index("[[ ! -x /usr/local/bin/gufo-build ]]"),
        )

    def test_tap_root_is_set_before_sourcing_helper(self):
        # tap-pkg.func assigns TAP_ROOT="${TAP_ROOT:-/opt}" when sourced,
        # so an assignment after `source` preserves /opt, not
        # /opt/gufo-tap, and tap packages land under the wrong prefix.
        assignment = 'TAP_ROOT="${TAP_ROOT:-/opt/gufo-tap}"'
        source_line = "source /usr/local/lib/heretek/tap-pkg.func"
        for text in (self.install, self.ct):
            self.assertLess(text.index(assignment), text.index(source_line))

    def test_ct_update_gates_tap_on_active_link_not_tree_presence(self):
        # Regression: an executable tap tree can remain after install
        # rejected it (ldd check) and selected Nix. The update gate must
        # key on the active /usr/local/bin/gufo target, not tree presence.
        self.assertIn("readlink -f /usr/local/bin/gufo", self.ct)
        self.assertIn('readlink -f "$gufo_tap_bin"', self.ct)
        self.assertIn('gufo_tap_bin="${TAP_ROOT}/gufo/current/bin/gufo"', self.ct)
        # The tap prefix is derived (persisted TAP_ROOT), never hardcoded.
        self.assertNotIn("/opt/gufo-tap/gufo/current/bin/gufo", self.ct)
        self.assertNotIn(
            "[[ -s /usr/local/lib/heretek/tap-pkg.func && -x /opt/gufo-tap/gufo/current/bin/gufo ]]",
            self.ct,
        )

    def test_active_link_gate_distinguishes_rejected_tap_tree(self):
        # Behavioral check of the gate mechanism in a scratch tree: tap
        # binary present and executable, but /usr/local/bin/gufo pointing
        # at a Nix binary must not satisfy the tap condition.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tap_bin = root / "opt/gufo-tap/gufo/current/bin/gufo"
            nix_bin = root / "opt/gufo/result/bin/gufo"
            link = root / "usr/local/bin/gufo"
            for path in (tap_bin, nix_bin, link):
                path.parent.mkdir(parents=True, exist_ok=True)
            for path in (tap_bin, nix_bin):
                path.write_text("#!/bin/sh\n", encoding="utf-8")
                path.chmod(0o755)
            script = (
                '[[ -x "$1" && "$(readlink -f "$2" 2>/dev/null)" '
                '== "$(readlink -f "$1" 2>/dev/null)" ]]'
            )

            def gate() -> int:
                return subprocess.run(
                    ["bash", "-c", script, "_", str(tap_bin), str(link)],
                    check=False,
                ).returncode

            link.symlink_to(nix_bin)
            self.assertNotEqual(gate(), 0)
            link.unlink()
            link.symlink_to(tap_bin)
            self.assertEqual(gate(), 0)

    def test_tap_binary_acceptance_requires_ldd_exit_zero(self):
        # Regression: `! ldd ... | grep -q 'not found'` takes grep's exit
        # status, so an ldd failure with no "not found" text (e.g. "not a
        # dynamic executable") wrongly accepted the tap binary and
        # disabled the Nix fallback. Acceptance requires ldd exit 0 AND
        # no "not found" in its output.
        self.assertNotIn("! ldd \"$gufo_bin\" 2>&1 | grep -q 'not found'", self.install)
        cond_lines = [
            ln.strip() for ln in self.install.splitlines() if "ldd_output=" in ln
        ]
        self.assertEqual(
            len(cond_lines), 1, "ldd acceptance condition not found verbatim"
        )
        cond = cond_lines[0]
        self.assertTrue(cond.startswith("if ") and cond.endswith("; then"), cond)
        cond = cond[len("if ") : -len("; then")].replace('"$gufo_bin"', '"$FAKE_BIN"')

        stub = (
            "#!/bin/sh\n"
            'case "$LDD_MODE" in\n'
            "  fail) echo 'not a dynamic executable' >&2; exit 1 ;;\n"
            "  missing) echo 'libamdhip64.so => not found'; exit 0 ;;\n"
            "  clean) echo 'libamdhip64.so => /lib/libamdhip64.so'; exit 0 ;;\n"
            "esac\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stub_dir = root / "stubbin"
            stub_dir.mkdir()
            ldd_stub = stub_dir / "ldd"
            ldd_stub.write_text(stub, encoding="utf-8")
            ldd_stub.chmod(0o755)
            fake_bin = root / "gufo"
            fake_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            fake_bin.chmod(0o755)

            def accepts(mode: str) -> int:
                env = {
                    **os.environ,
                    "PATH": f"{stub_dir}:{os.environ['PATH']}",
                    "FAKE_BIN": str(fake_bin),
                    "LDD_MODE": mode,
                }
                return subprocess.run(
                    ["bash", "-c", cond], env=env, check=False
                ).returncode

            self.assertNotEqual(accepts("fail"), 0)  # ldd exit != 0: reject, fall back
            self.assertNotEqual(accepts("missing"), 0)  # "not found": reject
            self.assertEqual(accepts("clean"), 0)  # exit 0, nothing missing: accept

    def test_ct_update_validates_binary_before_restart_and_restores_on_failure(self):
        # Regression (CodeRabbit PRRT_kwDOT3k7I87ESrDb): tap_pkg_update
        # swaps `current` on checksum alone. The update path must run
        # the same ldd gate as the installer (exit 0 AND no "not found")
        # on the merged candidate BEFORE restarting, and on failure
        # restore the pre-update package targets (current + .previous)
        # and leave the running service alone (no restart).
        lines = self.ct.splitlines()
        anchored = any("gufo_tap_update_active=0" in ln for ln in lines)
        if anchored:
            start = next(
                i for i, ln in enumerate(lines) if "gufo_tap_update_active=0" in ln
            )
        else:
            start = next(
                i
                for i, ln in enumerate(lines)
                if ln.strip().startswith('exec 8>"${TAP_ROOT}/.gufo-update.lock"')
            )
        end = next(
            i for i, ln in enumerate(lines) if 'msg_error "Tap update failed' in ln
        )
        # Include the closing `exit 1` (and, when anchored at the lock
        # acquisition, the `fi` closing the update-active if).
        segment = "\n".join(lines[start : end + (3 if anchored else 2)])
        self.assertIn('ldd_output="$(ldd "$gufo_tap_bin" 2>&1)"', segment)
        self.assertIn("gufo_tap_restore_previous gufo", segment)
        self.assertIn("gufo_tap_restore_previous rocm-runtime", segment)
        # Snapshot precedes the updates; validation precedes the restart.
        self.assertLess(
            segment.index("gufo_saved_target="),
            segment.index("tap_pkg_update rocm-runtime"),
        )
        self.assertLess(
            segment.index("ldd_output="),
            segment.index("systemctl restart gufo"),
        )
        segment = segment.replace("/usr/local/bin/gufo", "$LINK").replace(
            "/usr/local/lib/heretek/tap-pkg.func", "$TAP_FUNC"
        )

        ldd_stub = (
            "#!/bin/sh\n"
            'case "$LDD_MODE" in\n'
            "  fail) echo 'not a dynamic executable' >&2; exit 1 ;;\n"
            "  missing) echo 'libamdhip64.so => not found'; exit 0 ;;\n"
            "  clean) echo 'libamdhip64.so => /lib/libamdhip64.so'; exit 0 ;;\n"
            "esac\n"
        )
        update_stub = (
            "tap_pkg_update() {\n"
            '  local pkg="$1"\n'
            '  if [[ "${UPDATE_FAIL_PKG:-}" == "$pkg" ]]; then return 1; fi\n'
            "  local cur\n"
            '  cur="$(basename "$(readlink "$TAP_ROOT/$pkg/current")")"\n'
            '  printf \'%s\\n\' "$cur" >"$TAP_ROOT/$pkg/.previous"\n'
            '  rm -f "$TAP_ROOT/$pkg/.current.new"\n'
            '  ln -s "versions/v2-x86_64" "$TAP_ROOT/$pkg/.current.new"\n'
            '  mv -Tf "$TAP_ROOT/$pkg/.current.new" "$TAP_ROOT/$pkg/current"\n'
            "}\n"
        )

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tap_root = root / "opt/gufo-tap"
            for pkg in ("gufo", "rocm-runtime"):
                for ver in ("v1-x86_64", "v2-x86_64"):
                    pkg_dir = tap_root / pkg / "versions" / ver
                    (pkg_dir / "bin").mkdir(parents=True)
                    (pkg_dir / "lib").mkdir(parents=True)
                    binary = pkg_dir / "bin" / "gufo"
                    binary.write_text("#!/bin/sh\n", encoding="utf-8")
                    binary.chmod(0o755)
                    (pkg_dir / "lib" / "libamdhip64.so").write_text(
                        "stub\n", encoding="utf-8"
                    )
                (tap_root / pkg / "current").symlink_to("versions/v1-x86_64")
                (tap_root / pkg / ".previous").write_text(
                    "v0-x86_64\n", encoding="utf-8"
                )
            link = root / "usr/local/bin/gufo"
            link.parent.mkdir(parents=True)
            link.symlink_to(tap_root / "gufo/current/bin/gufo")
            root_file = root / "gufo-tap-root"
            root_file.write_text(f"{tap_root}\n", encoding="utf-8")
            tap_func = root / "tap-pkg.func"
            tap_func.write_text("# stub tap-pkg.func\n", encoding="utf-8")
            stub_dir = root / "stubbin"
            stub_dir.mkdir()
            for name, body in (
                (
                    "ldd",
                    ldd_stub,
                ),
                (
                    "systemctl",
                    '#!/bin/sh\nprintf \'%s\\n\' "$*" >>"$SYSTEMCTL_LOG"\n',
                ),
                # No-op sleep: the bounded startup probe polls with
                # sleep 2; stub the clock instead of waiting it out.
                ("sleep", "#!/bin/sh\nexit 0\n"),
            ):
                stub = stub_dir / name
                stub.write_text(body, encoding="utf-8")
                stub.chmod(0o755)
            systemctl_log = root / "systemctl.log"

            def run_scenario(mode: str, fail_pkg: str = "") -> int:
                for pkg in ("gufo", "rocm-runtime"):
                    current = tap_root / pkg / "current"
                    current.unlink()
                    current.symlink_to("versions/v1-x86_64")
                    (tap_root / pkg / ".previous").write_text(
                        "v0-x86_64\n", encoding="utf-8"
                    )
                marker = root / ".gufo"
                if marker.exists():
                    marker.unlink()
                systemctl_log.write_text("", encoding="utf-8")
                prelude = (
                    "msg_info() { :; }\nmsg_ok() { :; }\n"
                    'msg_error() { printf "MSG_ERROR: %s\\n" "$*" >&2; }\n'
                    f"{update_stub}"
                    f'TAP_ROOT="{tap_root}"\nAPP=Gufo\n'
                    f'gufo_tap_root_file="{root_file}"\n'
                    f'gufo_tap_bin="{tap_root}/gufo/current/bin/gufo"\n'
                    f'LINK="{link}"\nTAP_FUNC="{tap_func}"\nHOME="{root}"\n'
                )
                (root / "scratch-tmp").mkdir(parents=True, exist_ok=True)
                env = {
                    **os.environ,
                    "PATH": f"{stub_dir}:{os.environ['PATH']}",
                    "LDD_MODE": mode,
                    "UPDATE_FAIL_PKG": fail_pkg,
                    "SYSTEMCTL_LOG": str(systemctl_log),
                    # mktemp -d in the lib snapshot must land in a scratch
                    # dir, not the shared system temp dir.
                    "TMPDIR": str(root / "scratch-tmp"),
                }
                return subprocess.run(
                    ["bash", "-c", prelude + segment],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                ).returncode

            def current_target(pkg: str) -> str:
                target = os.readlink(tap_root / pkg / "current")
                return target

            def previous_content(pkg: str) -> str:
                return (tap_root / pkg / ".previous").read_text(encoding="utf-8")

            # Clean load: update accepted, service restarted.
            self.assertEqual(run_scenario("clean"), 0)
            for pkg in ("gufo", "rocm-runtime"):
                self.assertEqual(current_target(pkg), "versions/v2-x86_64")
            self.assertIn("restart gufo", systemctl_log.read_text(encoding="utf-8"))
            self.assertEqual((root / ".gufo").read_text(encoding="utf-8"), "tap\n")

            # Missing library (ldd exit 0 but "not found"): reject,
            # restore both packages, do not restart, keep old marker state.
            self.assertEqual(run_scenario("missing"), 1)
            for pkg in ("gufo", "rocm-runtime"):
                self.assertEqual(current_target(pkg), "versions/v1-x86_64")
                self.assertEqual(previous_content(pkg), "v0-x86_64\n")
            self.assertEqual(systemctl_log.read_text(encoding="utf-8"), "")
            self.assertFalse((root / ".gufo").exists())

            # ldd failure (exit != 0, no "not found" text): same rejection.
            self.assertEqual(run_scenario("fail"), 1)
            for pkg in ("gufo", "rocm-runtime"):
                self.assertEqual(current_target(pkg), "versions/v1-x86_64")
                self.assertEqual(previous_content(pkg), "v0-x86_64\n")
            self.assertEqual(systemctl_log.read_text(encoding="utf-8"), "")

            # Partial update (rocm swapped, gufo fetch fails): the
            # already-swapped package is restored too, no restart.
            self.assertEqual(run_scenario("clean", fail_pkg="gufo"), 1)
            for pkg in ("gufo", "rocm-runtime"):
                self.assertEqual(current_target(pkg), "versions/v1-x86_64")
                self.assertEqual(previous_content(pkg), "v0-x86_64\n")
            self.assertEqual(systemctl_log.read_text(encoding="utf-8"), "")

    def _ct_tap_gate_harness(self) -> tuple[str, str]:
        # Extract the TAP_ROOT derivation block and the tap gate condition
        # verbatim from ct/gufo.sh (absolute container paths swapped for
        # scratch variables) so the test runs the real gate logic.
        self.assertIn('gufo_tap_bin="${TAP_ROOT}/gufo/current/bin/gufo"', self.ct)
        lines = self.ct.splitlines()
        start = next(i for i, ln in enumerate(lines) if "gufo_tap_root_file=" in ln)
        end = next(i for i, ln in enumerate(lines) if "gufo_tap_bin=" in ln)
        derivation = "\n".join(lines[start : end + 1])
        # The gate is the `-x`/link check inside the lock; fall back to
        # the legacy combined condition when the lock wraps it.
        match = re.search(
            r"if (\[\[ -x \"\$gufo_tap_bin\".*?\]\]); then",
            self.ct,
            re.DOTALL,
        ) or re.search(
            r"if (\[\[ -s /usr/local/lib/heretek/tap-pkg\.func.*?\]\]); then",
            self.ct,
            re.DOTALL,
        )
        self.assertIsNotNone(match, "tap gate condition not found in ct/gufo.sh")
        gate = match.group(1)

        def subst(text: str) -> str:
            return (
                text.replace("/usr/local/lib/heretek/gufo-tap-root", "$ROOT_FILE")
                .replace("/usr/local/lib/heretek/tap-pkg.func", "$TAP_FUNC")
                .replace("/usr/local/bin/gufo", "$LINK")
            )

        return subst(derivation), subst(gate)

    def test_ct_gate_derives_tap_prefix_from_persisted_root(self):
        # Regression: the update gate hardcoded /opt/gufo-tap, so an
        # install under TAP_ROOT=/srv/gufo-tap (no gufo-build created)
        # was rejected and the update reported "No Gufo Installation
        # Found!". The prefix must come from the TAP_ROOT persisted by
        # the installer, with the /opt/gufo-tap default otherwise.
        self.assertNotIn("/opt/gufo-tap/gufo/current/bin/gufo", self.ct)
        self.assertIn("/usr/local/lib/heretek/gufo-tap-root", self.ct)
        self.assertIn("/usr/local/lib/heretek/gufo-tap-root", self.install)
        self.assertIn("printf '%s\\n' \"$TAP_ROOT\"", self.install)
        derivation, gate = self._ct_tap_gate_harness()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            srv_root = root / "srv/gufo-tap"
            tap_bin = srv_root / "gufo/current/bin/gufo"
            nix_bin = root / "opt/gufo/result/bin/gufo"
            link = root / "usr/local/bin/gufo"
            root_file = root / "gufo-tap-root"
            tap_func = root / "tap-pkg.func"
            for path in (tap_bin, nix_bin, link):
                path.parent.mkdir(parents=True, exist_ok=True)
            for path in (tap_bin, nix_bin, tap_func):
                path.write_text("#!/bin/sh\n", encoding="utf-8")
                path.chmod(0o755)

            def run_gate() -> tuple[int, str]:
                script = (
                    "unset TAP_ROOT\n"
                    f'ROOT_FILE="{root_file}" TAP_FUNC="{tap_func}" LINK="{link}"\n'
                    f"{derivation}\n"
                    'printf "%s\\n" "$TAP_ROOT"\n'
                    f"{gate}\n"
                )
                proc = subprocess.run(
                    ["bash", "-c", script], capture_output=True, text=True, check=False
                )
                return proc.returncode, proc.stdout.splitlines()[
                    0
                ] if proc.stdout else ""

            # Persisted /srv prefix: tap path taken, prefix derived.
            root_file.write_text(f"{srv_root}\n", encoding="utf-8")
            link.symlink_to(tap_bin)
            rc, derived = run_gate()
            self.assertEqual(rc, 0)
            self.assertEqual(derived, str(srv_root))

            # Same tap tree, but the active link is the Nix binary.
            link.unlink()
            link.symlink_to(nix_bin)
            rc, derived = run_gate()
            self.assertNotEqual(rc, 0)
            self.assertEqual(derived, str(srv_root))

            # Legacy install predating the persisted file: prefix derived
            # from the active symlink target.
            root_file.unlink()
            link.unlink()
            link.symlink_to(tap_bin)
            rc, derived = run_gate()
            self.assertEqual(rc, 0)
            self.assertEqual(derived, str(srv_root))

            # No persisted root and no tap link: installer default applies.
            link.unlink()
            link.symlink_to(nix_bin)
            rc, derived = run_gate()
            self.assertNotEqual(rc, 0)
            self.assertEqual(derived, "/opt/gufo-tap")

    def test_gpu_device_warning_present(self):
        # Device-node warnings stay in both scripts. The installer's
        # render-GID check (usermod of root into render/video/kvm) is a
        # preserved #48 behaviour; gpasswd remapping remains banned.
        for text in (self.ct, self.install):
            self.assertIn("/dev/kfd", text)
            self.assertIn("/dev/dri/renderD", text)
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
        text = (
            self.catalog["description"]
            + " "
            + " ".join(n["text"] for n in self.catalog["notes"])
        ).lower()
        self.assertIn("ignores api keys", text)
        self.assertNotIn("requires a key", text)
        self.assertIn("48GB RAM", self.readme)
        self.assertNotIn(
            "32GB RAM + Strix Halo GPU |",
            self.readme.splitlines()[86] if len(self.readme.splitlines()) > 86 else "",
        )

    def test_ct_completion_note_states_no_key_generated(self):
        self.assertIn("ignores API keys", self.ct)
        self.assertNotIn("gufo.creds", self.ct)
        # No key is generated or passed by ct. The one legitimate
        # --api-key mention is the #51 migration strip that removes a
        # legacy key from an old env file before restarting on the
        # Debian package; it must never appear as a passed argument.
        self.assertNotIn("GUFO_SERVER_ARGS=--api-key", self.ct)
        self.assertNotIn("${GUFO_API_KEY}", self.ct)
        self.assertNotIn("--api-key ${", self.ct)


if __name__ == "__main__":
    unittest.main()

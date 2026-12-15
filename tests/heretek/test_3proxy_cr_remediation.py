#!/usr/bin/env python3
"""Regression tests for CodeRabbit threads on PR #855 (3proxy).

1. ct/3proxy.sh reported update success right after `systemctl restart`
   of a Type=simple unit, before 3proxy had opened its listeners. The
   updater must repeat the installer's service-state + configured-port
   readiness checks and fail when readiness never completes.
2. `3proxy_crypt` 1.0.5 takes one arg (NT hash) or two args
   (`<salt> <password>`, BLAKE2b output with a `CR:$3$` prefix); three
   args prints usage and yields no hash (verified in upstream
   src/3proxy_crypt.c @1.0.5). The catalog + installer notes documented
   the three-arg MD5 form, which cannot work.
3. The .deb seeds /etc/3proxy/3proxy.cfg (chroot wrapper) on first
   install (verified in the checksum-pinned 1.0.5 package), so the
   installer's post-dpkg `[[ ! -f cfg ]]` guard never wrote the flat
   default config on a fresh install. Operator-config existence must
   be recorded before dpkg runs.
4. The commented authentication example added second proxy/socks
   listeners beside the default `auth none`/`allow *` ones, leaving
   the open relay bound. Enabling auth must replace the defaults.
5. The package postinst starts the vendor unit; `enable --now` does
   not replace the running process, so the hardened unit never took
   effect until an explicit restart.
6. The readiness port parser anchored $-after-port, so valid options
   after -p (`proxy -p8080 -e192.0.2.1`) parsed no port and probed the
   default instead.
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
CT_PATH = REPO_ROOT / "ct" / "3proxy.sh"
INSTALL_PATH = REPO_ROOT / "install" / "3proxy-install.sh"
JSON_PATH = REPO_ROOT / "frontend" / "public" / "json" / "3proxy.json"


def extract_update_script(ct_text: str) -> str:
    match = re.search(r"(function update_script\(\) \{.*?\n\})", ct_text, re.S)
    if not match:
        raise AssertionError("update_script() not found in ct/3proxy.sh")
    return match.group(1)


def extract_config_template(install_text: str) -> str:
    start = install_text.index("cat <<'EOF' >/etc/3proxy/3proxy.cfg")
    end = install_text.index("\nEOF\n", start)
    return install_text[start:end]


def extract_port_sed_expr(install_text: str, var: str) -> str:
    match = re.search(var + r"=\"\$\(sed -n '([^']+)'", install_text)
    if not match:
        raise AssertionError(f"port-parse sed for {var} not found")
    return match.group(1)


def run_sed_expr(expr: str, cfg: Path) -> str:
    out = subprocess.run(
        ["sed", "-n", expr, str(cfg)], capture_output=True, text=True, timeout=30
    )
    lines = [line for line in out.stdout.splitlines() if line]
    return lines[-1] if lines else ""


HARNESS = r"""
export CALL_LOG="__CALL_LOG__"
export CFG="__CFG__"
STD=""
header_info() { :; }
check_container_storage() { :; }
check_container_resources() { :; }
msg_info() { echo "INFO: $*"; }
msg_ok() { echo "OK: $*"; }
msg_error() { echo "ERROR: $*" >&2; }
dpkg() {
  echo "dpkg $*" >>"$CALL_LOG"
  case " $* " in
    *" --print-architecture "*) echo "amd64" ;;
  esac
  [[ "${FAKE_DPKG_RC:-0}" != "0" && "$*" == *"-i "* ]] && return "$FAKE_DPKG_RC"
  return 0
}
curl() {
  echo "curl $*" >>"$CALL_LOG"
  local prev="" arg
  for arg in "$@"; do
    if [[ "$prev" == "-o" ]]; then printf 'fake-deb\n' >"$arg"; fi
    prev="$arg"
  done
  return 0
}
sha256sum() { echo "sha256sum $*" >>"$CALL_LOG"; return 0; }
apt-get() { echo "apt-get $*" >>"$CALL_LOG"; return 0; }
systemctl() {
  echo "systemctl $*" >>"$CALL_LOG"
  if [[ "${1:-}" == "restart" ]]; then return "${FAKE_RESTART_RC:-0}"; fi
  return "${FAKE_ACTIVE_RC:-0}"
}
timeout() {
  echo "timeout $*" >>"$CALL_LOG"
  SECONDS=$((SECONDS + 10))
  [[ "${FAKE_TCP_OK:-0}" == "1" ]]
}
sleep() { return 0; }
"""


class UpdateReadinessTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.cfg = base / "3proxy.cfg"
        self.cfg.write_text(
            "proxy -p18080 -e192.0.2.1\nsocks -p11080 -e192.0.2.1\n",
            encoding="utf-8",
        )
        self.call_log = base / "calls.log"
        self.call_log.touch()
        harness = HARNESS.replace("__CALL_LOG__", str(self.call_log)).replace(
            "__CFG__", str(self.cfg)
        )
        body = extract_update_script(CT_PATH.read_text(encoding="utf-8"))
        body = body.replace("/etc/3proxy/3proxy.cfg", str(self.cfg))
        script = base / "run-update.sh"
        script.write_text(
            "#!/usr/bin/env bash\nset -e\n"
            + harness
            + "\n"
            + body
            + "\nupdate_script\n",
            encoding="utf-8",
        )
        self.script = script

    def run_update(self, env_extra=None):
        env = dict(os.environ)
        for key in ("FAKE_TCP_OK", "FAKE_ACTIVE_RC", "FAKE_RESTART_RC", "FAKE_DPKG_RC"):
            env.pop(key, None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["/bin/bash", str(self.script)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def calls(self):
        return self.call_log.read_text(encoding="utf-8")

    def test_update_success_requires_healthy_listeners_on_configured_ports(self):
        result = self.run_update({"FAKE_TCP_OK": "1"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Updated successfully!", result.stdout)
        calls = self.calls()
        self.assertIn("systemctl restart 3proxy", calls)
        # Ports come from the operator config (-p value parsed even
        # though -e follows it), not the 3128/1080 defaults.
        self.assertIn("/dev/tcp/127.0.0.1/18080", calls)
        self.assertIn("/dev/tcp/127.0.0.1/11080", calls)
        self.assertLess(
            calls.index("systemctl restart 3proxy"),
            calls.index("/dev/tcp/127.0.0.1/18080"),
        )

    def test_update_fails_when_proxy_never_becomes_healthy(self):
        result = self.run_update({"FAKE_TCP_OK": "0"})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("did not become healthy", result.stderr)
        self.assertNotIn("Updated successfully!", result.stdout)


class PortParserTests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_PATH.read_text(encoding="utf-8")

    def parse(self, var, content):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "3proxy.cfg"
            cfg.write_text(content, encoding="utf-8")
            return run_sed_expr(extract_port_sed_expr(self.install, var), cfg)

    def test_option_after_port_still_parses(self):
        self.assertEqual(
            self.parse("parsed_http_port", "proxy -p8080 -e192.0.2.1\n"), "8080"
        )
        self.assertEqual(
            self.parse("parsed_socks_port", "socks -p1081 -e192.0.2.1\n"), "1081"
        )

    def test_option_before_port_and_separated_value_parse(self):
        self.assertEqual(
            self.parse("parsed_http_port", "proxy -e10.0.0.1 -p8081\n"), "8081"
        )
        self.assertEqual(
            self.parse("parsed_http_port", "proxy -p 8082 -e10.0.0.1\n"), "8082"
        )

    def test_comment_port_is_ignored_and_last_entry_wins(self):
        self.assertEqual(
            self.parse("parsed_http_port", "proxy -p3128 # old -p9999\n"), "3128"
        )
        self.assertEqual(
            self.parse("parsed_http_port", "proxy -p3128\nproxy -p8080 -e192.0.2.1\n"),
            "8080",
        )


class InstallFlowTests(unittest.TestCase):
    def setUp(self):
        self.install = INSTALL_PATH.read_text(encoding="utf-8")
        self.template = extract_config_template(self.install)

    def test_operator_config_recorded_before_dpkg(self):
        record_at = self.install.index('PROXY3_CONFIG_PREEXISTED="0"')
        dpkg_at = self.install.index("dpkg -i --force-confold")
        guard_at = self.install.index(
            'if [[ "${PROXY3_CONFIG_PREEXISTED}" != "1" ]]; then'
        )
        self.assertLess(record_at, dpkg_at)
        self.assertLess(dpkg_at, guard_at)

    def test_restart_after_unit_install_before_readiness(self):
        reload_at = self.install.index("systemctl daemon-reload")
        restart_at = self.install.index("systemctl restart 3proxy", reload_at)
        healthy_at = self.install.index("Waiting for 3proxy to become healthy")
        self.assertLess(reload_at, restart_at)
        self.assertLess(restart_at, healthy_at)

    def test_template_has_single_listeners_and_no_commented_duplicates(self):
        active = [
            line
            for line in self.template.splitlines()
            if re.match(r"^(proxy|socks)\s", line)
        ]
        self.assertEqual(active, ["proxy -p3128", "socks -p1080"])
        self.assertNotIn("# proxy -p", self.template)
        self.assertNotIn("# socks -p", self.template)
        # Header must say the defaults are replaced, not kept.
        self.assertIn('"auth none" below to "auth strong"', self.template)

    def test_crypt_guidance_uses_two_argument_form(self):
        for text in (self.install, JSON_PATH.read_text(encoding="utf-8")):
            self.assertNotIn("3proxy_crypt md5", text)
            self.assertNotIn("CR:<md5-hash>", text)
        self.assertIn("3proxy_crypt <salt> <password>", self.install)
        self.assertIn('users "alice:CR:$3$<salt>$<hash>"', self.template)
        data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
        notes = " ".join(note["text"] for note in data["notes"])
        self.assertIn("3proxy_crypt <salt> <password>", notes)
        self.assertIn('users "alice:CR:$3$<salt>$<hash>"', notes)


class SyntaxTests(unittest.TestCase):
    def test_scripts_parse(self):
        for path in (CT_PATH, INSTALL_PATH):
            result = subprocess.run(
                ["/bin/bash", "-n", str(path)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()

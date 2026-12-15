#!/usr/bin/env python3
"""Regression tests for code-server installer (#765 CodeRabbit).

The readiness probes must target the listener from the effective
code-server config (bind-addr + cert/TLS mode), not a hardcoded
127.0.0.1:8080. An operator who changes bind-addr to 0.0.0.0:9090 (or
enables TLS) would otherwise make every update roll back a healthy
release. The installer preserves an existing config.yaml and the
systemd unit reads it, so probes derive their target from it.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SCRIPT = REPO_ROOT / "install" / "code-server-install.sh"
CT_SCRIPT = REPO_ROOT / "ct" / "code-server.sh"


def _between(text: str, start: str, end: str) -> str:
    i = text.index(start)
    j = text.index(end, i)
    return text[i:j]


def _heredoc_body(install: str, marker: str) -> str:
    start = install.index(marker)
    return install[start : install.index("\nEOF\n", start)]


class CodeServerCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")

    def test_readiness_probes_use_configured_listener(self) -> None:
        # Both probe sites (updater heredoc rollback gate + installer
        # post-enable gate) derive their target from the config, and no
        # hardcoded loopback 8080 probe remains.
        self.assertNotIn("http://127.0.0.1:8080/login", self.install)
        updater = _heredoc_body(
            self.install, "cat <<'EOF' >/usr/local/bin/code-server-update"
        )
        self.assertIn("cs_probe_url", updater)
        self.assertIn(
            "cs_probe_url",
            self.install.split("chmod +x /usr/local/bin/code-server-update", 1)[1],
        )
        # Both copies (updater heredoc + installer) must carry the
        # YAML-aware parsing and the complete localhost:8080 default.
        self.assertEqual(
            self.install.count('local hostport="${bind_raw:-localhost:8080}"'), 2
        )
        self.assertEqual(self.install.count('cert_raw="${cert_raw,,}"'), 2)
        self.assertEqual(self.install.count("%%[[:space:]]#*"), 4)

    def test_probe_url_derivation_behaviour(self) -> None:
        # Extract cs_probe_url + cs_probe_ready from the embedded
        # updater and exercise them against configs covering: preserved
        # non-default port, default bind, TLS on, TLS off, proxied
        # (loopback bind), and bracketed-IPv6 bind.
        updater = _heredoc_body(
            self.install, "cat <<'EOF' >/usr/local/bin/code-server-update"
        )
        helpers = _between(updater, "cs_probe_url() {", '\nrequested="${1:-latest}"')
        cases = {
            "port9090": (
                "bind-addr: 0.0.0.0:9090\nauth: password\ncert: false\n",
                "http://127.0.0.1:9090/login",
            ),
            "default": (
                "bind-addr: 0.0.0.0:8080\ncert: false\n",
                "http://127.0.0.1:8080/login",
            ),
            "tls": (
                "bind-addr: 0.0.0.0:8443\ncert: true\n",
                "https://127.0.0.1:8443/login",
            ),
            "nocolonport": (
                "bind-addr: 127.0.0.1:12321\n",
                "http://127.0.0.1:12321/login",
            ),
            "ipv6": (
                "bind-addr: '[::]:9091'\ncert: false\n",
                "http://127.0.0.1:9091/login",
            ),
            "cert-inline-comment": (
                "bind-addr: 0.0.0.0:9090\ncert: false # HTTP, no TLS\n",
                "http://127.0.0.1:9090/login",
            ),
            "cert-double-quoted": (
                'bind-addr: 0.0.0.0:9090\ncert: "false"\n',
                "http://127.0.0.1:9090/login",
            ),
            "cert-single-quoted": (
                "bind-addr: 0.0.0.0:9090\ncert: 'false'\n",
                "http://127.0.0.1:9090/login",
            ),
            "cert-true-comment": (
                "bind-addr: 0.0.0.0:8443\ncert: true # TLS enabled\n",
                "https://127.0.0.1:8443/login",
            ),
            "cert-path": (
                "bind-addr: 0.0.0.0:8443\ncert: /etc/ssl/code-server.pem # TLS\n",
                "https://127.0.0.1:8443/login",
            ),
            "cert-upper-false": (
                "bind-addr: 0.0.0.0:9090\ncert: FALSE\n",
                "http://127.0.0.1:9090/login",
            ),
            "bind-inline-comment": (
                "bind-addr: 0.0.0.0:9090 # LAN only\ncert: false\n",
                "http://127.0.0.1:9090/login",
            ),
            "bind-quoted-comment": (
                'bind-addr: "0.0.0.0:9090" # LAN only\ncert: false\n',
                "http://127.0.0.1:9090/login",
            ),
            "omitted-bind": (
                "auth: password\ncert: false\n",
                "http://localhost:8080/login",
            ),
            "omitted-bind-tls": (
                "cert: true\n",
                "https://localhost:8080/login",
            ),
            "empty-config": (
                "",
                "http://localhost:8080/login",
            ),
            "port-only-bind": (
                "bind-addr: 18080\ncert: false\n",
                "http://127.0.0.1:18080/login",
            ),
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = root / "probe.sh"
            script.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\n"
                + helpers
                + '\nfor c in "$@"; do cs_probe_url "$c"; echo; done\n',
                encoding="utf-8",
            )
            paths = []
            expected = []
            for name, (content, url) in cases.items():
                p = root / f"{name}.yaml"
                p.write_text(content, encoding="utf-8")
                paths.append(str(p))
                expected.append(url)
            script.chmod(0o755)
            r = subprocess.run(
                ["bash", str(script), *paths],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual([l for l in r.stdout.splitlines() if l.strip()], expected)

    def test_both_probe_copies_handle_yaml_and_default(self) -> None:
        # The updater heredoc and the installer-proper probe are two
        # copies of cs_probe_url; both must parse YAML values and use
        # the complete localhost:8080 default.
        starts = []
        idx = 0
        while True:
            try:
                idx = self.install.index("cs_probe_url() {", idx)
            except ValueError:
                break
            starts.append(idx)
            idx += 1
        self.assertEqual(len(starts), 2)
        helpers = []
        for s in starts:
            end = self.install.index("cs_probe_ready() {", s)
            helpers.append(self.install[s:end])
        cases = {
            "bind-quoted-comment": 'bind-addr: "0.0.0.0:9090" # LAN\ncert: false\n',
            "cert-inline-comment": "bind-addr: 0.0.0.0:9090\ncert: false # HTTP\n",
            "cert-quoted": 'bind-addr: 0.0.0.0:9090\ncert: "false"\n',
            "omitted-bind": "cert: false\n",
        }
        expected = [
            "http://127.0.0.1:9090/login",
            "http://127.0.0.1:9090/login",
            "http://127.0.0.1:9090/login",
            "http://localhost:8080/login",
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for hi, helper in enumerate(helpers):
                script = root / f"probe{hi}.sh"
                script.write_text(
                    "#!/usr/bin/env bash\nset -euo pipefail\n"
                    + helper
                    + '\nfor c in "$@"; do cs_probe_url "$c"; echo; done\n',
                    encoding="utf-8",
                )
                paths = []
                for name, content in cases.items():
                    p = root / f"{name}.yaml"
                    p.write_text(content, encoding="utf-8")
                    paths.append(str(p))
                script.chmod(0o755)
                r = subprocess.run(
                    ["bash", str(script), *paths],
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(
                    [l for l in r.stdout.splitlines() if l.strip()],
                    expected,
                    f"probe copy {hi}",
                )

    def test_updater_probe_targets_configured_port_behaviour(self) -> None:
        # End-to-end on the embedded updater (fakes for curl/systemctl/
        # tar/etc.): with a preserved config on :9090 and the fake
        # listener answering only there, the update must succeed (no
        # rollback). Pre-fix the hardcoded :8080 probe always failed
        # and the healthy release was rolled back.
        updater = _heredoc_body(
            self.install, "cat <<'EOF' >/usr/local/bin/code-server-update"
        )
        body = updater.split("\n", 1)[1]
        fake_curl = r"""#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$FAKE_LOG"
url=""; out=""; prev=""
for a in "$@"; do
  case "$a" in http*://*) url="$a" ;; esac
  if [[ "$prev" == "-o" ]]; then out="$a"; fi
  prev="$a"
done
case "$url" in
  *api.github.com/repos/coder/code-server/releases/latest*)
    printf '{"tag_name":"v9.9.9"}\n' ;;
  *api.github.com/repos/coder/code-server/releases/tags/v9.9.9*)
    printf '{"assets":[{"name":"%s","digest":"sha256:%s"}]}\n' "$FAKE_ASSET" "$FAKE_SHA" ;;
  *127.0.0.1:9090/login*)
    exit 0 ;;
  *127.0.0.1:8080/login*)
    echo "refused:8080" >>"$FAKE_LOG"; exit 7 ;;
  *github.com/coder/code-server/releases/download*)
    printf 'fake-tarball\n' >"$out" ;;
  *) exit 7 ;;
esac
"""
        fake_systemctl = """#!/usr/bin/env bash
printf 'systemctl %s\\n' "$*" >>"$FAKE_LOG"
case "$*" in *is-active*) exit 0 ;; *) exit 0 ;; esac
"""
        fake_tar = r"""#!/usr/bin/env bash
dest=""
prev=""
for a in "$@"; do if [[ "$prev" == "-C" ]]; then dest="$a"; fi; prev="$a"; done
mkdir -p "$dest/code-server-9.9.9-linux-amd64/bin"
printf '#!/bin/sh\nexit 0\n' >"$dest/code-server-9.9.9-linux-amd64/bin/code-server"
chmod +x "$dest/code-server-9.9.9-linux-amd64/bin/code-server"
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bindir = root / "bin"
            bindir.mkdir()
            opt = root / "opt-code-server"
            opt.mkdir(parents=True)
            (opt / "current").mkdir()
            cfgdir = root / "cfg"
            cfgdir.mkdir()
            (cfgdir / "config.yaml").write_text(
                "bind-addr: 0.0.0.0:9090\nauth: password\ncert: false\n",
                encoding="utf-8",
            )
            home = root / "home"
            home.mkdir()
            fake_jq = r"""#!/usr/bin/env bash
# Pass-through jq stub: -r '.tag_name' -> v9.9.9; asset-digest query ->
# the FAKE_SHA digest. Anything else just echoes stdin (unused).
input="$(cat)"
case "$*" in
  *tag_name*) printf 'v9.9.9\n' ;;
  *digest*) printf 'sha256:%s\n' "$FAKE_SHA" ;;
  *) printf '%s\n' "$input" ;;
esac
"""
            # Deterministic architecture: stub uname so an ARM64 dev
            # host still selects the amd64 fixture (FAKE_ASSET/fake
            # tar tree below are amd64) instead of the real `uname -m`.
            fake_uname = "#!/usr/bin/env bash\nprintf 'x86_64\\n'\n"
            for name, text in (
                ("curl", fake_curl),
                ("systemctl", fake_systemctl),
                ("tar", fake_tar),
                ("sleep", "#!/usr/bin/env bash\nexit 0\n"),
                ("jq", fake_jq),
                ("uname", fake_uname),
            ):
                p = bindir / name
                p.write_text(text, encoding="utf-8")
                p.chmod(0o755)
            body = body.replace("/opt/code-server", str(opt))
            body = body.replace(
                "/usr/local/bin/code-server", str(root / "bin" / "code-server-link")
            )
            body = body.replace(
                "/var/lib/code-server/.config/code-server/config.yaml",
                str(cfgdir / "config.yaml"),
            )
            pass  # CS_CONFIG env (set below) redirects the default config path
            script = root / "updater.sh"
            script.write_text(body, encoding="utf-8")
            env = dict(os.environ)
            env["PATH"] = f"{bindir}:{env.get('PATH', '')}"
            env["FAKE_LOG"] = str(root / "calls.log")
            env["FAKE_ASSET"] = "code-server-9.9.9-linux-amd64.tar.gz"
            sha_src = root / "asset.tar.gz"
            sha_src.write_bytes(b"fake-tarball\n")
            import hashlib

            env["FAKE_SHA"] = hashlib.sha256(sha_src.read_bytes()).hexdigest()
            env["HOME"] = str(home)
            env["CS_CONFIG"] = str(cfgdir / "config.yaml")
            r = subprocess.run(
                ["bash", str(script)],
                capture_output=True,
                text=True,
                timeout=60,
                env=env,
            )
            log = (
                (root / "calls.log").read_text(encoding="utf-8")
                if (root / "calls.log").exists()
                else ""
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr + log)
            self.assertIn("Installed code-server 9.9.9", r.stdout)
            self.assertNotIn("refused:8080", log)
            self.assertNotIn("rolling back", r.stdout + r.stderr)

    def test_syntax(self) -> None:
        for s in (CT_SCRIPT, INSTALL_SCRIPT):
            r = subprocess.run(["bash", "-n", str(s)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"{s}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()

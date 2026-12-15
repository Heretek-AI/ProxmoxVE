#!/usr/bin/env python3
"""Regression tests for the imgproxy LXC installer (issue #407).

imgproxy publishes no release archives or packages -- only the GHCR
container image -- so the installer deploys the pinned image layers
instead of a tarball. These tests pin the guarantees that follow from
that: the manifest digest is verified before any layer is trusted,
every layer blob is checksum-verified before the staged bundle is
swapped in, a failed deploy/update leaves the running installation
untouched (updates never stop the service before deploy), operator
configuration in /etc/imgproxy.rc survives updates, health probes
honour an operator-set IMGPROXY_BIND and are time-bounded, and the
catalog documents the unsigned-by-default / SSRF defaults.
"""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CT_SCRIPT = REPO_ROOT / "ct" / "imgproxy.sh"
INSTALL_SCRIPT = REPO_ROOT / "install" / "imgproxy-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "imgproxy.json"

EXPECTED_DIGESTS = {
    "IMGPROXY_MANIFEST_AMD64": "sha256:8d71f0d4938bd8746361cedf0651376d5421686082336a167f4107da359be401",
    "IMGPROXY_MANIFEST_ARM64": "sha256:24049d7b9b9726f2a8db9f17ac06c1acceb51a77676811b8ff4826c97347c117",
    "IMGPROXY_BINARY_LAYER_AMD64": "sha256:e8b46956cfbc959a6af58822129b5ed794ea306bad5a9635efdf922cf1b087bc",
    "IMGPROXY_LIB_LAYER_AMD64": "sha256:3e3a0a5c840a91df31b51541945e123d82a2a76fd84a1ed57a3bdc537777d473",
    "IMGPROXY_BINARY_LAYER_ARM64": "sha256:23d2ce8ff12b84086a080009a59c32e298dd747ed525e1f78ea7e575be75650d",
    "IMGPROXY_LIB_LAYER_ARM64": "sha256:88c78b296de7f6380e9d256f6ef40132abec1f1013191775bfafbda866ab2795",
    "IMGPROXY_NOTICE_LAYER_AMD64": "sha256:c5e6fc89dfde8ddb291891529baaf71cf67bf00df3c52575fb079d2fbe212f4a",
    "IMGPROXY_NOTICE_LAYER_ARM64": "sha256:dcd2d52bf784ece5ad5fc5cb23dd3d7a055b418c43060b0a11ae66981d072438",
}


def _update_function(text: str) -> str:
    start = text.index("function update_script()")
    end = text.index("\n}\n", start)
    return text[start:end]


def _pinned_digests(text: str) -> dict[str, str]:
    return {
        name: value
        for name, value in re.findall(
            r'(IMGPROXY_(?:MANIFEST|BINARY_LAYER|LIB_LAYER|NOTICE_LAYER)_(?:AMD64|ARM64))="(sha256:[0-9a-f]{64})"',
            text,
        )
    }


class ImgproxyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ct = CT_SCRIPT.read_text(encoding="utf-8")
        cls.install = INSTALL_SCRIPT.read_text(encoding="utf-8")
        cls.update = _update_function(cls.ct)

    def test_ct_first_lines_are_fixed_heretek_pattern(self) -> None:
        lines = self.ct.splitlines()
        self.assertTrue(lines[0].startswith("#!/usr/bin/env bash"))
        self.assertIn("/refs/heads/main}", lines[1])
        self.assertIn("Heretek-AI/ProxmoxVE", lines[1])
        self.assertIn("COMMUNITY_SCRIPTS_CORE_DIR", lines[2])
        self.assertIn("community-scripts/core/main", lines[3])
        # No ASCII banner: core only serves banners for its own catalogue.
        self.assertNotIn("██", self.ct)

    def test_pinned_digests_match_upstream_and_both_scripts(self) -> None:
        self.assertEqual(_pinned_digests(self.ct), EXPECTED_DIGESTS)
        self.assertEqual(_pinned_digests(self.install), EXPECTED_DIGESTS)
        self.assertIn('IMGPROXY_VERSION="4.0.27"', self.ct)
        self.assertIn('IMGPROXY_VERSION="4.0.27"', self.install)

    def test_install_deploys_via_verified_helper_not_docker(self) -> None:
        # The pinned digests are passed to the checksum-verifying
        # deploy helper; no Docker daemon is involved.
        self.assertIn("/usr/local/bin/imgproxy-deploy", self.install)
        self.assertNotIn("apt-get install -y docker", self.install)
        self.assertNotIn("apt-get install -y podman", self.install)
        self.assertIn("sha256sum -c --quiet -", self.install)
        self.assertIn("ghcr.io/v2/imgproxy/imgproxy/manifests/", self.install)
        self.assertIn("ghcr.io/v2/imgproxy/imgproxy/blobs/", self.install)
        # Manifest is verified before any layer blob is fetched.
        manifest_check = self.install.index(
            "SHA-256 mismatch for the imgproxy image manifest"
        )
        first_blob_call = self.install.index(
            'deploy_fetch_blob "${IMGPROXY_BINARY_LAYER}"'
        )
        self.assertLess(manifest_check, first_blob_call)
        # Layers are verified before the staged bundle is swapped in.
        swap = self.install.index('mv "${IMGPROXY_STAGE}" "${IMGPROXY_ROOT}"')
        self.assertIn(
            'mv "${IMGPROXY_ROOT}" "${IMGPROXY_PREVIOUS}"', self.install[:swap]
        )
        self.assertLess(self.install.index("sha256sum -c --quiet -"), swap)

    def test_deploy_helper_refuses_on_mismatch_and_restores_on_failure(self) -> None:
        self.assertIn("Refusing to deploy", self.install)
        self.assertIn("trap deploy_cleanup_on_exit EXIT", self.install)
        self.assertIn("${IMGPROXY_PREVIOUS}", self.install)
        # A failed deploy before the swap must not touch the live bundle.
        self.assertIn(
            'if [[ "${status}" -ne 0 && "${IMGPROXY_SWAPPED}" -eq 1 ]]', self.install
        )
        # HTTPS only, and unsupported architectures fail closed.
        self.assertIn("--proto '=https'", self.install)
        self.assertIn("Unsupported architecture", self.install)

    def test_update_never_stops_service_before_deploy(self) -> None:
        deploy = self.update.index("/usr/local/bin/imgproxy-deploy")
        # The first restart is inside the rollback helper (only used on
        # failure); the post-deploy restart must follow the deploy.
        restart = self.update.index('msg_info "Restarting imgproxy Service"')
        self.assertLess(deploy, restart)
        self.assertNotIn("systemctl stop", self.update)
        # A failed deploy exits non-zero and never continues to restart.
        self.assertIn("the running installation was left untouched", self.update)
        # The previous bundle is dropped only after a healthy update.
        healthy = self.update.index('msg_ok "imgproxy is healthy"')
        cleanup = self.update.index("rm -rf /opt/imgproxy.previous")
        self.assertLess(healthy, cleanup)

    def test_update_reads_operator_bind_for_readiness(self) -> None:
        self.assertIn('local IMGPROXY_BIND_VALUE=":8080"', self.update)
        self.assertIn('IMGPROXY_BIND_VALUE="$_parsed_bind"', self.update)
        self.assertIn('IMGPROXY_BIND="$IMGPROXY_BIND_VALUE" timeout', self.update)
        self.assertIn("/opt/imgproxy/bin/imgproxy health", self.update)
        parse = self.update.index("export[[:space:]]\\+IMGPROXY_BIND=")
        health = self.update.index("/opt/imgproxy/bin/imgproxy health")
        self.assertLess(parse, health)

    def test_bind_parse_block_behavior(self) -> None:
        # Execute the extracted parse block against sample configs:
        # default :8080, plain/quoted operator values honoured,
        # commented-out lines ignored, last export wins.
        start = self.update.index('local IMGPROXY_BIND_VALUE=":8080"')
        end_marker = 'IMGPROXY_BIND_VALUE="$_parsed_bind"\n    fi\n  fi'
        end = self.update.index(end_marker, start) + len(end_marker)
        block = self.update[start:end]
        cases = [
            ("", ":8080"),
            ("export IMGPROXY_BIND=:9090\n", ":9090"),
            ('export IMGPROXY_BIND=":9090"\n', ":9090"),
            ("export IMGPROXY_BIND=':9090'\n", ":9090"),
            ("# export IMGPROXY_BIND=:9090\n", ":8080"),
            ("export IMGPROXY_BIND=:9090 # ops\n", ":9090"),
            (
                "export IMGPROXY_BIND=:7070\nexport IMGPROXY_BIND=:9090\n",
                ":9090",
            ),
        ]
        for conf_text, expected in cases:
            with self.subTest(conf=conf_text):
                with tempfile.TemporaryDirectory() as tmp:
                    conf = Path(tmp) / "imgproxy.rc"
                    conf.write_text(conf_text, encoding="utf-8")
                    body = block.replace("/etc/imgproxy.rc", str(conf))
                    script = (
                        "f() {\n"
                        + body
                        + "\nprintf '%s' \"$IMGPROXY_BIND_VALUE\"\n}\nf\n"
                    )
                    result = subprocess.run(
                        ["bash", "-c", script],
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    self.assertEqual(
                        result.returncode, 0, result.stdout + result.stderr
                    )
                    self.assertEqual(result.stdout.strip(), expected)

    def test_install_bounds_health_check_and_never_zero_timeout(self) -> None:
        self.assertIn(
            'IMGPROXY_BIND=:8080 timeout --signal=TERM "${IMGPROXY_CURL_MAX_TIME}s" /opt/imgproxy/bin/imgproxy health',
            self.install,
        )
        self.assertIn("IMGPROXY_HEALTH_DEADLINE=$((SECONDS + 30))", self.install)
        self.assertIn("while ((SECONDS < IMGPROXY_HEALTH_DEADLINE))", self.install)
        self.assertIn("if ((IMGPROXY_TIME_LEFT <= 0)); then", self.install)
        self.assertLess(
            self.install.index("if ((IMGPROXY_TIME_LEFT <= 0)); then"),
            self.install.index("IMGPROXY_CURL_MAX_TIME"),
        )

    def test_operator_config_is_preserved(self) -> None:
        # The deploy carries the operator rc forward (attributes
        # preserved via cp -aL) instead of baking a fresh template over
        # it; /etc/imgproxy.rc is the stable source: never rewritten,
        # regular files never replaced, the default bundle symlink is
        # migrated to a regular file. A fresh install still links it.
        self.assertIn("cp -aL", self.install)
        self.assertIn("IMGPROXY_RC_SOURCE", self.install)
        self.assertIn(
            'ln -s "${IMGPROXY_ROOT}/etc/imgproxy.rc" /etc/imgproxy.rc', self.install
        )
        # The only /etc/imgproxy.rc write is the atomic migration mv.
        self.assertIn(
            'mv "/etc/.imgproxy.rc.migrated.$$" /etc/imgproxy.rc', self.install
        )

    def test_catalog_documents_unsigned_and_ssrf_defaults(self) -> None:
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.assertEqual(catalog["slug"], "imgproxy")
        self.assertEqual(catalog["interface_port"], 8080)
        self.assertEqual(catalog["install_methods"][0]["resources"]["os"], "Debian")
        self.assertEqual(catalog["config_path"], "/etc/imgproxy.rc")
        notes = "\n".join(note["text"] for note in catalog["notes"])
        self.assertIn("IMGPROXY_KEY", notes)
        self.assertIn("IMGPROXY_SALT", notes)
        self.assertIn("trusted network", notes)
        self.assertIn("IMGPROXY_ALLOW_PRIVATE_SOURCE_ADDRESSES", notes)
        self.assertIn("/etc/imgproxy.rc", notes)
        self.assertIn(":8080/health", notes)

    def test_scripts_syntax_and_catalog_valid_json(self) -> None:
        json.loads(CATALOG.read_text(encoding="utf-8"))
        for script in (CT_SCRIPT, INSTALL_SCRIPT):
            result = subprocess.run(
                ["bash", "-n", str(script)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"{script}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()

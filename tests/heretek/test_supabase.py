#!/usr/bin/env python3
"""Tests for the Supabase LXC installer (ct/supabase.sh + install/supabase-install.sh).

Covers the ct header/NSAPP pin/resources, the pinned upstream
self-hosted/v0.8.6 Compose shape (eleven digest-pinned services,
loopback-bound Supavisor ports, generated secrets + HS256 legacy API
keys, preserved .env, bounded gateway probe), the catalog metadata and
E2E waiver, and the supabase-update behavior (latest-tag resolution,
digest verification, pull-before-stop, pin moves, rollback and marker
resume). Stdlib only.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import re
import shlex
import shutil
import subprocess
import tempfile
import sys
import unittest
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _updater_harness import UpdaterSandbox, extract_heredoc  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
CT = REPO_ROOT / "ct" / "supabase.sh"
INSTALL = REPO_ROOT / "install" / "supabase-install.sh"
CATALOG = REPO_ROOT / "frontend" / "public" / "json" / "supabase.json"
REGISTRY = REPO_ROOT / "tests" / "heretek" / "e2e_waivers.json"
ZTNET = REPO_ROOT / "ct" / "ztnet.sh"

OLD_RELEASE = "v0.8.6"
NEW_RELEASE = "v0.8.7"
MARKER_REL = "opt/supabase/.update-in-progress"
INACTIVE = [{"match": "is-active", "exit": 3}]

PIN_KEYS = (
    "STUDIO",
    "ENVOY",
    "GOTRUE",
    "POSTGREST",
    "REALTIME",
    "STORAGE",
    "IMGPROXY",
    "POSTGRES_META",
    "EDGE_RUNTIME",
    "POSTGRES",
    "SUPAVISOR",
)
SERVICES = (
    "studio",
    "api-gw",
    "auth",
    "rest",
    "realtime",
    "storage",
    "imgproxy",
    "meta",
    "functions",
    "db",
    "supavisor",
)
SERVICE_KEYS = dict(
    zip(
        SERVICES,
        (
            "STUDIO",
            "ENVOY",
            "GOTRUE",
            "POSTGREST",
            "REALTIME",
            "STORAGE",
            "IMGPROXY",
            "POSTGRES_META",
            "EDGE_RUNTIME",
            "POSTGRES",
            "SUPAVISOR",
        ),
    )
)
EXPECTED_DIGESTS = {
    "STUDIO": "supabase/studio:2026.11.30-sha-2135b29@sha256:4f8a96d736c1bfb5a5459c4027961b40ea5d58c8326cf7ccdd161a8f9a818925",
    "ENVOY": "envoyproxy/envoy:v1.39.6@sha256:1fde8efee875e4e4f6a39a90fe49d9338e1caacce5762034ef9fb4bbb9ad6aed",
    "GOTRUE": "supabase/gotrue:v2.199.0@sha256:85c8323c05854ba911a8b2968c513e7e1b4cf7ebf75a30124ae923e7127cf01f",
    "POSTGREST": "postgrest/postgrest:v14.18@sha256:c7cd7e265a85b05248abf53f4473fcec7e327c282d0bd0cf60f1551996d09fcf",
    "REALTIME": "supabase/realtime:v2.177.1@sha256:d7592d8b5dc9dff915ffe4494b32b55cd3e3453f8a60a36ca24e0a97d46b600d",
    "STORAGE": "supabase/storage-api:v1.98.7@sha256:4d72e2a446855a8c5e9c91b5772b39a28e9f492ef032bb30f2bb9e9749efca6f",
    "IMGPROXY": "ghcr.io/imgproxy/imgproxy:v4.0.25@sha256:cad8bfc8031d75efaeab622454f62a3e10dd1fe3a21056d40ab67aed812388cb",
    "POSTGRES_META": "supabase/postgres-meta:v0.100.1@sha256:fb86956e979d155e44db9ab3a410177de84030472f71ef9119969c2cd50cc025",
    "EDGE_RUNTIME": "supabase/edge-runtime:v1.79.2@sha256:24e7dcf98a5da18ee8bbb2f7ed9de8852bdc482a276d07a4a28312fc12b91deb",
    "POSTGRES": "supabase/postgres:17.6.1.136@sha256:f371b5f3f2ac0a05703f33d6e6134515fb2498cab708fb948a0aeb7481467c00",
    "SUPAVISOR": "supabase/supavisor:2.10.2@sha256:f3b520dbbb6cac7963d82a59c853346e69d0fe1d1900128cfe104a1a0b0832cf",
}
NEW_IMAGES = {
    "studio": "supabase/studio:2026.12.07-sha-deadbee",
    "api-gw": "envoyproxy/envoy:v1.40.0",
    "auth": "supabase/gotrue:v2.200.0",
    "rest": "postgrest/postgrest:v14.19",
    "realtime": "supabase/realtime:v2.178.0",
    "storage": "supabase/storage-api:v1.99.0",
    "imgproxy": "ghcr.io/imgproxy/imgproxy:v4.1.0",
    "meta": "supabase/postgres-meta:v0.101.0",
    "functions": "supabase/edge-runtime:v1.80.0",
    "db": "supabase/postgres:17.7.0.1",
    "supavisor": "supabase/supavisor:2.11.0",
}
NEW_DIGESTS = {
    key: "sha256:" + format(index + 1, "x") * 64 for index, key in enumerate(PIN_KEYS)
}
TAGS_OUTPUT = (
    "1111111111111111111111111111111111111111\trefs/tags/self-hosted/v0.8.5\n"
    "2222222222222222222222222222222222222222\trefs/tags/self-hosted/v0.8.6\n"
    "3333333333333333333333333333333333333333\trefs/tags/self-hosted/v0.8.7\n"
)


def compose_fixture(images=None) -> str:
    images = images or NEW_IMAGES
    lines = ["services:"]
    for service in SERVICES:
        lines += [f"  {service}:", f"    image: {images[service]}"]
    return "\n".join(lines) + "\n"


def env_fixture(release: str, pins: dict[str, str]) -> str:
    lines = [
        "# test environment",
        f"SUPABASE_RELEASE={release}",
    ]
    lines += [f"SUPABASE_IMAGE_{key}={pins[key]}" for key in PIN_KEYS]
    lines += [
        "API_GW_HTTP_PORT=18136",
        "POSTGRES_PASSWORD=keep-postgres-password",
        "JWT_SECRET=keep-jwt-secret",
        "DASHBOARD_PASSWORD=keep-dashboard-password",
    ]
    return "\n".join(lines) + "\n"


def old_pins() -> dict[str, str]:
    return dict(EXPECTED_DIGESTS)


def new_pins() -> dict[str, str]:
    return {
        key: f"{NEW_IMAGES[service]}@{NEW_DIGESTS[key]}"
        for service, key in SERVICE_KEYS.items()
    }


def expected_env(release: str, pins: dict[str, str], base: str) -> str:
    text = base
    text = re.sub(r"(?m)^SUPABASE_RELEASE=.*$", f"SUPABASE_RELEASE={release}", text)
    for key in PIN_KEYS:
        text = re.sub(
            rf"(?m)^SUPABASE_IMAGE_{key}=.*$",
            f"SUPABASE_IMAGE_{key}={pins[key]}",
            text,
        )
    return text


def manifest_match(image: str) -> str:
    parsed = urlsplit(f"//{image}")
    repo_tag = (
        parsed.path.lstrip("/") if parsed.hostname == "ghcr.io" else image
    )
    repo, tag = repo_tag.rsplit(":", 1)
    return f"{repo}/manifests/{tag}"


def curl_rules(digest_override: dict[str, str] | None = None) -> list[dict]:
    override = digest_override or {}
    rules: list[dict] = [
        {
            "match": "raw.githubusercontent.com",
            "stdout_file": "upstream-compose.yml",
            "to_output_arg": True,
        },
        {"match": "token?service=", "stdout": '{"token":"test-token"}'},
    ]
    for service, image in NEW_IMAGES.items():
        key = SERVICE_KEYS[service]
        digest = override.get(key, NEW_DIGESTS[key])
        rules.append(
            {
                "match": manifest_match(image),
                "stdout": f"HTTP/2 200\r\ndocker-content-digest: {digest}\r\n",
            }
        )
    rules.append({"match": "127.0.0.1:18136", "stdout": "200"})
    return rules


def extract_block(text: str, opener: str, delimiter: str) -> str:
    start = text.index(opener) + len(opener)
    end = text.index(f"\n{delimiter}", start)
    return text[start:end]


class SupabaseStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.install = INSTALL.read_text(encoding="utf-8")
        cls.ct = CT.read_text(encoding="utf-8")
        cls.catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        cls.registry = json.loads(REGISTRY.read_text(encoding="utf-8"))
        cls.compose = extract_block(
            cls.install,
            "cat >\"${SUPABASE_DIR}/docker-compose.yml\" <<'SUPABASE_COMPOSE_EOF'\n",
            "SUPABASE_COMPOSE_EOF",
        )
        cls.env_template = extract_block(
            cls.install,
            'cat <<SUPABASE_ENV_EOF >"${SUPABASE_ENV_FILE}"\n',
            "SUPABASE_ENV_EOF",
        )

    def test_ct_header_matches_ztnet_contract(self):
        self.assertEqual(
            self.ct.splitlines()[:3], ZTNET.read_text(encoding="utf-8").splitlines()[:3]
        )
        self.assertIn('APP="Supabase"', self.ct)
        self.assertIn('NSAPP="supabase"', self.ct)
        self.assertIn('var_install="${NSAPP}-install"', self.ct)
        self.assertIn('var_nesting="${var_nesting:-1}"', self.ct)
        self.assertIn('var_keyctl="${var_keyctl:-1}"', self.ct)

    def test_manifest_match_strips_only_ghcr_host(self):
        self.assertEqual(
            manifest_match("ghcr.io/imgproxy/imgproxy:v4.0.25"),
            "imgproxy/imgproxy/manifests/v4.0.25",
        )
        self.assertEqual(
            manifest_match("supabase/studio:2026.11.30-sha-2135b29"),
            "supabase/studio/manifests/2026.11.30-sha-2135b29",
        )

    def test_ct_resource_defaults_match_catalog(self):
        method = self.catalog["install_methods"][0]
        self.assertEqual(method["script"], "ct/supabase.sh")
        resources = method["resources"]
        self.assertEqual(resources["cpu"], 4)
        self.assertEqual(resources["ram"], 8192)
        self.assertEqual(resources["hdd"], 30)
        for var, value in (
            ("cpu", 4),
            ("ram", 8192),
            ("disk", 30),
        ):
            self.assertIn(f'var_{var}="${{var_{var}:-{value}}}"', self.ct)
        self.assertIn('var_os="${var_os:-debian}"', self.ct)
        self.assertIn('var_version="${var_version:-13}"', self.ct)
        self.assertIn('var_unprivileged="${var_unprivileged:-1}"', self.ct)

    def test_exported_ct_overrides_reach_install_script(self):
        for name in (
            "var_supabase_public_url",
            "var_supabase_port",
            "var_supabase_version",
        ):
            self.assertIn(f'export {name}="${{{name}:-}}"', self.ct)
        self.assertNotIn("var-supabase", self.ct)

    def test_catalog_metadata_and_port(self):
        self.assertEqual(self.catalog["slug"], "supabase")
        self.assertEqual(self.catalog["name"], "Supabase")
        self.assertEqual(self.catalog["type"], "ct")
        self.assertFalse(self.catalog["privileged"])
        self.assertTrue(self.catalog["updateable"])
        self.assertEqual(self.catalog["interface_port"], 18136)
        self.assertEqual(self.catalog["config_path"], "/opt/supabase/.env")
        self.assertEqual(
            self.catalog["default_credentials"], {"username": None, "password": None}
        )
        self.assertIn("self-hosted/v0.8.6", self.catalog["description"])
        self.assertIn("SUPABASE_IMAGE_", self.catalog["description"])
        self.assertIn('SUPABASE_PORT="${var_supabase_port:-18136}"', self.install)

    def test_catalog_waiver_matches_registry(self):
        notes = [n["text"] for n in self.catalog["notes"] if "E2E waiver" in n["text"]]
        self.assertEqual(len(notes), 1)
        entries = [w for w in self.registry["waivers"] if w["app"] == "supabase"]
        self.assertEqual(len(entries), 1)
        entry = entries[0]
        self.assertEqual(entry["waiver_note"], notes[0])
        self.assertEqual(entry["script"], "ct/supabase.sh")
        self.assertEqual(entry["reason_class"], "docker-nesting")
        self.assertTrue(notes[0].startswith(entry["reason"][:-3]))

    def test_upstream_pinned_compose_shape(self):
        self.assertIn(
            "# Supabase self-hosted Compose stack (upstream self-hosted/v0.8.6,",
            self.compose,
        )
        self.assertIn("d65dacdb74d173f73839c98c09d74ddcc88a6502", self.compose)
        self.assertEqual(len(re.findall(r"(?m)^services:$", self.compose)), 1)
        images = re.findall(r"(?m)^    image: (.+)$", self.compose)
        self.assertEqual(len(images), 11)
        for service, key in SERVICE_KEYS.items():
            self.assertIn(f"  {service}:", self.compose)
        self.assertEqual(
            set(images),
            {f"${{SUPABASE_IMAGE_{key}}}" for key in SERVICE_KEYS.values()},
        )
        self.assertNotIn(":latest", self.compose)
        self.assertIn('      - "127.0.0.1:${POSTGRES_PORT}:5432"', self.compose)
        self.assertIn(
            '      - "127.0.0.1:${POOLER_PROXY_PORT_TRANSACTION}:6543"', self.compose
        )
        self.assertNotIn("      - ${POSTGRES_PORT}:5432", self.compose)

    def test_every_image_digest_pin_is_exact_and_registered(self):
        for key in PIN_KEYS:
            expected = EXPECTED_DIGESTS[key]
            self.assertIn(f'SUPABASE_IMAGE_{key}="{expected}"', self.install)
            self.assertIn(
                f"SUPABASE_IMAGE_{key}=${{SUPABASE_IMAGE_{key}}}", self.env_template
            )
            self.assertRegex(expected, r":[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$")

    def test_embedded_config_files_present(self):
        expected = (
            "volumes/api/envoy/envoy.yaml",
            "volumes/api/envoy/cds.yaml",
            "volumes/api/envoy/lds.template.yaml",
            "volumes/api/envoy/docker-entrypoint.sh",
            "volumes/db/jwt.sql",
            "volumes/db/logs.sql",
            "volumes/db/pooler.sql",
            "volumes/db/realtime.sql",
            "volumes/db/roles.sql",
            "volumes/db/webhooks.sql",
            "volumes/db/_supabase.sql",
            "volumes/functions/deno.jsonc",
            "volumes/functions/hello/index.ts",
            "volumes/functions/main/index.ts",
            "volumes/functions/main/logging.ts",
            "volumes/functions/main/memory-pressure.ts",
            "volumes/functions/main/events/index.ts",
            "volumes/pooler/pooler.exs",
            "volumes/realtime/docker-entrypoint.sh",
        )
        for rel in expected:
            self.assertIn(f"cat <<'SUPABASE_FILE_", self.install)
            self.assertIn(f'>"${{SUPABASE_DIR}}/{rel}"', self.install)
        self.assertIn('chmod 0644 "${SUPABASE_DIR}/docker-compose.yml"', self.install)

    def test_env_generation_is_preserving_and_never_uses_upstream_defaults(self):
        self.assertIn('if [[ ! -e "${SUPABASE_ENV_FILE}" ]]; then', self.install)
        self.assertIn(
            "Existing ${SUPABASE_ENV_FILE} preserved; secrets not regenerated",
            self.install,
        )
        self.assertIn('chmod 0600 "${SUPABASE_ENV_FILE}"', self.install)
        self.assertIn("umask 077", self.install)
        self.assertIn("supabase_gen_token", self.install)
        self.assertIn("openssl rand -base64 30", self.install)
        self.assertIn("openssl rand -base64 48", self.install)
        self.assertIn("openssl rand -hex 16", self.install)
        for secret_key in (
            "JWT_SECRET=${jwt_secret}",
            "ANON_KEY=${anon_key}",
            "SERVICE_ROLE_KEY=${service_role_key}",
            "POSTGRES_PASSWORD=${postgres_password}",
            "DASHBOARD_PASSWORD=${dashboard_password}",
            "SECRET_KEY_BASE=${secret_key_base}",
            "REALTIME_DB_ENC_KEY=${realtime_db_enc_key}",
            "VAULT_ENC_KEY=${vault_enc_key}",
            "PG_META_CRYPTO_KEY=${pg_meta_crypto_key}",
            "S3_PROTOCOL_ACCESS_KEY_ID=${s3_protocol_access_key_id}",
            "S3_PROTOCOL_ACCESS_KEY_SECRET=${s3_protocol_access_key_secret}",
            "LOGFLARE_PUBLIC_ACCESS_TOKEN=${logflare_public_access_token}",
            "LOGFLARE_PRIVATE_ACCESS_TOKEN=${logflare_private_access_token}",
        ):
            self.assertIn(secret_key, self.env_template)
        for forbidden in (
            "this_password_is_insecure",
            "your-super-secret",
            "supabase-demo",  # upstream example HS256 JWT issuer
            "UpNVntn3cDxHJpq99YMc1T1AQgQpc8kfYTuRgBiYa15BLrx8etQoXz3gZv1/u2oq",
            "supabaserealtime",
        ):
            self.assertNotIn(forbidden, self.install)

    def test_installer_uses_loopback_gateway_probe_and_setup_docker(self):
        self.assertIn("setup_docker", self.install)
        self.assertIn("supabase_wait_for_health", self.install)
        self.assertIn("--proto '=http'", self.install)
        self.assertIn("--max-time 5", self.install)
        self.assertIn("curl -fsSL --proto '=https'", self.ct)
        self.assertIn("systemctl enable --now supabase", self.install)
        self.assertIn("Type=oneshot", self.install)
        self.assertIn("docker compose -p supabase", self.install)
        self.assertIn("supabase-update", self.ct)

    def test_updater_is_valid_bash(self):
        updater = extract_heredoc(self.install, "-update")
        result = subprocess.run(
            ["bash", "-n"], input=updater, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)


class SupabaseTokenTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not all(shutil.which(t) for t in ("bash", "openssl")):
            raise unittest.SkipTest("requires bash and openssl on host PATH")
        text = INSTALL.read_text(encoding="utf-8")
        start = text.index("supabase_b64url_encode() {")
        end = text.index("# Read one KEY from the per-service env file", start)
        cls.functions = text[start:end]

    def test_generated_legacy_hs256_token_is_verifiable(self):
        secret = "unit-test-jwt-secret-value-1234567890"
        payload = '{"role":"anon","iss":"supabase","iat":1700000000,"exp":1710000000}'
        script = self.functions + '\nsupabase_gen_token "$1" "$2"\n'
        result = subprocess.run(
            ["bash", "-c", script, "bash", secret, payload],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        token = result.stdout.strip()
        parts = token.split(".")
        self.assertEqual(len(parts), 3, token)
        header_b64, payload_b64, sig_b64 = parts

        def b64url_decode(value: str) -> bytes:
            return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))

        header = json.loads(b64url_decode(header_b64))
        self.assertEqual(header, {"alg": "HS256", "typ": "JWT"})
        self.assertEqual(json.loads(b64url_decode(payload_b64)), json.loads(payload))
        expected_sig = (
            base64.urlsafe_b64encode(
                hmac.new(
                    secret.encode(),
                    f"{header_b64}.{payload_b64}".encode(),
                    hashlib.sha256,
                ).digest()
            )
            .decode()
            .rstrip("=")
        )
        self.assertEqual(sig_b64, expected_sig)
        # The base64url helper must never emit padding.
        self.assertNotIn("=", token)


class SupabaseUpdaterBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not all(shutil.which(t) for t in ("bash", "jq", "sort", "sed", "flock")):
            raise unittest.SkipTest("requires bash, jq, sort, sed, flock on host PATH")
        cls.raw_updater = extract_heredoc(
            INSTALL.read_text(encoding="utf-8"), "-update"
        )

    def make_sandbox(
        self,
        env: str,
        *,
        marker: str | None = None,
        compose: str | None = None,
    ) -> UpdaterSandbox:
        sb = UpdaterSandbox("supabase", app_display="Supabase")
        self.addCleanup(sb.cleanup)
        sb.mkdir_rootfs("var/lock")
        sb.write_rootfs("opt/supabase/.env", env, mode=0o600)
        sb.write_rootfs(
            "opt/supabase/docker-compose.yml",
            compose
            if compose is not None
            else "services:\n  studio:\n    image: ${SUPABASE_IMAGE_STUDIO}\n",
        )
        sb.write_state_file("upstream-compose.yml", compose_fixture())
        if marker is not None:
            sb.write_rootfs(MARKER_REL, marker)
        return sb

    def run_update(
        self,
        sb: UpdaterSandbox,
        target: str | None = None,
        *,
        systemctl_rules=None,
        docker_rules=None,
        curl_override=None,
        git_rules=None,
    ):
        sb.set_rules(
            "curl",
            curl_rules(curl_override) if curl_override else curl_rules(),
        )
        sb.set_rules(
            "git",
            git_rules or [{"match": "ls-remote", "stdout": TAGS_OUTPUT}],
        )
        if systemctl_rules is not None:
            sb.set_rules("systemctl", systemctl_rules)
        if docker_rules is not None:
            sb.set_rules("docker", docker_rules)
        rewritten = sb.rewrite(
            self.raw_updater,
            extra={
                "/var/lock/supabase-update.lock": str(
                    sb.rootfs / "var/lock/supabase-update.lock"
                )
            },
        )
        args = shlex.quote(target) if target is not None else ""
        driver = sb.write_driver(
            rewritten,
            call="",
            preamble="#!/usr/bin/env bash\n" + (f"set -- {args}\n" if args else ""),
        )
        return sb.run(driver, env_extra={"FAKE_X": "1"})

    def assert_code(self, sb: UpdaterSandbox, result, expected: int) -> None:
        self.assertEqual(
            result.returncode,
            expected,
            f"stdout/stderr:\n{result.stdout}{result.stderr}\n{sb.calls_text()}",
        )

    def marker_path(self, sb: UpdaterSandbox) -> Path:
        return sb.rootfs_path(MARKER_REL)

    def test_latest_update_moves_pins_pulls_before_stop_and_preserves_env(self):
        env = env_fixture(OLD_RELEASE, old_pins())
        sb = self.make_sandbox(env)
        result = self.run_update(sb, "latest")
        self.assert_code(sb, result, 0)
        calls = sb.calls_text()
        self.assertIn("git ls-remote", calls)
        self.assertIn(
            "raw.githubusercontent.com/supabase/supabase/self-hosted/v0.8.7/docker/docker-compose.yml",
            calls,
        )
        self.assertIn(
            "docker pull supabase/studio:2026.12.07-sha-deadbee@sha256:11111111", calls
        )
        self.assertIn("systemctl stop supabase", calls)
        self.assertIn("systemctl restart supabase", calls)
        # Every pull precedes the stop, and the stop precedes restart.
        sb.assert_call_order(
            "git ls-remote",
            "raw.githubusercontent.com",
            " pull ",
            "systemctl stop supabase",
            "systemctl restart supabase",
        )
        expected = expected_env(NEW_RELEASE, new_pins(), env)
        sb.assert_file_preserved(sb.rootfs_path("opt/supabase/.env"), expected, 0o600)
        self.assertIn("POSTGRES_PASSWORD=keep-postgres-password", expected)
        self.assertIn("JWT_SECRET=keep-jwt-secret", expected)
        sb.assert_marker_absent(self.marker_path(sb))
        backups = list(sb.rootfs_path("opt/supabase/backups").glob("pre-update-*"))
        self.assertEqual(len(backups), 1, calls)
        self.assertTrue((backups[0] / ".env").is_file())
        self.assertTrue((backups[0] / "docker-compose.yml").is_file())

    def test_explicit_new_tag_and_all_eleven_images_pulled(self):
        env = env_fixture(OLD_RELEASE, old_pins())
        sb = self.make_sandbox(env)
        result = self.run_update(sb, "v0.8.7")
        self.assert_code(sb, result, 0)
        calls = sb.calls_text()
        for key, pin in new_pins().items():
            self.assertIn(f"docker pull {pin}", calls, key)
        self.assertEqual(calls.count("docker pull "), 11)
        self.assertNotIn("git ls-remote", calls)

    def test_failed_pull_leaves_pins_and_stack_untouched(self):
        env = env_fixture(OLD_RELEASE, old_pins())
        sb = self.make_sandbox(env)
        result = self.run_update(
            sb,
            "latest",
            docker_rules=[{"match": "pull ", "exit": 1}],
        )
        self.assert_code(sb, result, 1)
        calls = sb.calls_text()
        self.assertIn("leaving v0.8.6 unchanged", result.stderr)
        self.assertNotIn("systemctl stop supabase", calls)
        self.assertNotIn("systemctl restart supabase", calls)
        sb.assert_file_preserved(sb.rootfs_path("opt/supabase/.env"), env, 0o600)
        sb.assert_marker_absent(self.marker_path(sb))

    def test_bad_digest_fails_closed_before_pull_or_stop(self):
        env = env_fixture(OLD_RELEASE, old_pins())
        sb = self.make_sandbox(env)
        result = self.run_update(
            sb,
            "latest",
            curl_override={"ENVOY": "sha256:not-a-valid-digest"},
        )
        self.assert_code(sb, result, 1)
        calls = sb.calls_text()
        self.assertNotIn("docker pull", calls)
        self.assertNotIn("systemctl stop supabase", calls)
        sb.assert_file_preserved(sb.rootfs_path("opt/supabase/.env"), env, 0o600)
        sb.assert_marker_absent(self.marker_path(sb))

    def test_downgrade_refused(self):
        env = env_fixture(NEW_RELEASE, new_pins())
        sb = self.make_sandbox(env)
        result = self.run_update(sb, "v0.8.6")
        self.assert_code(sb, result, 1)
        self.assertIn("refusing to downgrade", result.stderr)
        sb.assert_no_calls("systemctl stop")
        sb.assert_file_preserved(sb.rootfs_path("opt/supabase/.env"), env, 0o600)

    def test_matching_release_intentionally_stopped_is_noop(self):
        env = env_fixture(OLD_RELEASE, old_pins())
        sb = self.make_sandbox(env)
        result = self.run_update(sb, "v0.8.6", systemctl_rules=INACTIVE)
        self.assert_code(sb, result, 0)
        self.assertIn("intentionally stopped; not started", result.stdout)
        sb.assert_no_calls("systemctl restart")
        sb.assert_marker_absent(self.marker_path(sb))
        sb.assert_file_preserved(sb.rootfs_path("opt/supabase/.env"), env, 0o600)

    def test_interrupted_update_resumes_and_clears_marker(self):
        env = env_fixture(NEW_RELEASE, new_pins())
        sb = self.make_sandbox(env, marker=f"RELEASE={NEW_RELEASE}\n")
        result = self.run_update(sb, "v0.8.7", systemctl_rules=INACTIVE)
        self.assert_code(sb, result, 0)
        self.assertIn("resuming", result.stdout)
        self.assertGreaterEqual(
            sb.find_call("restart supabase", name="systemctl"), 0, sb.calls_text()
        )
        sb.assert_marker_absent(self.marker_path(sb))
        sb.assert_file_preserved(sb.rootfs_path("opt/supabase/.env"), env, 0o600)

    def test_failed_restart_rolls_back_pins_and_keeps_marker(self):
        env = env_fixture(OLD_RELEASE, old_pins())
        sb = self.make_sandbox(env)
        result = self.run_update(
            sb,
            "v0.8.7",
            systemctl_rules=[{"match": "restart supabase", "exit": 1}],
        )
        self.assert_code(sb, result, 1)
        self.assertTrue(self.marker_path(sb).exists(), sb.calls_text())
        sb.assert_file_preserved(sb.rootfs_path("opt/supabase/.env"), env, 0o600)
        backups = list(sb.rootfs_path("opt/supabase/backups").glob("pre-update-*"))
        self.assertEqual(len(backups), 1)


if __name__ == "__main__":
    unittest.main()

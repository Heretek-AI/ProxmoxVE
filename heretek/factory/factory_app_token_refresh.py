#!/usr/bin/env python3
"""Mint a short-lived GitHub App installation token for factory-core (150).

Reads the App ID + installation id from an env file (0600) and the private
key from a 0600 file, builds a signed JWT with ``openssl``, exchanges it for
an installation access token, and writes that token to a root-only env file
(0600) consumed by ``factory-orchestrator``.  The token + private key are
never printed; only status lines are.

Usage: factory_app_token_refresh.py [--env-file F] [--key-file F] [--out F]
Exit 0 on success (token file updated), non-zero otherwise.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

API = "https://api.github.com"


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _load_env(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        out[key.strip()] = value.strip().strip('"').strip("'")
    return out


def _jwt(app_id: str, key_file: Path) -> str:
    now = int(time.time())
    header = {"alg": "RS256", "typ": "JWT"}
    payload = {"iat": now - 60, "exp": now + 540, "iss": app_id}
    signing_input = f"{_b64url(json.dumps(header, separators=(',', ':')).encode())}." \
        f"{_b64url(json.dumps(payload, separators=(',', ':')).encode())}"
    proc = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_file)],
        input=signing_input.encode("ascii"),
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"openssl sign failed rc={proc.returncode}: {proc.stderr.decode(errors='replace')[-300:]}")
    return f"{signing_input}.{_b64url(proc.stdout)}"


def _exchange(jwt: str, installation_id: str) -> tuple[str, str]:
    req = urllib.request.Request(
        f"{API}/app/installations/{installation_id}/access_tokens",
        method="POST",
        data=b"{}",
        headers={
            "Authorization": f"Bearer {jwt}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 - fixed GitHub API host
        data = json.loads(resp.read().decode("utf-8"))
    token = data.get("token") or ""
    expires = data.get("expires_at") or ""
    if not token:
        raise RuntimeError("GitHub API returned no token")
    return token, expires


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--env-file", default="/etc/factory/github-app.env")
    parser.add_argument("--key-file", default="/etc/factory/github-app.pem")
    parser.add_argument("--config-file", default="/etc/factory/release.env",
                        help="App ID/installation metadata (FACTORY_GITHUB_APP_ID, FACTORY_GITHUB_INSTALLATION_ID)")
    parser.add_argument("--out", default="/etc/factory/github-token.env")
    args = parser.parse_args(argv)

    try:
        cfg = _load_env(Path(args.config_file))
        app_id = cfg.get("FACTORY_GITHUB_APP_ID") or ""
        installation_id = cfg.get("FACTORY_GITHUB_INSTALLATION_ID") or ""
        if not app_id or not installation_id:
            print("ERROR: missing FACTORY_GITHUB_APP_ID / FACTORY_GITHUB_INSTALLATION_ID", file=sys.stderr)
            return 2
        key_file = Path(args.key_file)
        if not key_file.is_file():
            print(f"ERROR: private key not found: {key_file}", file=sys.stderr)
            return 2
        token, expires = _exchange(_jwt(app_id, key_file), installation_id)
    except Exception as exc:  # noqa: BLE001
        print(f"ERROR: token refresh failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1

    out = Path(args.out)
    tmp = out.with_name(out.name + ".tmp")
    tmp.write_text(f"GH_TOKEN={token}\nFACTORY_GITHUB_TOKEN_EXPIRES={expires}\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, out)
    print(f"token refreshed expires={expires}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

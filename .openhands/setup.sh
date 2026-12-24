#!/usr/bin/env bash
# .openhands/setup.sh — workspace preparation for OpenHands factory runs
# on VM 141 (see docs: Repository Customization). Standalone Agent Canvas
# runs this manually from the terminal; automation prompts instruct the
# agent to run it before any other work.
#
# Lightweight by design: verify the tooling the nested-PVE E2E harness
# needs and prove the harness itself with its fast fake-pct regression
# test. No system mutation beyond installing a missing shellcheck when
# running as root with apt-get available.
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

missing=""
for tool in git python3 bash; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "setup: missing required tool: $tool" >&2
    missing=1
  fi
done
[[ -z "$missing" ]] || exit 1

if ! command -v shellcheck >/dev/null 2>&1; then
  if [[ "$(id -u)" -eq 0 ]] && command -v apt-get >/dev/null 2>&1; then
    echo "setup: installing shellcheck"
    if ! { apt-get update -qq && apt-get install -y -qq shellcheck; }; then
      echo "setup: WARNING shellcheck install failed; static checks will be skipped" >&2
    fi
  else
    echo "setup: WARNING shellcheck not found; static checks will be skipped" >&2
  fi
fi

# Harness syntax + fast fake-pct regression (no nested PVE required).
bash -n heretek/tests/e2e/run-ct-test.sh
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck --severity=warning --exclude=SC1090 heretek/tests/e2e/run-ct-test.sh
fi
python3 -B -m unittest discover -s tests/heretek -p 'test_run_ct_test_keep_on_fail.py' -v

echo "setup: OK ($(git rev-parse --short HEAD 2>/dev/null || echo unknown) on $(git branch --show-current 2>/dev/null || echo detached))"

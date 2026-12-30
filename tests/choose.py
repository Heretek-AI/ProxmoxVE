"""Says which tests .github/workflows/proxmox-test.yml has to run, given the commit to compare with."""
import json
import re
import subprocess
import sys
from pathlib import Path


def choose(changed, apps):
    """The apps that changed, or everything when the installer or a test did, or when nothing is known."""
    touched = {match[1] for path in changed if (match := re.match(r"apps/([^/]+)/", path))}
    if not changed or any(not path.startswith("apps/") for path in changed):
        return ["heretek.py", *apps]
    return [app for app in apps if app in touched]


def changes(base):
    """The files of the Proxmox test that differ from base. None are known for a weekly run."""
    if not re.fullmatch(r"[0-9a-f]{40}", base) or not base.strip("0"):
        return []
    paths = ["heretek.py", "apps", "tests", ".github/workflows/proxmox-test.yml"]
    return subprocess.run(["git", "diff", "--name-only", "--no-renames", f"{base}...HEAD", "--", *paths],
                          text=True, stdout=subprocess.PIPE, check=True).stdout.splitlines()


if __name__ == "__main__":
    print(f"tests={json.dumps(choose(changes(sys.argv[1]), sorted(p.parent.name for p in Path('apps').glob('*/app.toml'))))}")

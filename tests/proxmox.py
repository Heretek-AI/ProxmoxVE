"""Tests heretek.py on a real, throwaway Proxmox VE. Needs root on one: never run it on a Proxmox you use.

It installs a stand-in app, updates it, restarts it, and then offers a version that
damages the app's data and never starts. The old version and its data must come back.
"""
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import heretek

RECIPE = """
name = "demo"
title = "Demo"
summary = "A stand-in"
homepage = "https://example.com"
version = "{version}"
url = "https://example.com/{{version}}"
sha256 = "{zeros}"
cores = 1
memory = 256
disk = 2
command = "/opt/demo/current/bin/demo"
data = ["/etc/demo", "/var/lib/demo"]
check = "http:8080/"
"""
SERVER = r"""#!/usr/bin/perl
use strict; use IO::Socket::INET;
open(my $f, '>>', '/var/lib/demo/log') or die; print $f "VERSION\n"; close $f;
exit 1 if 'VERSION' eq '3';
open($f, '<', '/etc/demo/greeting') or die; my $hello = <$f>; close $f;
my $s = IO::Socket::INET->new(LocalPort => 8080, Listen => 5, ReuseAddr => 1) or die;
while (my $c = $s->accept) { my $l = <$c>; print $c "HTTP/1.0 200 OK\r\n\r\nVERSION $hello"; close $c; }
"""


def offer(folder, version):
    """Make this the version that the recipe names."""
    app = folder / "demo"
    (app / "files/etc/demo").mkdir(parents=True, exist_ok=True)
    (app / "files/etc/demo/greeting").write_text("default")
    (app / "app.toml").write_text(RECIPE.format(version=version, zeros="0" * 64))
    program = folder / "tree/demo/bin/demo"
    program.parent.mkdir(parents=True, exist_ok=True)
    program.write_text(SERVER.replace("VERSION", version))
    program.chmod(0o755)

    def download(_app, tmp):
        target = Path(tmp) / "app.tar.gz"
        with tarfile.open(target, "w:gz") as tar:
            tar.add(folder / "tree/demo", arcname="demo")
        return target
    heretek.download = download


def page(ctid):
    with urllib.request.urlopen(f"http://{heretek.address(ctid)}:8080/", timeout=5) as reply:
        return reply.read().decode()


def expect(what, found, wanted):
    if found != wanted:
        sys.exit(f"FAILED {what}: expected {wanted!r}, found {found!r}")
    print(f"ok: {what}")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        folder = heretek.APPS = Path(tmp)
        offer(folder, "1")
        heretek.install("demo", "local", "vmbr0")
        ctid = 100
        expect("a new app answers with its first settings", page(ctid), "1 default")

        heretek.inside(ctid, "printf mine >/etc/demo/greeting")
        offer(folder, "2")
        heretek.update(ctid)
        expect("an update keeps the owner's settings", page(ctid), "2 mine")
        expect("an update removes the old version", heretek.inside(ctid, "ls /opt/demo | grep -v '[.]'"), "2\ncurrent")
        heretek.update(ctid)

        subprocess.run(["pct", "reboot", str(ctid)], check=True)
        heretek.check(ctid)
        expect("the app is back after a restart", page(ctid), "2 mine")

        before = heretek.inside(ctid, "cat /var/lib/demo/log")
        offer(folder, "3")
        try:
            heretek.update(ctid)
        except heretek.AppError as error:
            expect("a broken update says what happened", "The old version was put back and is running again" in str(error), True)
        else:
            sys.exit("FAILED: a broken update was reported as fine")
        expect("the old version is back", page(ctid), "2 mine")
        expect("the old data is back", heretek.inside(ctid, "cat /var/lib/demo/log"), before + "\n2")
        expect("the container says it holds the old version", heretek.installed(ctid)["version"], "2")

        try:
            heretek.install("demo", "local", "vmbr0")
        except heretek.AppError:
            expect("a failed install leaves no container", "101" in heretek.run("pct", "list"), False)
        else:
            sys.exit("FAILED: an app that never starts was reported as installed")


if __name__ == "__main__":
    main()

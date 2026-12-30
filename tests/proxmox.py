"""Tests heretek.py on a real, throwaway Proxmox VE. Needs root on one: never run it on a Proxmox you use.

It installs a stand-in app, updates it, restarts it, and then breaks updates in three
ways. The old version, its settings and its data must come back each time.
"""
import contextlib
import io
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
category = "Demo"
added = "2026-12-30"
release = "{version}"
url = "https://example.com/{{release}}"
sha256 = "{zeros}"
cores = 1
memory = 256
disk = 2
command = "/opt/demo/current/bin/demo"
prepare = "/bin/sh -c 'test -n \\"${{KEY}}\\" && echo ready >>/var/lib/demo-cache/log'"
data = ["/etc/demo", "/var/lib/demo"]
cache = ["/var/lib/demo-cache"]
packages = ["tree"]
check = "http:8080/"
after = "Look in container {{container}}"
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
    (app / "files/etc/demo/env").write_text("KEY=@SECRET@")
    (app / "files/etc/demo/place").write_text("@ADDRESS@ @TIMEZONE@")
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


def refuse(what, ctid, why=""):
    """Update to a version that fails, and expect everything to be as it was, and running."""
    look = "cat /etc/heretek.json /etc/demo/* /etc/systemd/system/demo.service; ls /etc/demo /opt/demo; readlink /opt/demo/current"
    before, log = heretek.inside(ctid, look), heretek.inside(ctid, "cat /var/lib/demo/log")
    try:
        heretek.update(ctid)
    except heretek.AppError as error:
        said = why in str(error) and "The old version was put back and is running again" in str(error)
        expect(f"{what}: it says what happened", said, True)
    else:
        sys.exit(f"FAILED {what}: reported as fine")
    expect(f"{what}: the old version answers", page(ctid), "2 mine")
    expect(f"{what}: settings and program are as before", heretek.inside(ctid, look), before)
    # Version 2 adds one line each time it starts.
    expect(f"{what}: the old data is back", heretek.inside(ctid, "cat /var/lib/demo/log"), log + "\n2")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        folder = heretek.APPS = Path(tmp)
        offer(folder, "1")
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            heretek.install("demo", "local", "vmbr0")
        ctid = 100
        print(said.getvalue())
        expect("it says what to do next", said.getvalue().splitlines()[-1], "Look in container 100")
        expect("a new app answers with its first settings", page(ctid), "1 default")

        key = heretek.inside(ctid, "cat /etc/demo/env")
        expect("a new app gets a key of its own", len(key) == len("KEY=") + 48 and "SECRET" not in key, True)
        expect("only the app may read its key", heretek.inside(ctid, "stat -c '%a %U' /etc/demo/env"), "600 demo")
        zone = heretek.run("timedatectl", "show", "-p", "Timezone", "--value")
        expect("settings know the address and the time zone", heretek.inside(ctid, "cat /etc/demo/place"),
               f"{heretek.address(ctid)} {zone}")
        expect("packages are installed", heretek.inside(ctid, "tree --version | cut -c1-4"), "tree")

        heretek.inside(ctid, "printf mine >/etc/demo/greeting")
        offer(folder, "2")
        heretek.update(ctid)
        expect("an update keeps the owner's settings", page(ctid), "2 mine")
        expect("an update keeps the key", heretek.inside(ctid, "cat /etc/demo/env"), key)
        expect("an update keeps the cache", heretek.inside(ctid, "cat /var/lib/demo-cache/log"), "ready\nready")
        expect("only root may read the backup", heretek.inside(ctid, "stat -c '%a %U' /var/backups/demo.tar"), "600 root")
        expect("an update removes the old version", heretek.inside(ctid, "ls /opt/demo | grep -v '[.]'"), "2\ncurrent")
        heretek.update(ctid)

        subprocess.run(["pct", "reboot", str(ctid)], check=True)
        heretek.check(ctid)
        expect("the app is back after a restart", page(ctid), "2 mine")

        offer(folder, "3")
        (folder / "demo/files/etc/demo/new-in-3").write_text("new")
        refuse("a version that damages data and never starts", ctid, "keeps crashing")

        heretek.inside(ctid, "mkdir /var/backups/demo.tar.part")
        refuse("a backup that fails", ctid)
        heretek.inside(ctid, "rmdir /var/backups/demo.tar.part")

        switch = heretek.switch

        def interrupted(*args):
            switch(*args)
            raise KeyboardInterrupt
        heretek.switch = interrupted
        refuse("an update that is interrupted", ctid)
        heretek.switch = switch

        try:
            heretek.install("demo", "local", "vmbr0")
        except heretek.AppError:
            expect("a failed install leaves no container", "101" in heretek.run("pct", "list"), False)
        else:
            sys.exit("FAILED: an app that never starts was reported as installed")


if __name__ == "__main__":
    main()

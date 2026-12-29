"""Installs and updates Heretek apps on Proxmox VE, each in its own Debian 13 container.

  python3 heretek.py list                 show the apps
  python3 heretek.py install APP          make a container with the app in it
  python3 heretek.py update CTID...       update the app in these containers
  python3 heretek.py check CTID...        see whether the app answers

Run it as root on the Proxmox host. An app is one folder in apps/: app.toml says
what to download and how to run it, files/ holds its first settings.
"""
import argparse
import hashlib
import json
import re
import shlex
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
import urllib.request
from pathlib import Path

APPS = Path(__file__).resolve().parent / "apps"
STATE = "/etc/heretek.json"  # inside the container: which app and version it holds
REQUIRED = {"name", "title", "summary", "homepage", "version", "url", "sha256",
            "cores", "memory", "disk", "command", "data", "check"}
UNIT = """\
[Unit]
Description={title}
Wants=network-online.target
After=network-online.target

[Service]
User={name}
ExecStart={command}
Restart=on-failure
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths={data}

[Install]
WantedBy=multi-user.target
"""


class AppError(Exception):
    """Something the person running this can act on."""


def load(name):
    """Read and check one recipe."""
    path = APPS / name / "app.toml"
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", name) or not path.is_file():
        raise AppError(f"there is no app called {name!r}; see: heretek.py list")
    app = tomllib.loads(path.read_text())
    if missing := REQUIRED - app.keys():
        raise AppError(f"{path}: missing {', '.join(sorted(missing))}")
    if app["name"] != name:
        raise AppError(f"{path}: name must be {name!r}")
    if not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z.+-]*", app["version"]):
        raise AppError(f"{path}: version may only hold letters, digits and . + -")
    if not re.fullmatch(r"[0-9a-f]{64}", app["sha256"]):
        raise AppError(f"{path}: sha256 must be 64 hexadecimal digits")
    if not app["url"].startswith("https://"):
        raise AppError(f"{path}: url must start with https://")
    for folder in app["data"]:
        if not re.fullmatch(r"/(etc|var/lib)/[a-z0-9][a-z0-9-]*", folder):
            raise AppError(f"{path}: data must be folders such as /etc/{name} or /var/lib/{name}")
    if not re.fullmatch(r"dns:\d+|http:\d+/\S*", app["check"]):
        raise AppError(f"{path}: check must look like dns:53 or http:8080/")
    return app


def run(*command, quiet=False):
    """Run a command on the Proxmox host and return what it prints."""
    done = subprocess.run(command, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL if quiet else None, check=False)
    if done.returncode:
        raise AppError(f"failed: {shlex.join(command)}")
    return done.stdout.strip()


def inside(ctid, script, quiet=False):
    """Run a shell script in a container."""
    return run("pct", "exec", str(ctid), "--", "sh", "-euc", script, quiet=quiet)


def wait(seconds, question):
    """Ask until the answer is true-ish, and return it, or None when time is up."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if answer := question():
                return answer
        except (AppError, OSError):
            pass  # not up yet
        time.sleep(1)
    return None


def address(ctid):
    """The container's IPv4 address, or an empty string."""
    return next((a for a in inside(ctid, "hostname -I", quiet=True).split() if "." in a), "")


def answers(ip, check):
    """Does the app answer, as a visitor on the network would see it?"""
    kind, _, rest = check.partition(":")
    if kind == "http":
        with urllib.request.urlopen(f"http://{ip}:{rest}", timeout=5) as reply:
            return reply.status < 400
    # A question for example.com; the reply must carry our id, no error and an answer.
    question = b"HT\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(5)
        sock.sendto(question, (ip, int(rest)))
        reply = sock.recv(4096)
    return reply[:2] == b"HT" and reply[3] & 15 == 0 and reply[6:8] != b"\0\0"


def is_up(ctid, app, seconds=60):
    """Wait for the app to answer."""
    return bool(wait(seconds, lambda: (ip := address(ctid)) and answers(ip, app["check"])))


def download(app, folder):
    """Fetch the app on the host and refuse it unless it is exactly the tested file."""
    target = Path(folder) / "app.tar.gz"
    with urllib.request.urlopen(app["url"].format(version=app["version"]), timeout=60) as reply, target.open("wb") as out:
        digest = hashlib.sha256()
        while block := reply.read(1 << 20):
            digest.update(block)
            out.write(block)
    if digest.hexdigest() != app["sha256"]:
        raise AppError("the download is not the file that was tested, so it was not installed")
    return target


def deploy(ctid, app):
    """Put this version next to the old one. Nothing running changes."""
    name, version = app["name"], app["version"]
    with tempfile.TemporaryDirectory() as tmp:
        run("pct", "push", str(ctid), str(download(app, tmp)), "/root/app.tar.gz")
        files = Path(tmp) / "files.tar"
        with tarfile.open(files, "w") as tar:
            # Files only: folders that exist keep their owner and permissions.
            for file in filter(Path.is_file, (APPS / name / "files").rglob("*")):
                tar.add(file, arcname=file.relative_to(APPS / name / "files"))
        run("pct", "push", str(ctid), str(files), "/root/files.tar")
    data = " ".join(app["data"])
    # --skip-old-files: settings that exist are the owner's and stay as they are.
    inside(ctid, f"""
        id {name} >/dev/null 2>&1 || useradd --system --user-group --home-dir / --shell /usr/sbin/nologin {name}
        rm -rf /opt/{name}/{version}
        mkdir -p /opt/{name}/{version} {data}
        tar -xzf /root/app.tar.gz -C /opt/{name}/{version} --strip-components=1 --no-same-owner
        tar -xf /root/files.tar -C / --skip-old-files --no-same-owner
        chown -R {name}: {data}
        rm /root/app.tar.gz /root/files.tar
    """)


def switch(ctid, app):
    """Start the version that deploy() put in place."""
    name = app["name"]
    unit = UNIT.format(title=app["title"], name=name, command=app["command"], data=" ".join(app["data"]))
    state = json.dumps({"app": name, "version": app["version"]})
    inside(ctid, f"""
        ln -sfn {app['version']} /opt/{name}/current
        printf %s {shlex.quote(unit)} >/etc/systemd/system/{name}.service
        printf %s {shlex.quote(state)} >{STATE}
        systemctl daemon-reload
        systemctl enable -q {name}
        systemctl restart {name}
    """)


def template():
    """The newest Debian 13 container template, downloaded if needed."""
    run("pveam", "update")
    names = re.findall(r"debian-13-standard_\S+_amd64\.tar\.\w+", run("pveam", "available", "--section", "system"))
    if not names:
        raise AppError("Proxmox offers no Debian 13 template")
    if names[-1] not in run("pveam", "list", "local"):
        run("pveam", "download", "local", names[-1])
    return f"local:vztmpl/{names[-1]}"


def install(name, storage, bridge):
    """Make a container with the app in it, or leave nothing behind."""
    app = load(name)
    ctid = run("pvesh", "get", "/cluster/nextid")
    print(f"Installing {app['title']} {app['version']} in container {ctid}")
    run("pct", "create", ctid, template(), "--hostname", name, "--unprivileged", "1", "--features", "nesting=1",
        "--cores", str(app["cores"]), "--memory", str(app["memory"]), "--rootfs", f"{storage}:{app['disk']}",
        "--net0", f"name=eth0,bridge={bridge},ip=dhcp", "--onboot", "1", "--tags", "heretek")
    try:
        run("pct", "start", ctid)
        if not wait(60, lambda: address(ctid)):
            raise AppError(f"the container got no network address from {bridge}")
        deploy(ctid, app)
        switch(ctid, app)
        if not is_up(ctid, app):
            print(inside(ctid, f"journalctl -u {name} --no-pager | tail -n 40"))
            raise AppError(f"{app['title']} was installed but does not answer")
    except BaseException:
        subprocess.run(["pct", "stop", ctid], check=False)
        subprocess.run(["pct", "destroy", ctid], check=False)
        raise
    print(f"{app['title']} is running at {address(ctid)}")


def installed(ctid):
    """Which app and version a container holds."""
    try:
        return json.loads(inside(ctid, f"cat {STATE}", quiet=True))
    except (AppError, ValueError) as error:
        raise AppError(f"container {ctid} is not running or holds no Heretek app") from error


def update(ctid):
    """Update one container. If the new version does not answer, put the old one back."""
    old = installed(ctid)
    app = load(old["app"])
    name = app["name"]
    if old["version"] == app["version"]:
        print(f"{ctid}: {app['title']} {app['version']} is the newest version")
        return
    print(f"{ctid}: updating {app['title']} from {old['version']} to {app['version']}")
    deploy(ctid, app)
    backup, data = f"/var/backups/{name}.tar", " ".join(folder[1:] for folder in app["data"])
    inside(ctid, f"""
        systemctl stop {name}
        cp /etc/systemd/system/{name}.service {STATE} /opt/{name}/
        tar -C / -cf {backup} {data}
    """)
    switch(ctid, app)
    if is_up(ctid, app):
        inside(ctid, f"find /opt/{name} -mindepth 1 -maxdepth 1 -type d ! -name {app['version']} -exec rm -rf {{}} +")
        print(f"{ctid}: done")
        return
    print(inside(ctid, f"journalctl -u {name} --no-pager | tail -n 40"))
    inside(ctid, f"""
        systemctl stop {name}
        cd / && rm -rf {data} && tar -xf {backup}
        ln -sfn {old['version']} /opt/{name}/current
        cp /opt/{name}/{name}.service /etc/systemd/system/
        cp /opt/{name}/{Path(STATE).name} {STATE}
        systemctl daemon-reload
        systemctl start {name}
    """)
    back = "is running again" if is_up(ctid, app) else "does not answer either"
    raise AppError(f"{app['title']} {app['version']} did not answer. The old version was put back and {back}")


def check(ctid):
    """Say whether the app in a container answers."""
    app = load(installed(ctid)["app"])
    if not is_up(ctid, app, seconds=30):
        raise AppError(f"{ctid}: {app['title']} does not answer")
    print(f"{ctid}: {app['title']} answers at {address(ctid)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("list")
    new = commands.add_parser("install")
    new.add_argument("app")
    new.add_argument("--storage", default="local-lvm", help="where the container's disk goes")
    new.add_argument("--bridge", default="vmbr0", help="the network it joins")
    for action in ("update", "check"):
        commands.add_parser(action).add_argument("ctid", nargs="+", type=int)
    args = parser.parse_args()
    try:
        if args.action == "list":
            for path in sorted(APPS.glob("*/app.toml")):
                app = load(path.parent.name)
                print(f"{app['name']:<20} {app['version']:<14} {app['summary']}")
        elif args.action == "install":
            install(args.app, args.storage, args.bridge)
        else:
            for ctid in args.ctid:
                {"update": update, "check": check}[args.action](ctid)
    except AppError as error:
        sys.exit(f"heretek: {error}")


if __name__ == "__main__":
    main()

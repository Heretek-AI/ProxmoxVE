"""Installs and updates Heretek apps on Proxmox VE, each in its own Debian 13 container.

  python3 heretek.py list                 show the apps
  python3 heretek.py install APP          make a container with the app in it
  python3 heretek.py update CTID...       update the app in these containers
  python3 heretek.py check CTID...        see whether the app answers

Run it as root on the Proxmox host. An app is one folder in apps/: app.toml says
what to download and how to run it, files/ holds its first settings. In those,
@SECRET@ becomes a new password, @ADDRESS@ the container's address and @TIMEZONE@
the time zone of the Proxmox host.
"""
import argparse
import fcntl
import hashlib
import json
import re
import shlex
import signal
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
CRASHES = 5  # after this many restarts in a row, an app that was just started is given up
GPU = ("/dev/kfd", "/dev/dri/renderD128")
REQUIRED = {"name", "title", "summary", "homepage", "category", "added", "cores", "memory", "disk", "data", "check"}
# An app is either one download, or a compose.yaml that runs as Docker containers.
DOWNLOAD = {"release", "url", "sha256", "command"}
COMPOSE = "/usr/bin/docker compose -p {name} -f /opt/{name}/current/compose.yaml --env-file /etc/{name}/env"
OPTIONAL = {"packages": [], "cache": [], "prepare": "", "gpu": False, "patience": 60, "after": ""}
UNIT = """\
[Unit]
Description={title}
Wants=network-online.target
After=network-online.target docker.service

[Service]
User={user}
EnvironmentFile=-/etc/{name}/env
{prepare}ExecStart={command}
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
    compose = APPS / name / "compose.yaml"
    required = REQUIRED if compose.is_file() else REQUIRED | DOWNLOAD
    if missing := required - app.keys():
        raise AppError(f"{path}: missing {', '.join(sorted(missing))}")
    if unknown := app.keys() - required - OPTIONAL.keys():
        raise AppError(f"{path}: unknown {', '.join(sorted(unknown))}")
    app = OPTIONAL | app | {"compose": compose.is_file()}
    if app["name"] != name:
        raise AppError(f"{path}: name must be {name!r}")
    app |= from_compose(app, compose) if app["compose"] else from_download(app, path)
    if not re.fullmatch(r"[0-9A-Za-z][\w.+-]*", app["version"], re.ASCII):
        raise AppError(f"{path}: the version may only hold letters, digits and . _ + -")
    for folder in app["data"] + app["cache"]:
        if not re.fullmatch(r"/(etc|var/lib)/[a-z0-9][a-z0-9-]*", folder):
            raise AppError(f"{path}: data and cache must be folders such as /etc/{name} or /var/lib/{name}")
    if not re.fullmatch(r"dns:\d+|http:\d+/\S*", app["check"]):
        raise AppError(f"{path}: check must look like dns:53 or http:8080/")
    return app


def from_download(app, path):
    """What follows from a release that gets downloaded."""
    if not re.fullmatch(r"[0-9a-f]{64}", app["sha256"]):
        raise AppError(f"{path}: sha256 must be 64 hexadecimal digits")
    if not app["url"].startswith("https://"):
        raise AppError(f"{path}: url must start with https://")
    return {"version": app["release"].removeprefix(f"{app['name']}-")}


def from_compose(app, path):
    """What follows from a compose.yaml. Any change to it is a new version."""
    text = path.read_text()
    images = [line.split(":", 1)[1].strip() for line in text.splitlines() if line.strip().startswith("image:")]
    tags = [re.fullmatch(r"\S+:([\w.-]+)@sha256:[0-9a-f]{64}", image) for image in images]
    if not tags or not all(tags):
        raise AppError(f"{path}: each image must look like name:tag@sha256:digest")
    return {"version": f"{tags[0][1]}-{hashlib.sha256(text.encode()).hexdigest()[:8]}",
            "command": f"{COMPOSE.format(name=app['name'])} up --pull never --no-color --remove-orphans",
            "packages": ["docker.io", "docker-cli", "docker-compose", *app["packages"]]}


def run(*command, quiet=False):
    """Run a command on the Proxmox host and return what it prints."""
    done = subprocess.run(command, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL if quiet else None, check=False)
    if done.returncode:
        raise AppError(f"this failed: {shlex.join(command[:3])}")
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
    # A question for example.com; the reply must repeat it, with our id, no error and an answer.
    question = b"HT\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(5)
        sock.sendto(question, (ip, int(rest)))
        reply = sock.recv(4096)
    return len(reply) > len(question) and reply[:2] == b"HT" and reply[3] & 15 == 0 and reply[6:8] != b"\0\0"


def is_up(ctid, check, seconds=60):
    """Wait for the app to answer."""
    return bool(wait(seconds, lambda: (ip := address(ctid)) and answers(ip, check)))


def download(app, folder):
    """Fetch the app on the host and refuse it unless it is exactly the tested file."""
    target = Path(folder) / "app.tar.gz"
    with urllib.request.urlopen(app["url"].format(release=app["release"]), timeout=60) as reply, target.open("wb") as out:
        digest = hashlib.sha256()
        while block := reply.read(1 << 20):
            digest.update(block)
            out.write(block)
    if digest.hexdigest() != app["sha256"]:
        raise AppError("the download is not the file that was tested, so it was not installed")
    return target


def private(entry):
    """Settings may hold passwords, so only the app itself may read them."""
    entry.mode = 0o600
    return entry


def pack_compose(name, folder):
    """The compose.yaml, in the shape of a download."""
    target = Path(folder) / "app.tar.gz"
    with tarfile.open(target, "w:gz") as tar:
        tar.add(APPS / name / "compose.yaml", arcname=f"{name}/compose.yaml")
    return target


def deploy(ctid, app):
    """Put this version next to the old one. Nothing running changes."""
    name, version = app["name"], app["version"]
    with tempfile.TemporaryDirectory() as tmp:
        program = pack_compose(name, tmp) if app["compose"] else download(app, tmp)
        run("pct", "push", str(ctid), str(program), "/root/app.tar.gz")
        files = Path(tmp) / "files.tar"
        with tarfile.open(files, "w") as tar:
            # Files only: folders that exist keep their owner and permissions.
            for file in filter(Path.is_file, (APPS / name / "files").rglob("*")):
                tar.add(file, arcname=file.relative_to(APPS / name / "files"), filter=private)
        run("pct", "push", str(ctid), str(files), "/root/files.tar")
    inside(ctid, f"""
        id {name} >/dev/null 2>&1 || useradd --system --user-group --home-dir / --shell /usr/sbin/nologin {name}
        rm -rf /opt/{name}/{version}
        mkdir -p /opt/{name}/{version} {" ".join(app["data"] + app["cache"])}
        tar -xzf /root/app.tar.gz -C /opt/{name}/{version} --strip-components=1 --no-same-owner
        rm /root/app.tar.gz
    """)
    if app["packages"]:
        inside(ctid, f"""
            export DEBIAN_FRONTEND=noninteractive
            apt-get -q update >/dev/null
            apt-get -yq install --no-install-recommends {" ".join(app["packages"])} >/dev/null
        """)
    if app["compose"]:
        # Now, and not at each start, so the app also starts when Docker's servers can't be reached.
        inside(ctid, f"sed -n 's/^ *image: //p' /opt/{name}/{version}/compose.yaml | xargs -n1 timeout 1800 docker pull -q")


def switch(ctid, app):
    """Start the version that deploy() put in place."""
    name, data = app["name"], " ".join(app["data"])
    prepare = f"TimeoutStartSec=infinity\nExecStartPre={app['prepare']}\n" if app["prepare"] else ""
    # Docker's containers choose who owns their files, and only root may speak to Docker.
    user = "root" if app["compose"] else name
    owner = ":" if app["compose"] else f"chown -R {name}: {data}; chown {name}: {' '.join(app['data'] + app['cache'])}"
    unit = UNIT.format(title=app["title"], name=name, user=user, prepare=prepare, command=app["command"],
                       data=" ".join(app["data"] + app["cache"]))
    timezone = run("timedatectl", "show", "-p", "Timezone", "--value")
    state = json.dumps({"app": name, "version": app["version"], "check": app["check"]})
    # --skip-old-files: settings that exist are the owner's and stay as they are.
    inside(ctid, f"""
        tar -xf /root/files.tar -C / --skip-old-files --no-same-owner
        for file in $(grep -rlsF @SECRET@ /etc/{name}); do
            while grep -qF @SECRET@ "$file"; do  # a new one for each
                sed -i "0,/@SECRET@/s//$(od -An -N24 -tx1 /dev/urandom | tr -d ' \\n')/" "$file"
            done
        done
        for file in $(grep -rlsE '@(ADDRESS|TIMEZONE)@' /etc/{name}); do
            sed -i "s|@ADDRESS@|{address(ctid)}|g; s|@TIMEZONE@|{timezone}|g" "$file"
        done
        {owner}
        rm /root/files.tar
        ln -sfn {app['version']} /opt/{name}/current
        printf %s {shlex.quote(unit)} >/etc/systemd/system/{name}.service
        systemctl daemon-reload
        systemctl enable -q {name}
        systemctl restart {name} || {{ journalctl -au {name} --no-pager | tail -n 40 >&2; exit 1; }}
        printf %s {shlex.quote(state)} >{STATE}
    """)


def must_answer(ctid, app):
    """Fail, and show the app's log, unless the app answers."""
    name = app["name"]

    def outcome():
        if int(inside(ctid, f"systemctl show -P NRestarts {name}", quiet=True)) >= CRASHES:
            return "keeps crashing"
        return is_up(ctid, app["check"], seconds=1) and "answers"

    result = wait(app["patience"], outcome) or "does not answer"
    if result != "answers":
        # From the moment switch() wrote the service. The first error is the one that explains the rest.
        log = inside(ctid, f"journalctl -au {name} --no-pager --since=@$(stat -c %Y /etc/systemd/system/{name}.service)")
        lines = log.splitlines()
        print("\n".join(lines if len(lines) <= 60 else [*lines[:40], "[...]", *lines[-20:]]))
        raise AppError(f"{app['title']} {app['version']} {result}")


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
    gpu = []
    if app["gpu"]:
        if not all(Path(device).exists() for device in GPU):
            raise AppError(f"{app['title']} needs an AMD graphics card, and this machine shows none ({' and '.join(GPU)})")
        # The container holds only this app, so everyone in it may use the card.
        gpu = [word for i, device in enumerate(GPU) for word in (f"--dev{i}", f"{device},mode=0666")]
    ctid = run("pvesh", "get", "/cluster/nextid")
    print(f"Installing {app['title']} {app['version']} in container {ctid}")
    run("pct", "create", ctid, template(), "--hostname", name, "--unprivileged", "1",
        "--features", "nesting=1,keyctl=1" if app["compose"] else "nesting=1",
        "--cores", str(app["cores"]), "--memory", str(app["memory"]), "--rootfs", f"{storage}:{app['disk']}",
        "--net0", f"name=eth0,bridge={bridge},ip=dhcp", "--onboot", "1", "--tags", "heretek", *gpu)
    try:
        run("pct", "start", ctid)
        if not wait(60, lambda: address(ctid)):
            raise AppError(f"the container got no network address from {bridge}")
        deploy(ctid, app)
        switch(ctid, app)
        must_answer(ctid, app)
    except BaseException:
        subprocess.run(["pct", "stop", ctid], check=False)
        subprocess.run(["pct", "destroy", ctid], check=False)
        raise
    print(f"{app['title']} is running at {address(ctid)}. Its settings are in {app['data'][0]}, in container {ctid}")
    if app["after"]:
        print(app["after"].format(container=ctid))


def installed(ctid):
    """Which app and version a container holds."""
    try:
        return json.loads(inside(ctid, f"cat {STATE}", quiet=True))
    except (AppError, ValueError) as error:
        raise AppError(f"container {ctid} is not running or holds no Heretek app") from error


def update(ctid):
    """Update one container, one update at a time."""
    with open(f"/run/heretek-{ctid}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = installed(ctid)
        app = load(old["app"])
        if old["version"] == app["version"]:
            print(f"{ctid}: {app['title']} {app['version']} is the newest version")
            return
        print(f"{ctid}: updating {app['title']} from {old['version']} to {app['version']}")
        replace(ctid, old, app)
        print(f"{ctid}: done")


def replace(ctid, old, app):
    """Switch to the new version. If anything goes wrong, put the old one back."""
    name, backup = app["name"], f"/var/backups/{app['name']}.tar"
    stop = f"systemctl stop {name}"
    if app["compose"]:
        # When compose gives up by itself, it leaves containers running that still write to the data.
        stop += f"; {COMPOSE.format(name=name)} down --remove-orphans"
    data = " ".join(folder[1:] for folder in app["data"])
    deploy(ctid, app)
    inside(ctid, f"rm -f {backup}")
    try:
        # The backup gets its name once it is complete, so half a backup is never restored.
        inside(ctid, f"""
            {stop}
            umask 077
            tar -C / -cf {backup}.part {data} opt/{name}/current etc/systemd/system/{name}.service {STATE[1:]}
            mv {backup}.part {backup}
        """)
        switch(ctid, app)
        must_answer(ctid, app)
    except (Exception, KeyboardInterrupt) as error:
        inside(ctid, f"""
            if [ -f {backup} ]; then
                {stop}
                cd /
                rm -rf {data} opt/{name}/current
                tar -xf {backup}
                systemctl daemon-reload
            fi
            rm -rf /opt/{name}/{app['version']}
            systemctl start {name}
        """)
        back = "is running again" if is_up(ctid, old["check"], app["patience"]) else "does not answer either"
        raise AppError(f"the update failed ({error}). The old version was put back and {back}") from error
    inside(ctid, f"find /opt/{name} -mindepth 1 -maxdepth 1 -type d ! -name {app['version']} -exec rm -rf {{}} +")
    if app["compose"]:
        inside(ctid, "docker image prune -af >/dev/null")


def check(ctid):
    """Say whether the app in a container answers."""
    app = installed(ctid)
    if not is_up(ctid, app["check"], seconds=30):
        raise AppError(f"{ctid}: {app['app']} does not answer")
    print(f"{ctid}: {app['app']} {app['version']} answers at {address(ctid)}")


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
    # A lost connection or a shutdown is handled like Ctrl-C: what was started is undone.
    for number in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(number, signal.default_int_handler)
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

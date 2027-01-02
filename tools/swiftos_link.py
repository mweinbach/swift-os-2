#!/usr/bin/env python3
"""Talk to a machine running the SwiftOS USB link, or manage the boot slots
on a capture drive plugged into this computer.

    swiftos_link.py find                     list reachable machines
    swiftos_link.py info                     machine, slots, and USB ports
    swiftos_link.py pull [NAME] [-o DIR]     copy captures over the link
    swiftos_link.py capture                  take a fresh capture and copy it
    swiftos_link.py run IMAGE [options]      start an image once
    swiftos_link.py test [IMAGE] [options]   build, start, and collect a kernel run
    swiftos_link.py console [COMMAND]        talk to a running kernel's own USB console
    swiftos_link.py install [--erase SERIAL] install SwiftOS on the internal disk
    swiftos_link.py update [IMAGE] [options] try a new kernel there and keep it
    swiftos_link.py system [start|link|...]  inspect or switch the installed system
    swiftos_link.py data ls|get|put|...      files in the installed /data
    swiftos_link.py flash IMAGE [options]    install an image in a slot
    swiftos_link.py boot a                   start that slot once
    swiftos_link.py confirm a                keep it as the confirmed slot
    swiftos_link.py peek 0xa600000 8         read registers
    swiftos_link.py sh 'uname -a'            run a command on the machine
    swiftos_link.py shell                    interactive prompt
    swiftos_link.py help                     every command the machine accepts

    swiftos_link.py drive [DRIVE] show       inspect or change a drive offline
"""
from __future__ import annotations

import argparse
import contextlib
from datetime import datetime
import glob
import gzip
import hashlib
import io
import os
from pathlib import Path, PurePosixPath
import re
import select
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import tarfile
import termios
import time
import tty

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "tools" / "capture"))
import bootcfg  # noqa: E402
import installer  # noqa: E402
import kloop  # noqa: E402
import swiftos_capture as capture  # noqa: E402

PORT, DISCOVERY, ADDRESS = 0x5357, 0x5358, "10.83.87.1"


class LinkError(Exception):
    pass


class LinkLost(LinkError):
    """The connection broke. The command may or may not have run."""


# Commands with the same outcome when sent twice, so they may be repeated
# after a broken connection. Register reads are left out on purpose.
REPEATABLE = {"ping", "help", "info", "status", "ports", "ls", "get", "tar", "dmesg", "log", "memmap",
              "put", "upload", "config", "result", "files", "replace", "clock",
              "disk list", "disk read", "disk sum", "disk stage", "disk info", "disk control", "disk control-write",
              "data ls", "data get", "data sum", "data df", "data tar", "data put", "data unpack", "data mkdir"}
RECONNECT_WAIT = 30.0


class Refused(LinkError):
    pass


# --------------------------------------------------------------- discovery

def command_output(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def broadcasts():
    text = command_output("ip", "-4", "addr") if shutil.which("ip") else command_output("/sbin/ifconfig")
    return sorted({"255.255.255.255", *re.findall(r"(?:brd|broadcast) (\d+\.\d+\.\d+\.\d+)", text)})


def discover(wait=1.0):
    """Returns [(address, port, description)] for machines that answer."""
    socks = []
    try:
        s4 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s4.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        socks.append(s4)
        for b in broadcasts():
            try:
                s4.sendto(b"SWL1?", (b, DISCOVERY))
            except OSError:
                pass
    except OSError:
        pass
    try:
        s6 = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        socks.append(s6)
        for index, name in socket.if_nameindex():
            if name.startswith(("lo", "utun", "awdl", "llw", "gif", "stf", "docker", "veth")):
                continue
            try:
                s6.sendto(b"SWL1?", ("ff02::1", DISCOVERY, 0, index))
            except OSError:
                pass
    except OSError:
        pass
    found, end = {}, time.monotonic() + wait
    while socks and (left := end - time.monotonic()) > 0:
        ready = select.select(socks, [], [], left)[0]
        for s in ready:
            try:
                data, src = s.recvfrom(512)
            except OSError:
                continue
            m = re.match(rb"SWL1! swiftos-link \d+ (\S+) (\d+) ?(.*)", data.strip())
            if m:
                host = src[0]
                if len(src) == 4 and src[3] and "%" not in host:
                    host += f"%{src[3]}"
                found[host] = (host, int(m.group(2)), m.group(3).decode("ascii", "replace"))
                end = min(end, time.monotonic() + 0.2)
    for s in socks:
        s.close()
    return sorted(found.values(), key=lambda f: ":" in f[0])


def serial_ports():
    return sorted(glob.glob("/dev/cu.usbmodemSWLINK*") + glob.glob("/dev/serial/by-id/*SWLINK*"))


def console_ports():
    return sorted(glob.glob("/dev/cu.usbmodemSWKERN*") + glob.glob("/dev/serial/by-id/*SWKERN*"))


def open_console(path=None):
    for p in [path] if path else console_ports():
        try:
            return kloop.Console(Serial(p))
        except (OSError, LinkError):
            if path:
                raise
    return None


def console_cmd(argv, args):
    end = time.monotonic() + args.wait
    while (c := open_console(args.serial)) is None:
        if time.monotonic() >= end:
            raise LinkError("no kernel console found; start the kernel with start=link stay=SECONDS")
        time.sleep(0.5)
    with contextlib.closing(c):
        c.ask("hello")
        if argv:
            show(c.run(argv[0] if len(argv) == 1 else shlex.join(argv)))
            return
        show(c.ask("log").encode())
        print(kloop.CONSOLE_HELP + "Type exit to leave.", file=sys.stderr)
        while True:
            line = input("kernel> ").strip()
            if line in ("exit", "quit"):
                return
            if line:
                try:
                    show(c.run(line))
                except kloop.FileRefused as e:
                    print(f"error: {e}", file=sys.stderr)
                if line in ("done", "reset", "off", "link"):
                    return


# --------------------------------------------------------------- transport

class Stream:
    def __init__(self):
        self.buffer = b""

    def line(self, timeout):
        end = time.monotonic() + timeout
        while b"\n" not in self.buffer:
            self.buffer += self.recv(max(end - time.monotonic(), 0.01))
            if len(self.buffer) > 1 << 20:
                raise LinkError("unexpected data from the machine")
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line

    def exact(self, n, timeout):
        parts, have = [self.buffer[:n]], min(n, len(self.buffer))
        self.buffer = self.buffer[have:]
        while have < n:
            chunk = self.recv(timeout)
            parts.append(chunk[:n - have])
            self.buffer = chunk[n - have:]
            have += len(parts[-1])
        return b"".join(parts)


class TCP(Stream):
    # After `quiet` silent seconds a ping on a second connection checks that
    # the machine is still there. It may stay unreachable for `patience`.
    quiet, patience = 8.0, 24.0
    address, watch = None, False
    gone = None  # Returns true once the machine is known to have moved on.
    glance = 0.5  # Seconds between looks at `gone`.

    def __init__(self, host, port=PORT, timeout=3.0):
        super().__init__()
        self.address = (host, port)
        self.sock = socket.create_connection(self.address, timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.name = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        darwin = sys.platform == "darwin"
        for option, value in ((getattr(socket, "TCP_KEEPIDLE", getattr(socket, "TCP_KEEPALIVE", None)), 10),
                              (getattr(socket, "TCP_KEEPINTVL", None), 5),
                              (getattr(socket, "TCP_KEEPCNT", None), 4),
                              # Give up on unacknowledged data: seconds on macOS, milliseconds on Linux.
                              (0x80 if darwin else getattr(socket, "TCP_USER_TIMEOUT", None), 30 if darwin else 30000)):
            if option is not None:
                with contextlib.suppress(OSError):
                    self.sock.setsockopt(socket.IPPROTO_TCP, option, value)

    def alive(self):
        try:
            with socket.create_connection(self.address, timeout=3) as probe:
                probe.settimeout(3)
                probe.sendall(b"SWL1 0 ping\n")
                return probe.recv(64)[:2] in (b"OK", b"ER")
        except OSError:
            return False

    def send(self, data):
        try:
            self.sock.settimeout(60)
            self.sock.sendall(data)
        except OSError as e:
            raise LinkLost(f"lost {self.name}: {e}") from None

    def recv(self, timeout):
        heard = probed = time.monotonic()
        end = heard + timeout
        while True:
            left = max(end - time.monotonic(), 0.01)
            if self.watch:
                left = min(left, self.quiet, self.glance if self.gone else self.quiet)
            try:
                self.sock.settimeout(left)
                data = self.sock.recv(1 << 16)
                break
            except socket.timeout:
                if time.monotonic() >= end:
                    raise LinkLost(f"{self.name} did not answer") from None
                if self.gone:
                    if self.gone():
                        raise LinkLost(f"{self.name} stopped answering")
                    if time.monotonic() - probed < self.quiet:
                        continue
                if self.alive():
                    heard = time.monotonic()
                elif time.monotonic() - heard > self.patience:
                    raise LinkLost(f"{self.name} stopped answering; the machine may have restarted "
                                   "or lost its cable") from None
                probed = time.monotonic()
            except OSError as e:
                raise LinkLost(f"lost {self.name}: {e}") from None
        if not data:
            raise LinkLost(f"{self.name} closed the connection")
        return data

    def close(self):
        self.sock.close()


class Serial(Stream):
    def __init__(self, path):
        super().__init__()
        self.name = path
        self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        try:
            tty.setraw(self.fd)
            attrs = termios.tcgetattr(self.fd)
            attrs[2] |= termios.CLOCAL | termios.CREAD
            attrs[4] = attrs[5] = termios.B115200
            termios.tcsetattr(self.fd, termios.TCSANOW, attrs)
            termios.tcflush(self.fd, termios.TCIFLUSH)
        except termios.error as e:
            os.close(self.fd)
            raise LinkError(f"{path} is not a serial port: {e}") from None

    def send(self, data):
        view = memoryview(data)
        while view:
            if not select.select([], [self.fd], [], 30)[1]:
                raise LinkLost(f"{self.name} stopped accepting data")
            try:
                view = view[os.write(self.fd, view[:16384]):]
            except BlockingIOError:
                pass
            except OSError as e:
                raise LinkLost(f"lost {self.name}: {e}") from None

    def recv(self, timeout):
        if not select.select([self.fd], [], [], timeout)[0]:
            raise LinkLost(f"{self.name} did not answer")
        try:
            data = os.read(self.fd, 1 << 16)
        except BlockingIOError:
            return b""
        except OSError as e:
            raise LinkLost(f"lost {self.name}: {e}") from None
        if not data:
            raise LinkLost(f"{self.name} closed")
        return data

    def close(self):
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1


class Link:
    reopen = None  # Returns a fresh Link when the connection breaks.
    broken = False

    def __init__(self, stream, key, timeout=600.0):
        self.stream, self.timeout = stream, timeout
        try:
            if isinstance(stream, Serial):
                stream.send(b"\n")  # Ends any half-typed line.
            hello = self.exchange("hello", timeout=5).decode("ascii", "replace").split()
            if len(hello) != 4 or hello[0] != "swiftos-link":
                raise LinkError(f"{stream.name} is not a SwiftOS link")
            self.stage = hello[2]
            if not key:
                raise LinkError(f"no link key at {bootcfg.key_path()}; run "
                                "`swiftos_link.py drive DRIVE pair` with the drive plugged in here")
            self.exchange("auth " + hashlib.sha256(key + hello[3].encode()).hexdigest(), timeout=10)
            if isinstance(stream, TCP) and stream.address:
                stream.watch = True
        except BaseException:
            stream.close()
            raise

    def restore(self):
        fresh = self.reopen()
        self.stream, self.stage, self.broken = fresh.stream, fresh.stage, False

    def call(self, command, payload=b"", timeout=None):
        if self.reopen is None:
            return self.exchange(command, payload, timeout)
        if self.broken:
            self.restore()
        name = (command.split() or [""])[0]
        again = name in REPEATABLE or " ".join(command.split()[:2]) in REPEATABLE
        for attempt in range(3):
            try:
                return self.exchange(command, payload, timeout)
            except LinkLost as e:
                self.stream.close()
                self.broken = True
                if not again:
                    raise LinkLost(f"{e}. `{name}` may have run; check before repeating it") from None
                if attempt == 2:
                    raise
                print(f"{e}; reconnecting...", file=sys.stderr)
                self.restore()

    def exchange(self, command, payload=b"", timeout=None):
        if "\n" in command or "\r" in command or not command.isascii():
            raise LinkError("commands must be one line of ASCII")
        self.stream.send(f"SWL1 {len(payload)} {command}\n".encode() + payload)
        timeout = timeout or self.timeout
        end = time.monotonic() + timeout
        while True:
            # A serial port may carry console text ahead of the reply.
            m = re.search(rb"(OK|ERR) (\d+)$", self.stream.line(max(end - time.monotonic(), 0.01)))
            if m:
                break
            if isinstance(self.stream, TCP):
                raise LinkError("malformed reply")
        body = self.stream.exact(int(m.group(2)), 60)
        if m.group(1) == b"ERR":
            raise Refused(body.decode("utf-8", "replace").strip() or f"{command.split()[0]} failed")
        return body

    def launch(self, gone, command="run"):
        """Starts the staged kernel, or another restart. The reply can get
        lost as the machine restarts, so stop waiting once `gone()` is true."""
        if isinstance(self.stream, TCP):
            self.stream.gone = gone
        try:
            return self.text(command)
        finally:
            if isinstance(self.stream, TCP):
                self.stream.gone = None

    def text(self, command, payload=b""):
        return self.call(command, payload).decode("utf-8", "replace")

    def close(self):
        self.stream.close()

    def stage_payload(self, p: bootcfg.Payload):
        for kind, data in p.files.items():
            print(f"sending {kind} ({len(data) / 2**20:.1f} MiB)...", file=sys.stderr)
            self.call(f"put {kind} {bootcfg.sha(data)}", data)
        self.call("config " + p.config())


def split_host(text):
    m = re.fullmatch(r"\[(.+)\](?::(\d+))?", text) or re.fullmatch(r"([^:]+):(\d+)", text)
    return (m.group(1), int(m.group(2) or PORT)) if m else (text, PORT)


def connect(args):
    link = open_link(args)
    again = argparse.Namespace(**{**vars(args), "wait": RECONNECT_WAIT})
    link.reopen = lambda: open_link(again)
    return link


def open_link(args):
    key = bootcfg.read_key(Path(args.key) if args.key else bootcfg.key_path())
    host = args.host or os.environ.get("SWIFTOS_LINK")
    end = time.monotonic() + args.wait
    while True:
        problem = None
        if args.serial:
            candidates = [lambda: Serial(args.serial)]
        elif host:
            candidates = [(lambda: Serial(host)) if host.startswith("/") else (lambda: TCP(*split_host(host)))]
        else:
            found = discover()
            candidates = [lambda f=f: TCP(f[0], f[1]) for f in found]
            if not found:
                candidates = [lambda: TCP(ADDRESS, PORT, 1.0)]
            candidates += [lambda p=p: Serial(p) for p in serial_ports()]
        for c in candidates:
            try:
                return Link(c(), key, args.timeout)
            except Refused as e:
                raise LinkError(f"the machine refused this computer's link key ({e})") from None
            except (OSError, LinkError) as e:
                if "no link key" in str(e):
                    raise
                problem = e
        if time.monotonic() >= end:
            if args.serial or host:
                raise LinkError(f"cannot reach {args.serial or host}: {problem}")
            if console_ports():
                raise LinkError("SwiftOS is running on this machine; `system link` restarts it into the USB link, "
                                "and `console`, `system`, `data`, `update`, and `test` work from here")
            raise LinkError("no machine found. Check the USB-C cable and that the USB link is running, "
                            "or pass --wait 120 to keep looking.")
        time.sleep(1)


# ---------------------------------------------------------------- commands

def show(data: bytes):
    sys.stdout.flush()
    sys.stdout.buffer.write(data if not data or data.endswith(b"\n") else data + b"\n")
    sys.stdout.buffer.flush()


def unpack(blob: bytes, dest: Path):
    """Extracts regular files and directories only."""
    dest.mkdir(parents=True, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(blob)) as tar:
        for m in tar:
            rel = PurePosixPath(m.name)
            if rel.is_absolute() or ".." in rel.parts:
                raise LinkError(f"unsafe path in archive: {m.name}")
            target = dest.joinpath(*rel.parts)
            if m.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif m.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(m) as src, open(target, "wb") as out:
                    shutil.copyfileobj(src, out)


def pull(link, names, out, decode=True):
    if not names:
        names = re.findall(r"^capture (\S+)$", link.text("status"), re.M)
        if not names:
            raise LinkError("no captures on the drive; run `capture` to take one")
    dest = Path(out) if out else Path.cwd() / f"capture-{datetime.now():%Y%m%d-%H%M%S}"
    inv = capture.inventory_tool(True) if decode else None
    for n in names:
        target = dest / PurePosixPath(n).name
        if target.exists():
            raise LinkError(f"{target} already exists")
        print(f"fetching {n}...", file=sys.stderr)
        unpack(link.call(f"tar {n}"), target)
        if decode and capture.RUN.match(target.name):
            capture.report(target, capture.decode.decode(target, inv, None))
    print(dest)


def shell(link):
    print(f"connected to {link.stream.name} ({link.stage}). Type help, or exit to leave.")
    while True:
        try:
            line = input("swiftos> ").strip()
        except (EOFError, KeyboardInterrupt):
            print()
            return
        if line in ("exit", "quit"):
            return
        if not line:
            continue
        try:
            show(link.call(line))
        except Refused as e:
            print(f"error: {e}")
            continue
        except LinkError as e:
            if link.reopen is None:
                raise
            print(f"error: {e}\nThe next command reconnects.")
            continue
        if line.split()[0] in ("reboot", "poweroff", "done", "boot", "run") and link.stage == "linux":
            return


def remote(argv, args, stack):
    cmd = argv[0]
    p = argparse.ArgumentParser(prog=f"swiftos_link.py {cmd}")
    if cmd in ("run", "flash"):
        p.add_argument("image")
        bootcfg.add_payload_args(p)
        if cmd == "flash":
            p.add_argument("--slot", choices=("a", "b"))
            p.add_argument("--boot", action="store_true", help="start the new slot once")
        a = p.parse_args(argv[1:])
        payload = bootcfg.Payload.from_args(a.image, a)
        link = stack.enter_context(contextlib.closing(connect(args)))
        image = payload.files["image"]
        if cmd == "run" and link.stage == "linux" and image[4:8] == b"zimg" and "dtb" not in payload.files:
            # kexec takes only the uncompressed kernel.
            try:
                payload.files["image"] = bootcfg.unpack_zboot(image)
            except (bootcfg.ConfigError, bootcfg.live.LiveError, OSError):
                pass
        link.stage_payload(payload)
        if cmd == "run":
            show(link.call("run"))
            return
        reply = link.text(f"flash {a.slot or ''}".strip())
        print(reply.strip())
        if a.boot:
            show(link.call("boot " + re.search(r"slot ([ab])", reply).group(1)))
    elif cmd == "test" or cmd in installer.COMMANDS:
        again = argparse.Namespace(**{**vars(args), "wait": 0})
        # An explicit address may name another machine than the console does.
        near = not (args.host or args.serial or os.environ.get("SWIFTOS_LINK"))
        machine = installer.Machine(lambda: connect(args), lambda: connect(again), (LinkError, OSError), LinkLost,
                                    console=open_console if near else None,
                                    appeared=(lambda: bool(console_ports())) if near else None)
        if cmd != "test":
            installer.run(argv, machine)
            return
        kloop.add_args(p)
        a = p.parse_args(argv[1:])
        kloop.run(a, lambda: machine.link(a.limit), lambda: connect(again), (LinkError, OSError), LinkLost,
                  console=open_console if near else None, appeared=(lambda: bool(console_ports())) if near else None)
    elif cmd == "result":
        p.add_argument("what", nargs="?", default="log", choices=("log", "screen"))
        p.add_argument("-o", "--out")
        a = p.parse_args(argv[1:])
        link = stack.enter_context(contextlib.closing(connect(args)))
        data = link.call(f"result {a.what}")
        if a.what == "log":
            show(data)
            return
        image = kloop.png(gzip.decompress(data))
        if not image:
            raise LinkError("the kernel left no screen")
        out = a.out or "screen.png"
        Path(out).write_bytes(image)
        print(f"saved {out}")
    elif cmd in ("pull", "capture"):
        if cmd == "pull":
            p.add_argument("names", nargs="*")
        p.add_argument("-o", "--out")
        p.add_argument("--no-decode", action="store_true")
        a = p.parse_args(argv[1:])
        link = stack.enter_context(contextlib.closing(connect(args)))
        names = a.names if cmd == "pull" else [link.text("capture").strip()]
        pull(link, names, a.out, not a.no_decode)
    elif cmd in ("get", "read"):
        p.add_argument("what", nargs=1 if cmd == "get" else 2)
        p.add_argument("-o", "--out")
        a = p.parse_args(argv[1:])
        link = stack.enter_context(contextlib.closing(connect(args)))
        data = link.call(" ".join([cmd, *a.what]))
        out = a.out or (PurePosixPath(a.what[0]).name if cmd == "get" else None)
        if out == "-" or (not out and not sys.stdout.isatty()):
            sys.stdout.buffer.write(data)
        elif out:
            Path(out).write_bytes(data)
            print(f"saved {len(data)} bytes to {out}")
        else:
            for i in range(0, len(data), 16):
                print(f"{int(a.what[0], 0) + i:08x}  {data[i:i + 16].hex(' ')}")
    elif cmd == "upload":
        p.add_argument("file")
        p.add_argument("name", nargs="?")
        a = p.parse_args(argv[1:])
        data = Path(a.file).read_bytes()
        link = stack.enter_context(contextlib.closing(connect(args)))
        show(link.call(f"upload {a.name or Path(a.file).name} {bootcfg.sha(data)}", data))
    elif cmd == "shell":
        shell(stack.enter_context(contextlib.closing(connect(args))))
    elif cmd == "put":
        raise LinkError("use `run IMAGE` or `flash IMAGE`")
    else:
        link = stack.enter_context(contextlib.closing(connect(args)))
        show(link.call(" ".join(argv)))


# ------------------------------------------------------------------- drive

def drive_cmd(argv):
    actions = ("show", "install", "erase", "default", "once", "confirm", "pair", "set")
    p = argparse.ArgumentParser(prog="swiftos_link.py drive", description="Manage boot slots on a drive plugged in here.")
    p.add_argument("words", nargs="+", metavar="[DRIVE] ACTION [VALUE]",
                   help=f"ACTION is one of: {', '.join(actions)}. install takes an image, set takes KEY=VALUE.")
    p.add_argument("--slot", choices=("a", "b"))
    p.add_argument("--timeout", type=int, help="menu timeout in seconds, with default")
    p.add_argument("--serial-link", action=argparse.BooleanOptionalAction, default=None)
    bootcfg.add_payload_args(p)
    a = p.parse_intermixed_args(argv)
    words = a.words
    where = None if words[0] in actions else words.pop(0)
    if not words or words[0] not in actions:
        p.error(f"expected one of: {', '.join(actions)}")
    action, rest = words[0], words[1:]
    if where is None:
        found = [d["path"] for d in capture.drives() if capture.child(Path(d["path"]), "SWIFTOS").is_dir()]
        if len(found) != 1:
            raise LinkError("name the drive's mount point: swiftos_link.py drive DRIVE " + action)
        where = found[0]
    base = capture.child(capture.choose(where), "SWIFTOS")
    if not capture.child(base, capture.MARKER).exists():
        raise LinkError(f"{where} is not a capture drive; run swiftos_capture.py prepare first")
    boot = capture.child(base, "BOOT")

    def value():
        if len(rest) != 1:
            p.error(f"{action} takes one value")
        return rest[0]

    if action != "show" and not capture.child(boot, "MENU.CFG").exists():
        boot.mkdir(exist_ok=True)
        bootcfg.write_menu(boot, "capture" if capture.child(base, "LIVE").exists() else "probe")
    state = bootcfg.read_state(boot)
    if action == "install":
        payload = bootcfg.Payload.from_args(value(), a)
        slot = bootcfg.install(boot, payload, a.slot)
        print(f"installed {payload.settings['name']} ({payload.kind}) in slot {slot}")
    elif action == "erase":
        slot = value()
        shutil.rmtree(bootcfg.slot_dir(boot, slot), ignore_errors=True)
        bootcfg.write_state(boot, {k: "none" if v == slot else v for k, v in state.items()})
    elif action == "default":
        bootcfg.write_menu(boot, value(), a.timeout, a.serial_link)
    elif action == "once":
        if value() not in (*bootcfg.TARGETS, "none"):
            raise LinkError(f"choose one of: {', '.join(bootcfg.TARGETS)}, none")
        bootcfg.write_state(boot, {**state, "once": value()})
    elif action == "confirm":
        if not bootcfg.slot_info(boot, value()):
            raise LinkError(f"slot {value()} is empty")
        bootcfg.write_state(boot, {**state, "active": value(), "trial": "none",
                                   "failed": "none" if state["failed"] == value() else state["failed"]})
    elif action == "pair":
        theirs, host = bootcfg.read_key(capture.child(boot, "LINK.KEY")), bootcfg.key_path()
        if theirs and not host.exists():
            bootcfg.save_key(host, theirs)
        bootcfg.pair(boot)
        bootcfg.write_link_config(boot, {})
        print(f"paired; this computer's key is in {host}")
    elif action == "set":
        bootcfg.write_link_config(boot, bootcfg.parse_settings(rest))
    print(bootcfg.describe(boot))


OPTIONS = ("--host", "--serial", "--key", "--wait", "--timeout")


def hoist_options(argv):
    """Moves connection options written after the command in front of it, so
    that `find --wait 60` works like `--wait 60 find`."""
    name = lambda a: a.split("=", 1)[0]  # noqa: E731
    i = 0
    while i < len(argv) and name(argv[i]) in OPTIONS:
        i += 1 if "=" in argv[i] else 2
    # `drive` has its own --timeout, and `sh` passes its words on verbatim.
    if i >= len(argv) or argv[i] in ("drive", "sh") or argv[i].startswith("-"):
        return argv
    front, rest = argv[:i], [argv[i]]
    i += 1
    while i < len(argv):
        a = argv[i]
        if a == "--":
            rest += argv[i:]
            break
        if name(a) in OPTIONS:
            n = 1 if "=" in a else 2
            front += argv[i:i + n]
        else:
            n = 2 if a == "--args" else 1
            rest += argv[i:i + n]
        i += n
    return front + rest


def main(argv=None):
    argv = hoist_options(list(sys.argv[1:] if argv is None else argv))
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                usage="swiftos_link.py [options] COMMAND [ARGS...]")
    p.add_argument("--host", help="address[:port] of the machine (or set SWIFTOS_LINK)")
    p.add_argument("--serial", metavar="DEVICE", help="use this serial port")
    p.add_argument("--key", metavar="FILE", help=f"link key file (default {bootcfg.key_path()})")
    p.add_argument("--wait", type=float, default=0, metavar="SECONDS", help="keep looking for the machine")
    p.add_argument("--timeout", type=float, default=600, metavar="SECONDS", help="how long a command may take")
    p.add_argument("command", nargs=argparse.REMAINDER)
    args = p.parse_args(argv)
    if not args.command:
        p.print_help()
        return 2
    try:
        if args.command[0] == "console":
            try:
                console_cmd(args.command[1:], args)
            except EOFError:
                pass
        elif args.command[0] == "drive":
            drive_cmd(args.command[1:])
        elif args.command[0] == "find":
            end = time.monotonic() + args.wait
            while True:
                found = [f"{h} port {port} {name}".rstrip() for h, port, name in discover()] + serial_ports() + console_ports()
                if found or time.monotonic() >= end:
                    break
                time.sleep(1)
            print("\n".join(found) or "no machine found")
            return 0 if found else 1
        else:
            with contextlib.ExitStack() as stack:
                remote(args.command, args, stack)
    except (LinkError, kloop.LoopError, bootcfg.live.LiveError, bootcfg.ConfigError, capture.Fail, OSError, tarfile.TarError, struct.error) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())

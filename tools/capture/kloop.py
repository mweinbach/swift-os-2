"""One round of kernel testing on a machine attached over the USB link:
prepare the drive, start the kernel, wait for the link, collect the output."""
from __future__ import annotations

from datetime import datetime
import gzip
import hashlib
from pathlib import Path
import re
import secrets
import shlex
import shutil
import struct
import subprocess
import sys
import time
import zlib

import bootcfg
import live

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
IMAGE = ROOT / ".build" / "swiftos-kernel.img"
LOADER = ROOT / ".build" / "uefi" / "probe.efi"
CACHE = ROOT / ".build" / "live" / "cache"


class LoopError(Exception):
    pass


def note(text):
    print(text, file=sys.stderr, flush=True)


def add_args(p):
    p.add_argument("image", nargs="?", help="SWKERN01 kernel (default: build this checkout's kernel)")
    p.add_argument("--hold", type=int, default=5, metavar="SECONDS", help="time the kernel stays on screen")
    p.add_argument("--args", default="", help="more kernel options")
    p.add_argument("--fault", action="store_true", help="make the kernel raise an exception")
    p.add_argument("--dtb", metavar="FILE", help="device tree for the kernel (default: the detected board's)")
    p.add_argument("--initrd", metavar="FILE")
    p.add_argument("--load", metavar="ADDR", help="2 MiB aligned physical address for the kernel")
    p.add_argument("--limit", type=float, default=420, metavar="SECONDS", help="how long to wait for the link")
    p.add_argument("-o", "--out", metavar="DIR", help="where to save the log and screen")
    p.add_argument("--no-build", action="store_true", help="use what is already built")
    p.add_argument("--cmd", action="append", default=[], metavar="COMMAND",
                   help="run a command on the kernel's console before it finishes (repeatable; needs start=link)")
    p.add_argument("--keep-loader", action="store_true", help="leave the drive's boot loader alone")


def build(*targets):
    if not targets or not shutil.which("make"):
        return
    note(f"building {' '.join(targets)}...")
    r = subprocess.run(["make", "-s", *targets], cwd=ROOT, capture_output=True, text=True)
    if r.returncode:
        raise LoopError(f"make {' '.join(targets)} failed:\n{r.stdout[-2000:]}{r.stderr[-3000:]}")


def fields(text):
    return {k: v.strip() for k, _, v in (line.partition(" ") for line in text.splitlines())}


# ------------------------------------------------------------ preparation

def overlay() -> bytes:
    """Current scripts, to append to an older initramfs."""
    c = live.Cpio()
    c.ino = 0x7e000000
    c.file("init", (HERE / "live-init.sh").read_bytes(), 0o755)
    c.file("etc/link.sh", (HERE / "link.sh").read_bytes(), 0o755)
    return c.finish()


def with_overlay(initrd: bytes) -> bytes:
    """Appends the overlay, replacing one left by an earlier run."""
    extra = overlay()
    if initrd.endswith(extra):
        return initrd
    if initrd[:2] == b"\x1f\x8b":
        z = zlib.decompressobj(31)
        try:
            z.decompress(initrd)
        except zlib.error:
            pass
        else:
            tail = z.unused_data.lstrip(b"\0")
            if z.eof and tail[:6] == b"070701" and tail[6:8] == b"7E":
                initrd = initrd[:len(initrd) - len(z.unused_data)]
    return initrd + bytes(-len(initrd) % 4) + extra


def plain_kernel(link, digest, cache: Path):
    """The uncompressed form of the drive's live kernel, or None if it is
    uncompressed already."""
    cached = cache / f"return-{digest[:16]}.img"
    if cached.exists():
        return cached.read_bytes()
    local = cache / f"kernel-{live.FORMAT}" / "vmlinuz"
    kernel = local.read_bytes() if local.exists() and live.digest(local) == digest else None
    if kernel is None:
        note("fetching the live kernel from the drive...")
        kernel = link.call("get LIVE/VMLINUZ.EFI")
    if kernel[4:8] != b"zimg":
        return None
    image = bootcfg.unpack_zboot(kernel)
    cache.mkdir(parents=True, exist_ok=True)
    cached.write_bytes(image)
    return image


def replace(link, what, data):
    note(f"updating {what} on the drive ({len(data) / 2**20:.1f} MiB)...")
    link.call(f"replace {what} {bootcfg.sha(data)}", data)


def prepare(link, loader: Path | None, cache: Path = CACHE):
    """Brings the drive up to date for a test run."""
    script = (HERE / "link.sh").read_bytes()
    if link.text("sh sha256sum /etc/link.sh").split()[0] != bootcfg.sha(script):
        # An older live system. Its replacement serves this session at once.
        link.call(f"upload link.sh {bootcfg.sha(script)}", script)
        link.call("sh cp /mnt/drive/SWIFTOS/FILES/link.sh /etc/link.new && mv /etc/link.new /etc/link.sh"
                  " && rm /mnt/drive/SWIFTOS/FILES/link.sh")
    have = fields(link.text("files"))
    if have.get("live", "none") == "none" or have.get("initrd", "none") == "none":
        raise LoopError("this drive has no live system")

    if loader and loader.exists():
        image = loader.read_bytes()
        if have.get("loader") != bootcfg.sha(image) or have.get("second", have.get("loader")) != bootcfg.sha(image):
            if have.get("loader") != have.get("recorded"):
                raise LoopError("the drive's boot loader was not installed by SwiftOS; "
                                "pass --keep-loader to use it anyway")
            replace(link, "loader", image)

    scripts = bootcfg.sha(overlay())
    stamp = (have.get("stamp", "").split(":") + [""] * 4)[:4]
    want = [have["live"], have["return"], have["initrd"], scripts]
    if stamp == want:
        return
    if stamp[:2] != want[:2]:
        image = plain_kernel(link, have["live"], cache)
        if image is not None and have["return"] != bootcfg.sha(image):
            replace(link, "return", image)
            want[1] = bootcfg.sha(image)
    if stamp[2:] != want[2:]:
        initrd = link.call("get LIVE/INITRD.IMG")
        fresh = with_overlay(initrd)
        if fresh != initrd:
            replace(link, "initrd", fresh)
            want[2] = bootcfg.sha(fresh)
    link.call("replace stamp " + ":".join(want))


# ----------------------------------------------------------------- results

def png(pgm: bytes) -> bytes | None:
    """Converts the kernel's grayscale or color snapshot to PNG."""
    m = re.match(rb"P([56])\n(\d+) (\d+)\n255\n", pgm)
    if not m:
        return None
    w, h = int(m.group(2)), int(m.group(3))
    color = m.group(1) == b"6"
    row = w * (3 if color else 1)
    px = pgm[m.end():m.end() + row * h]
    if not w or not h or len(px) != row * h:
        return None
    rows = b"".join(b"\0" + px[y * row:(y + 1) * row] for y in range(h))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2 if color else 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def options(a, token):
    args = (a.args or "").strip()
    clock = f"epoch={int(time.time())}" if selects(args, "fs") and "epoch=" not in args else ""
    wait = "stay=600" if getattr(a, "cmd", None) and not stay(args) and "stay=forever" not in args else ""
    return " ".join(filter(None, [f"id={token}", f"hold={a.hold}", "fault" if a.fault else "", args, clock, wait]))


def selects(args: str, name: str) -> bool:
    """Whether `start=` selects this driver."""
    m = re.search(r"(?:^|\s)start=(\S+)", args or "")
    return bool(m) and bool({name, "all"} & set(m[1].split(",")))


def stay(args: str) -> int:
    """Seconds the kernel was asked to keep its drivers running."""
    m = re.search(r"(?:^|\s)stay=(\d+)(?:\s|$)", args or "")
    return int(m[1]) if m else 0


def hang_test(args: str):
    m = re.search(r"(?:^|\s)hang=(bark|bite)(?:\s|$)", args or "")
    return m.group(1) if m else None


def verdict(log: str, token: str, fault=False, hang=None, finished=True, traced=False):
    """Returns None for a good run, or what went wrong."""
    lines = log.splitlines()
    if not lines:
        return "the kernel left no log"
    if any(l.startswith("SWIFTOS:PANIC") for l in lines):
        return "the kernel panicked"
    if f"SWIFTOS:ID={token}" not in lines:
        return "the log belongs to another run"
    faulted = any(l.startswith("SWIFTOS:FAULT ") for l in lines)
    if hang == "bark":
        barked = any(l.startswith("SWIFTOS:FAULT watchdog ") for l in lines)
        return None if barked else "the watchdog did not report the requested hang"
    if hang == "bite":
        return "the watchdog did not reset the machine"
    if fault:
        return None if faulted else "the kernel did not report the requested fault"
    if faulted:
        return "the kernel faulted"
    if not finished:
        if traced and not any(l.startswith("SWIFTOS:SERVING") for l in lines):
            return "the kernel console stopped before every driver had started"
        return None
    return None if "SWIFTOS:BRINGUP_OK" in lines else "the kernel did not finish"


def saved_result(link, status, token):
    """The log and screen that an unreachable session left on the drive."""
    folders = [f for f in re.findall(r"^capture (LINK\d+)$", status, re.M)][-3:]
    for f in reversed(folders):
        if "swiftos-kernel.log" not in link.text(f"ls {f}"):
            continue
        log = link.text(f"get {f}/swiftos-kernel.log")
        if f"SWIFTOS:ID={token}" in log.splitlines():
            return log, png(gzip.decompress(link.call(f"get {f}/swiftos-screen.pgm.gz")))
    return None


def kept_log(link, token, errors):
    """The log an installed kernel saved in /data."""
    for name in ("boot.log", "boot.old"):
        try:
            log = link.text(f"data get {name}")
        except errors:
            continue
        if f"SWIFTOS:ID={token}" in log.splitlines():
            return log
    return ""


def needs_reset(log: str) -> bool:
    """Whether drivers left hardware in a state only a restart clears."""
    return any(l.startswith("SWIFTOS:RESET_NEEDED") for l in log.splitlines())


class FileRefused(LoopError):
    """The kernel refused a file command."""


FILE_COMMANDS = {"ls", "stat", "cat", "read", "sum", "df", "mkdir", "rm", "mv", "truncate", "sync", "cd", "pwd"}
HOST_COMMANDS = {"upload", "download", "store"}
CONSOLE_HELP = ("commands: log, status, net, ping ADDR, dns NAME, gpu [test|demo], done, reset, off\n"
                "system: info, disk, battery, date [TIME], link, screen [gpu] FILE.png, type TEXT\n"
                "files: ls, stat, cat, sum, df, mkdir, rm, mv, truncate, sync, cd, pwd,\n"
                "       upload LOCAL REMOTE, download REMOTE LOCAL, store REMOTE TEXT\n")


def quoted(path: str) -> str:
    if not path or any(c in path for c in '"\r\n'):
        raise FileRefused(f"unusable path {path!r}")
    return f'"{path}"' if " " in path or "\t" in path else path


class Console:
    """The serial console a running kernel offers over its own USB driver."""
    chunk = 256 << 10
    patience = 70.0

    def __init__(self, stream, timeout=5.0):
        self.stream, self.timeout = stream, timeout
        self.seen = b""

    def exchange(self, command, data=b"", timeout=None) -> bytes:
        if "\n" in command or "\r" in command:
            raise FileRefused("a command is one line")
        timeout = timeout or self.timeout
        head = f"+{len(data)} {command}" if data else command
        self.stream.send(head.encode() + b"\n" + data)
        end = time.monotonic() + timeout
        while True:
            line = self.stream.line(max(end - time.monotonic(), 0.01))
            m = re.search(rb"SWK1 (\d{1,8})\r?$", line)
            if m:
                return self.stream.exact(int(m.group(1)), timeout)
            self.seen += line + b"\n"

    def ask(self, command) -> str:
        return self.exchange(command).decode("utf-8", "replace")

    def close(self):
        self.stream.close()

    # Files on the kernel.

    def fs(self, command, data=b"") -> bytes:
        reply = self.exchange(f"fsx {command}", data, self.patience)
        head, _, body = reply.partition(b"\n")
        if head.startswith(b"error"):
            raise FileRefused(f"{command}: {head.decode('utf-8', 'replace').split(' ', 1)[-1]}")
        m = re.fullmatch(rb"ok (\d+)", head)
        if not m or int(m[1]) != len(body):
            raise FileRefused(f"{command}: unexpected reply {reply[:80]!r}")
        return body

    def write(self, path, data: bytes):
        path = quoted(path)
        first = data[:self.chunk]
        self.fs(f"put {path} {len(first)} {zlib.crc32(first):08x}", first)
        for o in range(self.chunk, len(data), self.chunk):
            part = data[o:o + self.chunk]
            self.fs(f"write {path} {o} {len(part)} {zlib.crc32(part):08x}", part)

    def read(self, path) -> bytes:
        path = quoted(path)
        stat = dict(kv.split("=", 1) for kv in self.fs(f"stat {path}").decode().split() if "=" in kv)
        if stat.get("kind") != "file":
            raise FileRefused(f"{path} is not a file")
        size, parts = int(stat["size"]), []
        for o in range(0, size, self.chunk):
            parts.append(self.fs(f"read {path} {o} {min(self.chunk, size - o)}"))
        return b"".join(parts)

    def verify(self, path, data: bytes):
        digest = self.fs(f"sum {quoted(path)}").decode().split()
        if digest != [hashlib.sha256(data).hexdigest(), str(len(data))]:
            raise FileRefused(f"{path}: the copy does not match")

    def listing(self, path=".") -> bytes:
        out, at = b"", ""
        while True:
            page = self.fs(f"ls {quoted(path)}{at}")
            m = re.search(rb"(?:^|\n)more (\d+)\n$", page)
            if not m:
                return out + page
            out += page[:m.start() + (page[m.start()] == 10)]
            at = " " + m[1].decode()

    def run(self, line: str) -> bytes:
        """Runs one console command, including file transfers."""
        line = line.strip()
        word, _, rest = line.partition(" ")
        rest = rest.strip()
        if word == "help" or (word == "fs" and rest in ("", "help")):
            return CONSOLE_HELP.encode()
        if word == "fs":
            return self.run(rest)
        if word == "screen":
            source = "screen"
            if rest == "gpu" or rest.startswith("gpu "):
                source, rest = "screen gpu", rest[3:].strip()
            shot = self.exchange(source, timeout=self.patience)
            image = png(shot)
            if not image:
                return shot
            try:
                Path(rest or "screen.png").write_bytes(image)
            except OSError as e:
                raise FileRefused(str(e)) from None
            return f"saved {rest or 'screen.png'}\n".encode()
        if word not in FILE_COMMANDS | HOST_COMMANDS:
            return self.exchange(line, timeout=self.patience)
        if word == "store":
            path, _, text = rest.partition(" ")
            self.write(path, text.encode() + b"\n")
            return b"ok\n"
        try:
            args = shlex.split(rest)
        except ValueError as e:
            raise FileRefused(str(e)) from None
        if word in ("upload", "download"):
            if len(args) != 2:
                raise FileRefused(f"usage: {word} FROM TO")
            try:
                if word == "upload":
                    data = Path(args[0]).read_bytes()
                    self.write(args[1], data)
                    self.verify(args[1], data)
                else:
                    data = self.read(args[0])
                    self.verify(args[0], data)
                    Path(args[1]).write_bytes(data)
            except OSError as e:
                raise FileRefused(str(e)) from None
            return f"{len(data)} bytes, sha256 {hashlib.sha256(data).hexdigest()}\n".encode()
        if word == "ls" and len(args) <= 1:
            return self.listing(*args)
        if word == "cat" and len(args) == 1:
            return self.read(args[0])
        return self.fs(" ".join([word, *map(quoted, args)]))


class Commands:
    """Commands to run while the kernel serves its console."""

    def __init__(self, lines):
        self.lines, self.text, self.failed, self.ran = list(lines), "", 0, False

    def __call__(self, console):
        self.ran = True
        for line in self.lines:
            try:
                out = console.run(line).decode("utf-8", "replace")
                if out.startswith(("error", "commands:")):
                    self.failed += 1
            except FileRefused as e:
                out = f"error: {e}\n"
                self.failed += 1
            entry = f"$ {line}\n{out}" + ("" if not out or out.endswith("\n") else "\n")
            self.text += entry
            note(entry.rstrip("\n"))

    def problem(self):
        if self.lines and not self.ran:
            return "the kernel console never answered, so no --cmd ran"
        return f"{self.failed} of {len(self.lines)} console commands failed" if self.failed else None


def collect_direct(console, token, errors, commands=None):
    """Reads the log from the kernel itself and lets it finish."""
    try:
        console.ask("hello")
        log = console.ask("log")
        if f"SWIFTOS:ID={token}" not in log.splitlines():
            return None
        if commands:
            commands(console)
            log = console.ask("log")
        try:
            console.ask("done")
        except errors:
            pass
        return log
    except errors as e:
        note(f"the kernel console did not answer: {e}")
        return None
    finally:
        console.close()


def trace(args: str) -> bool:
    """Whether the kernel was asked to send its log while drivers start."""
    return bool(re.search(r"(?:^|\s)start=(?:\S*,)?trace(?:,|\s|$)", args or ""))


def follow_direct(console, token, errors, limit, idle=90.0, echo=False, commands=None):
    """Collects the log as the kernel writes it, until every driver has
    started or the machine goes away."""
    end = time.monotonic() + limit
    text = b""
    try:
        console.stream.send(b"follow\n")
        while not re.search(rb"SWIFTOS:SERVING[^\n]*\n", text) and time.monotonic() < end:
            chunk = console.stream.recv(idle)
            text += chunk
            if echo:
                sys.stderr.write(chunk.decode("utf-8", "replace"))
                sys.stderr.flush()
        if b"SWIFTOS:SERVING" in text:
            if commands and f"SWIFTOS:ID={token}".encode() in text.splitlines():
                console.stream.buffer = text.partition(b"\n", text.index(b"SWIFTOS:SERVING"))[2]
                commands(console)
                text += console.seen
            console.stream.send(b"done\n")
            tail = b""
            while b"SWIFTOS:FOLLOWED" not in tail:
                tail += console.stream.recv(3.0)
    except errors as e:
        note(f"the kernel console stopped: {e}")
    finally:
        console.close()
    log = text.decode("utf-8", "replace")
    return log if f"SWIFTOS:ID={token}" in log.splitlines() else None


def await_return(reopen, before, limit, errors, pause=3.0, between=None):
    """Connects to the session that follows the one identified by `before`."""
    end = time.monotonic() + limit

    def rest():
        # The console of a short run is there for only a few seconds.
        if not between:
            time.sleep(pause)
            return
        steps = max(1, round(pause / 0.5))
        for _ in range(steps):
            between()
            time.sleep(pause / steps)
        between()

    rest()
    while True:
        try:
            link = reopen()
            try:
                text = link.text("status")
                status = {**fields(text), "": text}
            except BaseException:
                link.close()
                raise
            if status.get("boot_id") != before:
                return link, status
            link.close()
        except errors:
            pass
        if time.monotonic() >= end:
            raise LoopError(f"the machine did not come back within {limit:.0f} s. The kernel may be hung; "
                            "hold the power button to restart it.")
        rest()


def run(a, connect, reopen, errors, lost, console=None, appeared=None):
    """`connect` and `reopen` return links. `errors` are transient failures
    while waiting, and `lost` is raised when a connection breaks.
    `appeared` tells whether the kernel's console is there."""
    if a.hold < 0:
        raise LoopError("--hold cannot be negative")
    if not a.no_build:
        build(*([] if a.keep_loader else [".build/uefi/probe.efi"]), *([] if a.image else ["kernel-image"]))
    path = Path(a.image) if a.image else IMAGE
    if not path.exists():
        raise LoopError(f"{path} does not exist; run `make kernel-image`")
    commands = Commands(getattr(a, "cmd", None) or [])
    if commands.lines and not selects(a.args, "link"):
        raise LoopError("--cmd needs the kernel console; add start=link to --args")
    token = secrets.token_hex(6)
    hang = hang_test(a.args)
    settings = {"args": options(a, token), "return": "link"}
    if a.load:
        try:
            settings["load"] = hex(int(a.load, 0))
        except ValueError:
            raise LoopError("--load needs a number") from None
    payload = bootcfg.Payload(path.read_bytes(), f"SwiftOS test {token}",
                              Path(a.initrd).read_bytes() if a.initrd else None,
                              Path(a.dtb).read_bytes() if a.dtb else None, settings)
    if payload.kind != "swiftos":
        raise LoopError(f"{path} is not a packaged SwiftOS kernel; build one with `make kernel-image`")

    link = connect()
    try:
        if link.stage != "linux":
            raise LoopError("test needs the USB link served by the live system")
        prepare(link, None if a.keep_loader else LOADER)
        status = fields(link.text("status"))
        before = status.get("boot_id")
        if "installed" in status and "epoch=" not in settings["args"]:
            payload.settings["args"] += f" epoch={int(time.time())}"
        link.stage_payload(payload)
        started = time.monotonic()
        try:
            launch = getattr(link, "launch", None)
            reply = launch(appeared) if launch and appeared else link.text("run")
            note(reply.strip())
        except lost as e:
            note(f"{e}; waiting for the machine anyway")
    finally:
        link.close()

    note("waiting for the machine to come back...")
    direct = []

    def watch():
        if console and not direct and (c := console()):
            extra = {"commands": commands} if commands.lines else {}
            log = (follow_direct(c, token, errors, a.limit, echo=True, **extra) if trace(a.args)
                   else collect_direct(c, token, errors, **extra))
            if log is not None:
                direct.append(log)
                note(f"read {len(log)} bytes of log from the kernel's own USB console")

    out = Path(a.out) if a.out else ROOT / ".build" / "runs" / f"{datetime.now():%Y%m%d-%H%M%S}-{token}"
    try:
        link, status = await_return(reopen, before, a.limit + a.hold + stay(a.args), errors, between=watch)
    except LoopError as e:
        if not direct:
            raise
        out.mkdir(parents=True, exist_ok=True)
        (out / "console.log").write_text(direct[0])
        if commands.ran:
            (out / "commands.log").write_text(commands.text)
        raise LoopError(f"{e} The kernel console's log is in {out / 'console.log'}") from None
    restart = partial = False
    try:
        took = time.monotonic() - started
        if status.get("returned") == "yes":
            log = link.text("result log")
            screen = png(gzip.decompress(link.call("result screen")))
            if needs_reset(log):
                restart = True
                try:
                    link.text("boot link")
                except lost:
                    pass
        elif saved := saved_result(link, status.get("", ""), token):
            log, screen = saved
            note("the link did not come up after the run; using the copy saved on the drive")
        elif direct:
            log, screen, partial = direct[0], None, True
        elif "installed" in status and (kept := kept_log(link, token, errors)):
            log, screen, partial = kept, None, True
        elif hang == "bite":
            note(f"the machine restarted after {took:.0f} s without a log, as a watchdog reset should")
            return
        else:
            if status.get("failed", "none") != "none" and status.get("trial", "none") == "none":
                raise LoopError(f"the machine restarted after {took:.0f} s without a log. The loader refused "
                                "the kernel, the kernel reset early, the watchdog reset the machine, "
                                "or the live system failed to start.")
            raise LoopError(f"the machine came back after {took:.0f} s without a log")
    finally:
        link.close()

    out.mkdir(parents=True, exist_ok=True)
    (out / "kernel.log").write_text(log)
    if direct:
        (out / "console.log").write_text(direct[0])
    if commands.ran:
        (out / "commands.log").write_text(commands.text)
    if screen:
        (out / "screen.png").write_bytes(screen)
    sys.stdout.write(log if log.endswith("\n") or not log else log + "\n")
    sys.stdout.flush()
    note(f"back after {took:.0f} s; saved in {out}")
    if restart:
        note("drivers changed hardware state; restarting the machine through firmware...")
        await_return(reopen, status.get("boot_id"), a.limit, errors)[0].close()
    problem = verdict(log, token, a.fault, hang, finished=not partial, traced=trace(a.args)) or commands.problem()
    if problem:
        raise LoopError(problem)

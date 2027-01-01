"""One round of kernel testing on a machine attached over the USB link:
prepare the drive, start the kernel, wait for the link, collect the output."""
from __future__ import annotations

from datetime import datetime
import gzip
from pathlib import Path
import re
import secrets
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
        if have.get("loader") != bootcfg.sha(image):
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
    """Converts the kernel's grayscale snapshot to PNG."""
    m = re.match(rb"P5\n(\d+) (\d+)\n255\n", pgm)
    if not m:
        return None
    w, h = int(m.group(1)), int(m.group(2))
    px = pgm[m.end():m.end() + w * h]
    if not w or not h or len(px) != w * h:
        return None
    rows = b"".join(b"\0" + px[y * w:(y + 1) * w] for y in range(h))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def options(a, token):
    return " ".join(filter(None, [f"id={token}", f"hold={a.hold}", "fault" if a.fault else "", a.args.strip()]))


def hang_test(args: str):
    m = re.search(r"(?:^|\s)hang=(bark|bite)(?:\s|$)", args or "")
    return m.group(1) if m else None


def verdict(log: str, token: str, fault=False, hang=None):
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


def await_return(reopen, before, limit, errors, pause=3.0):
    """Connects to the session that follows the one identified by `before`."""
    end = time.monotonic() + limit
    time.sleep(pause)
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
        time.sleep(pause)


def run(a, connect, reopen, errors, lost):
    """`connect` and `reopen` return links. `errors` are transient failures
    while waiting, and `lost` is raised when a connection breaks."""
    if a.hold < 0:
        raise LoopError("--hold cannot be negative")
    if not a.no_build:
        build(*([] if a.keep_loader else [".build/uefi/probe.efi"]), *([] if a.image else ["kernel-image"]))
    path = Path(a.image) if a.image else IMAGE
    if not path.exists():
        raise LoopError(f"{path} does not exist; run `make kernel-image`")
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
        before = fields(link.text("status")).get("boot_id")
        link.stage_payload(payload)
        started = time.monotonic()
        try:
            note(link.text("run").strip())
        except lost as e:
            note(f"{e}; waiting for the machine anyway")
    finally:
        link.close()

    note("waiting for the machine to come back...")
    link, status = await_return(reopen, before, a.limit + a.hold, errors)
    try:
        took = time.monotonic() - started
        if status.get("returned") == "yes":
            log = link.text("result log")
            screen = png(gzip.decompress(link.call("result screen")))
        elif saved := saved_result(link, status.get("", ""), token):
            log, screen = saved
            note("the link did not come up after the run; using the copy saved on the drive")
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

    out = Path(a.out) if a.out else ROOT / ".build" / "runs" / f"{datetime.now():%Y%m%d-%H%M%S}-{token}"
    out.mkdir(parents=True, exist_ok=True)
    (out / "kernel.log").write_text(log)
    if screen:
        (out / "screen.png").write_bytes(screen)
    sys.stdout.write(log if log.endswith("\n") or not log else log + "\n")
    sys.stdout.flush()
    note(f"back after {took:.0f} s; saved in {out}")
    problem = verdict(log, token, a.fault, hang)
    if problem:
        raise LoopError(problem)

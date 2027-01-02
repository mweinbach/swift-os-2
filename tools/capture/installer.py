"""Install SwiftOS on a machine's internal NVMe disk over the USB link, and
look after that installation afterwards."""
from __future__ import annotations

import argparse
import contextlib
from dataclasses import dataclass, field
from datetime import datetime
import gzip
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import secrets
import struct
import sys
import tarfile
import time
import uuid
import zlib

import bootcfg
import kloop
from kloop import LoopError, fields, note
import make_volume

SECTOR = 512
MIB = 2048  # sectors
ESP = uuid.UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
DATA = uuid.UUID("6be30fe9-55da-4531-a429-82274fa59ba7")
CONTROL = uuid.UUID("6e2edb02-323a-48e0-a89c-549ec03de0bb")
RESERVE = uuid.UUID("0fdade21-1f75-45b1-9b85-5349b6e75472")
KINDS = {
    ESP: "EFI system", DATA: "SwiftOS data", CONTROL: "SwiftOS control", RESERVE: "SwiftOS reserve",
    uuid.UUID("e3c9e316-0b5c-4db8-817d-f92df00215ae"): "Microsoft reserved",
    uuid.UUID("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"): "Windows data",
    uuid.UUID("de94bba4-06d1-4d40-a16a-bfd50179d6ac"): "Windows recovery",
    uuid.UUID("0fc63daf-8483-4772-8e79-3d69d8477de4"): "Linux",
    uuid.UUID("b921b045-1df0-41c3-af44-4c6f280d3fae"): "Linux root",
}
LOADERS = ("EFI/BOOT/BOOTAA64.EFI", "EFI/Microsoft/Boot/bootmgfw.efi")
DEFAULT_ARGS = "start=link,input,ec,wifi stay=forever"
CONTROL_SECTORS = 4 * MIB
MIN_ESP = 200 * MIB
BACKUP_LIMIT = 4 << 30
CHUNK = 128 * MIB


def human(n):
    return f"{n / 2**30:.1f} GiB" if n >= 2**30 else f"{n / 2**20:.0f} MiB"


# --------------------------------------------------------------------- GPT

@dataclass
class Part:
    kind: uuid.UUID
    guid: uuid.UUID
    start: int
    count: int
    name: str = ""
    flags: int = 0

    @property
    def size(self):
        return self.count * SECTOR

    def pack(self):
        return struct.pack("<16s16sQQQ72s", self.kind.bytes_le, self.guid.bytes_le, self.start,
                           self.start + self.count - 1, self.flags, self.name[:36].encode("utf-16-le"))


@dataclass
class Table:
    sectors: int
    guid: uuid.UUID
    first: int
    last: int
    parts: list = field(default_factory=list)
    mbr: bytes = b""


def protective(mbr: bytes) -> bool:
    kinds = [mbr[446 + i * 16 + 4] for i in range(4)]
    return mbr[510:512] == b"\x55\xaa" and kinds.count(0xEE) == 1 and all(k in (0, 0xEE) for k in kinds)


def header(raw: bytes, here: int, other: int):
    if raw[:8] != b"EFI PART":
        raise LoopError("the disk has no GPT")
    rev, length, crc = struct.unpack_from("<III", raw, 8)
    if rev != 0x10000 or not 92 <= length <= SECTOR or zlib.crc32(raw[:16] + bytes(4) + raw[20:length]) != crc:
        raise LoopError("the GPT header is damaged")
    at, alt, first, last, guid, table, count, size, tcrc = struct.unpack_from("<QQQQ16sQIII", raw, 24)
    if (at, alt) != (here, other):
        raise LoopError("the GPT header points to the wrong place")
    if (count, size) != (128, 128):
        raise LoopError("only the standard GPT layout of 128 entries is supported")
    return first, last, uuid.UUID(bytes_le=guid), table, tcrc


def parse_table(head: bytes, tail: bytes, sectors: int) -> Table:
    """Reads the first 34 and last 33 sectors of a disk."""
    if len(head) != 34 * SECTOR or len(tail) != 33 * SECTOR:
        raise LoopError("short read of the partition table")
    if not protective(head[:SECTOR]):
        raise LoopError("the disk has no protective MBR, or uses a hybrid one")
    a = header(head[SECTOR:2 * SECTOR], 1, sectors - 1)
    b = header(tail[32 * SECTOR:], sectors - 1, 1)
    if a[:3] != b[:3] or a[4] != b[4]:
        raise LoopError("the two copies of the GPT disagree")
    first, last, guid, where, crc = a
    if where != 2 or b[3] != sectors - 33 or first < 34 or last > sectors - 34 or first > last:
        raise LoopError("the GPT uses an unusual layout")
    entries = head[2 * SECTOR:]
    if entries != tail[:32 * SECTOR] or zlib.crc32(entries) != crc:
        raise LoopError("the GPT entries are damaged")
    parts = []
    for i in range(128):
        kind, pg, lo, hi, flags, name = struct.unpack_from("<16s16sQQQ72s", entries, i * 128)
        if kind == bytes(16):
            continue
        if not first <= lo <= hi <= last:
            raise LoopError("a partition lies outside the usable area")
        parts.append(Part(uuid.UUID(bytes_le=kind), uuid.UUID(bytes_le=pg), lo, hi - lo + 1,
                          name.decode("utf-16-le", "replace").split("\0")[0], flags))
    ordered = sorted(parts, key=lambda p: p.start)
    if any(x.start + x.count > y.start for x, y in zip(ordered, ordered[1:])):
        raise LoopError("partitions overlap")
    return Table(sectors, guid, first, last, parts, head[:SECTOR])


def build_table(t: Table):
    """Returns the first 34 and last 33 sectors."""
    entries = b"".join(p.pack() for p in t.parts).ljust(128 * 128, b"\0")
    mbr = t.mbr
    if not mbr or not protective(mbr):
        mbr = bytearray(SECTOR)
        mbr[446:462] = struct.pack("<B3sB3sII", 0, b"\x00\x02\x00", 0xEE, b"\xff\xff\xff", 1,
                                   min(t.sectors - 1, 0xFFFFFFFF))
        mbr[510:512] = b"\x55\xaa"

    def head(here, other, where):
        def pack(crc):
            return struct.pack("<8sIIIIQQQQ16sQIII", b"EFI PART", 0x10000, 92, crc, 0, here, other,
                               t.first, t.last, t.guid.bytes_le, where, 128, 128, zlib.crc32(entries))
        return pack(zlib.crc32(pack(0))).ljust(SECTOR, b"\0")
    end = t.sectors - 1
    return bytes(mbr) + head(1, end, 2) + entries, entries + head(end, 1, end - 32)


def blank_table(sectors):
    return Table(sectors, uuid.uuid4(), 34, sectors - 34)


def plan_layout(old: Table, data_bytes: int, new=uuid.uuid4) -> Table:
    """Keeps the EFI system partition where firmware expects it and lays
    out control, data, and reserve behind it."""
    up = lambda n: -(-n // MIB) * MIB  # noqa: E731
    systems = [p for p in old.parts if p.kind == ESP]
    if len(systems) > 1:
        raise LoopError("the disk has more than one EFI system partition")
    if systems:
        esp = systems[0]
        if esp.count < MIN_ESP:
            raise LoopError(f"the EFI system partition holds only {human(esp.size)}; {human(MIN_ESP * SECTOR)} is needed")
        if esp.flags & 1:
            raise LoopError("the EFI system partition is marked as required by the platform")
    else:
        esp = Part(ESP, new(), up(old.first), 512 * MIB, "EFI system partition")
    for p in old.parts:
        if p is not esp and p.flags & 1 and p.kind not in KINDS:
            raise LoopError(f"partition '{p.name}' is marked as required by the platform; not erasing it")
    at = up(esp.start + esp.count)
    control = Part(CONTROL, new(), at, CONTROL_SECTORS, "SwiftOS control")
    at += CONTROL_SECTORS
    room = (old.last + 1 - at) // MIB * MIB
    want = min(data_bytes // SECTOR, room) // MIB * MIB
    if want < 64 * MIB:
        raise LoopError("not enough room for a data partition")
    parts = [esp, control, Part(DATA, new(), at, want, "SwiftOS data")]
    if room - want >= 64 * MIB:
        parts.append(Part(RESERVE, new(), at + want, room - want, "SwiftOS reserve"))
    return Table(old.sectors, old.guid, old.first, old.last, parts, old.mbr)


# ---------------------------------------------------------- control record

def encode_record(r: dict) -> bytes:
    body = (f"SWCTRL1\nseq {r['seq']}\nroot {r['root']}\nboot {r['boot']}\nstate {r['state']}\n"
            f"epoch {r['epoch']}\nrtc {r['rtc']}\n").encode()
    return (body + f"crc {zlib.crc32(body):08x}\n".encode()).ljust(4096, b"\0")


def decode_record(raw: bytes):
    m = re.match(rb"(SWCTRL1\n(?:[a-z]+ [^\n\0]*\n)*?)crc ([0-9a-fA-F]{8})\n", raw[:512])
    if not m or zlib.crc32(m[1]) != int(m[2], 16):
        return None
    f = bootcfg.parse(m[1].decode("ascii", "replace"))
    try:
        r = {k: int(f.get(k, 0)) for k in ("seq", "boot", "epoch", "rtc")}
    except ValueError:
        return None
    if "root" not in f or f.get("state") not in ("new", "up", "link", "failed"):
        return None
    return {**r, "root": f["root"].lower(), "state": f["state"]}


def newest(area: bytes, root: str):
    found = [r for r in (decode_record(area[:4096]), decode_record(area[4096:8192])) if r and r["root"] == root]
    return max(found, key=lambda r: r["seq"]) if found else None


def guard_file(boot=0, last="none") -> bytes:
    text = f"boot {boot}\narmed 0\nslot none\ntest 0\nlast {last}\n"
    return (text + " " * (127 - len(text)) + "\n").encode()


def state_file(**s) -> bytes:
    text = "".join(f"{k} {s.get(k, 'none')}\n" for k in ("active", "once", "trial", "failed"))
    return (text + " " * (127 - len(text)) + "\n").encode()


def menu_file(root, control, timeout=3) -> bytes:
    return f"default payload\ntimeout {timeout}\ninstalled\nroot {root}\ncontrol {control}\n".encode()


# ------------------------------------------------------------------ bundle

def archive(files: dict) -> bytes:
    out = io.BytesIO()
    now = int(time.time())
    with tarfile.open(fileobj=out, mode="w", format=tarfile.GNU_FORMAT) as t:
        for name, data in sorted(files.items()):
            info = tarfile.TarInfo(name)
            info.size, info.mtime, info.mode = len(data), now, 0o644
            t.addfile(info, io.BytesIO(data))
    return out.getvalue()


def sums(files: dict) -> bytes:
    return "".join(f"{bootcfg.sha(d)}  {n}\n" for n, d in sorted(files.items())).encode()


def tree_files(folder: Path, prefix="") -> dict:
    if not folder.is_dir():
        raise LoopError(f"{folder} is not a directory")
    out = {}
    for p in sorted(folder.rglob("*")):
        if p.is_file() and not p.is_symlink() and p.name != ".DS_Store":
            rel = p.relative_to(folder)
            for part in rel.parts:
                make_volume.check_name(part, p)
            out[prefix + rel.as_posix()] = p.read_bytes()
    return out


def live_config(text: str, token: str):
    """The live system's settings under a new identity, and its trees."""
    if not re.search(r"swiftos\.id=\w+", text):
        raise LoopError("the drive's live system has no identity")
    text = re.sub(r"swiftos\.id=\w+", f"swiftos.id={token}", text)
    trees = sorted(set(re.findall(r"^(?:force|match) ([A-Za-z0-9_.-]+)", text, re.M)))
    return text.encode(), trees


def usable_fat(boot: bytes, part: Part) -> bool:
    """Whether an existing system partition holds a sound FAT32 volume."""
    if len(boot) < 512 or boot[510:512] != b"\x55\xaa" or boot[82:90] != b"FAT32   ":
        return False
    bps, spc, reserved, fats, roots, small = struct.unpack_from("<HBHBHH", boot, 11)
    total, fat = struct.unpack_from("<II", boot, 32)
    if bps != 512 or not spc or spc & (spc - 1) or fats != 2 or roots or small or not fat or total > part.count:
        return False
    clusters = (total - reserved - 2 * fat) // spc
    return clusters >= 65525 and (clusters + 2) * 4 <= fat * 512 and not boot[65] & 1


def system_files(t: Table, loader: bytes, payload, config: bytes, timeout=3) -> dict:
    _, control, data = t.parts[:3]
    files = {name: loader for name in LOADERS}
    files.update({
        "SWIFTOS/CAPTURE.ID": f"swiftos-capture {bootcfg.sha(loader)}\n".encode(),
        "SWIFTOS/BOOT/MENU.CFG": menu_file(data.guid, control.guid, timeout),
        # The first start is a trial; `confirm` keeps it.
        "SWIFTOS/BOOT/STATE.CFG": state_file(),
        "SWIFTOS/BOOT/GUARD.CFG": guard_file(),
        "SWIFTOS/BOOT/A/SLOT.CFG": payload.slot_config(),
        "SWIFTOS/LIVE/BOOT.CFG": config,
    })
    for k, v in payload.files.items():
        files[f"SWIFTOS/BOOT/A/{bootcfg.FILES[k]}"] = v
    return files


def bundle(t: Table, files: dict, seed: dict, rtc=0, carry=True, trees=(), reformat=False, now=None) -> bytes:
    now = int(now or time.time())
    esp, control, data = t.parts[:3]
    head, tail = build_table(t)
    assert parse_table(head, tail, t.sectors).parts == t.parts
    record = encode_record({"seq": 1, "root": data.guid, "boot": 0, "state": "new", "epoch": now, "rtc": rtc})
    plan = f"sectors {t.sectors}\nepoch {now}\ncarry {int(carry)}\n"
    plan += "".join(f"{k} {p.guid} {p.start} {p.count}\n" for k, p in (("system", esp), ("control", control), ("root", data)))
    if trees:
        plan += f"trees {' '.join(trees)}\n"
    fmt = lambda p, label: gzip.compress(  # noqa: E731
        make_volume.empty_head(p.size, label, secrets.randbits(32), p.start, now), 6)
    out = {"plan": plan.encode(), "head": head, "tail": tail, "control": bytes(4096) + record,
           "format.gz": fmt(data, "SWIFTDATA"), "esp.tar": archive(files), "esp.sums": sums(files),
           "data.tar": archive(seed)}
    if reformat:
        out["esp-format.gz"] = fmt(esp, "SYSTEM")
    out["SUMS"] = sums(out)
    return archive(out)


# -------------------------------------------------------------------- disk

def listing(link):
    disks, extra = {}, {}
    for line in link.text("disk list").splitlines():
        w = line.split()
        if not w:
            continue
        kv = dict(x.split("=", 1) for x in w[2:] if "=" in x)
        if w[0] == "disk":
            disks[w[1]] = {**kv, "name": w[1], "sectors": int(kv["sectors"]), "block": int(kv["block"]), "parts": []}
        elif w[0] == "part":
            list(disks.values())[-1]["parts"].append(w[1])
        else:
            extra[w[0]] = w[1:]
    return disks, extra


def read(link, disk, start, count) -> bytes:
    out = []
    while count:
        n = min(count, CHUNK)
        piece = gzip.decompress(link.call(f"disk read {disk} {start} {n}"))
        if len(piece) != n * SECTOR:
            raise LoopError("short read from the disk")
        out.append(piece)
        start, count = start + n, count - n
    return b"".join(out)


def content(boot: bytes) -> str:
    if boot[3:11] == b"-FVE-FS-":
        return "BitLocker"
    if boot[:4] == b"LUKS":
        return "LUKS"
    if boot[3:7] == b"NTFS":
        return "NTFS"
    if boot[82:87] == b"FAT32":
        return "FAT32"
    return ""


def interrupted(head: bytes, tail: bytes, sectors: int):
    """The table an interrupted installation left in the backup copy, which
    is written first. None for any other damage."""
    try:
        first, last, guid, where, crc = header(tail[32 * SECTOR:], sectors - 1, 1)
        entries = tail[:32 * SECTOR]
        if where != sectors - 33 or zlib.crc32(entries) != crc:
            return None
        t = Table(sectors, guid, first, last, mbr=head[:SECTOR])
        for i in range(128):
            kind, pg, lo, hi, flags, name = struct.unpack_from("<16s16sQQQ72s", entries, i * 128)
            if kind != bytes(16):
                t.parts.append(Part(uuid.UUID(bytes_le=kind), uuid.UUID(bytes_le=pg), lo, hi - lo + 1,
                                    name.decode("utf-16-le", "replace").split("\0")[0], flags))
        if not any(p.kind == CONTROL for p in t.parts):
            return None
        return parse_table(*build_table(t), sectors)
    except (LoopError, struct.error):
        return None


def inspect(link, d, repair=False):
    n = d["sectors"]
    head, tail = read(link, d["name"], 0, 34), read(link, d["name"], n - 33, 33)
    digest = hashlib.sha256(head + tail).hexdigest()
    if not any(head) and not any(tail):
        return blank_table(n), digest, head + tail, {}
    try:
        t = parse_table(head, tail, n)
    except LoopError as e:
        t = interrupted(head, tail, n)
        if t is None:
            raise
        if not repair:
            raise LoopError(f"{e}, as an interrupted installation leaves it; --reinstall starts over") from None
    return t, digest, head + tail, {p.guid: read(link, d["name"], p.start, 1) for p in t.parts}


def describe(t: Table, boots=None):
    for i, p in enumerate(t.parts, 1):
        what = content(boots[p.guid]) if boots and p.guid in boots else ""
        print(f"  {i}  {human(p.size):>10}  {KINDS.get(p.kind, str(p.kind)):<20} {what:<10} {p.name}")
    if not t.parts:
        print("  (empty)")


def backup_root():
    return Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "swiftos" / "backups"


def backup(link, d, t: Table, raw: bytes, boots, dest: Path):
    """Saves the partition table and every small, readable partition."""
    dest.mkdir(parents=True, exist_ok=False)
    (dest / "gpt.bin").write_bytes(raw)
    manifest = {"disk": {k: d[k] for k in ("name", "serial", "model", "sectors")}, "guid": str(t.guid),
                "gpt": {"file": "gpt.bin", "sha256": bootcfg.sha(raw), "layout": "first 34 + last 33 sectors"},
                "partitions": []}
    for i, p in enumerate(t.parts, 1):
        what = content(boots[p.guid])
        entry = {"index": i, "type": str(p.kind), "guid": str(p.guid), "start": p.start, "sectors": p.count,
                 "name": p.name, "content": what}
        manifest["partitions"].append(entry)
        if what in ("BitLocker", "LUKS") or p.size > BACKUP_LIMIT:
            entry["skipped"] = "encrypted" if what in ("BitLocker", "LUKS") else "too large"
            note(f"not saving partition {i} ({human(p.size)}, {entry['skipped']})")
            continue
        name = f"part{i}-{re.sub(r'[^a-z0-9]+', '-', KINDS.get(p.kind, 'other').lower())}.img"
        note(f"saving partition {i} ({human(p.size)}) to {name}...")
        h = hashlib.sha256()
        with open(dest / name, "wb") as f:
            for o in range(0, p.count, CHUNK):
                piece = read(link, d["name"], p.start + o, min(CHUNK, p.count - o))
                h.update(piece)
                f.write(piece)
        if link.call(f"disk sum {d['name']} {p.start} {p.count}", timeout=1800).decode().strip() != h.hexdigest():
            raise LoopError(f"the copy of partition {i} does not match the disk")
        entry.update(file=name, sha256=h.hexdigest())
    (dest / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return dest


# ----------------------------------------------------------------- machine

class Machine:
    """Moves one machine between its installed kernel and the USB link."""

    def __init__(self, connect, reopen, errors, lost, console=None, appeared=None):
        self.connect, self.reopen, self.errors, self.lost = connect, reopen, errors, lost
        self.reachable = console is not None
        self.console = console or (lambda: None)
        self.appeared = appeared or (lambda: False)

    def kernel(self, patience=90.0):
        """An open console of a kernel that has finished starting, or None."""
        c = self.console()
        if c is None:
            return None
        try:
            c.exchange("hello", timeout=patience)
            return c
        except self.errors:
            c.close()
            return None

    def send(self, link, command):
        try:
            launch = getattr(link, "launch", None)
            note((launch(self.appeared, command) if launch else link.text(command)).strip())
        except self.lost as e:
            note(f"{e}; waiting for the machine anyway")

    def link(self, limit=300.0):
        """The link, restarting a running kernel into it when needed."""
        if self.appeared():
            c = self.kernel()
            if c is None:
                raise LoopError("the kernel console is present but does not answer")
            with contextlib.closing(c):
                note("restarting the running kernel into the USB link...")
                try:
                    reply = c.ask("done")
                except self.errors:
                    reply = "ok"
                if not reply.startswith("ok"):
                    raise LoopError(f"the kernel would not restart into the link: {reply.strip()}")
            return kloop.await_return(self.reopen, None, limit, self.errors)[0]
        return self.connect()

    def leave(self, link, command):
        before = fields(link.text("status")).get("boot_id")
        self.send(link, command)
        link.close()
        return before

    def await_kernel(self, before, limit, expect=True):
        """Waits for the kernel's console. Returns (console, None) or, when
        the machine came back to the link instead, (None, link)."""
        end = time.monotonic() + limit
        time.sleep(3)
        while time.monotonic() < end:
            if expect and self.appeared():
                c = self.kernel(max(end - time.monotonic(), 30))
                if c:
                    return c, None
            try:
                link = self.reopen()
                try:
                    now = fields(link.text("status")).get("boot_id")
                except BaseException:
                    link.close()
                    raise
                if now != before:
                    return None, link
                link.close()
            except self.errors:
                pass
            time.sleep(1)
        raise LoopError(f"the machine did not come back within {limit:.0f} s. The kernel may be hung; "
                        "hold the power button to restart it, which leads to the USB link.")


def installed(link):
    status = fields(link.text("status"))
    if "installed" not in status:
        if "forwards" in status:
            raise LoopError("this link runs from the USB drive; `boot disk` starts the installed system")
        raise LoopError("no installed system here; see `swiftos_link.py install`")
    return status


def record_of(link):
    info = fields(link.text("disk info"))
    return info, newest(link.call("disk control"), info["root"])


def sync_clock(link):
    """Gives the link and the next kernel start the right time."""
    now = int(time.time())
    link.call(f"clock {now}")
    info, r = record_of(link)
    rtc = int(info.get("rtc") or 0)
    r = r or {"seq": 0, "root": info["root"], "boot": 0, "state": "new"}
    r = {**r, "seq": r["seq"] + 1, "epoch": int(time.time()), "rtc": rtc}
    raw = encode_record(r)
    link.call(f"disk control-write {r['seq'] & 1} {bootcfg.sha(raw)}", raw)
    return r


# ------------------------------------------------------------------- trial

def kernel_args(given: str, token: str) -> str:
    words = [w for w in given.split() if not re.match(r"(id|root|control|boot|epoch)=|trial$", w)]
    if not any(w.startswith("stay=") for w in words):
        words.append("stay=forever")
    return " ".join([f"id={token}", *words])


def carried(args: str) -> str:
    return " ".join(w for w in args.split() if not w.startswith("id="))


def make_payload(a, args, token, dtb=None):
    path = Path(a.image) if a.image else kloop.IMAGE
    if not path.exists():
        raise LoopError(f"{path} does not exist; run `make kernel-image`")
    if a.dtb:
        dtb = Path(a.dtb).read_bytes()
    p = bootcfg.Payload(path.read_bytes(), f"SwiftOS {datetime.now():%Y-%m-%d %H:%M} {token[:6]}",
                        Path(a.initrd).read_bytes() if a.initrd else None, dtb,
                        {"args": kernel_args(args, token)})
    if p.kind != "swiftos":
        raise LoopError(f"{path} is not a packaged SwiftOS kernel; build one with `make kernel-image`")
    return p


def judge(log, token, slot, info, record, commands=None):
    problem = kloop.verdict(log, token, finished=False)
    if problem:
        return problem
    if not re.search(r"^SWIFTOS:HEALTH boot=\d+ state=up seq=\d+$", log, re.M):
        return "the kernel did not report a healthy start"
    if "SWIFTOS:SERVING" not in log:
        return "the kernel did not finish starting"
    if info.get("guard_slot") != slot or info.get("guard_last") != "link":
        return f"the bootloader judged the trial '{info.get('guard_last')}'"
    if not record or str(record["boot"]) != info.get("guard_boot") or record["state"] not in ("up", "link"):
        return "the kernel left no matching record on the disk"
    return commands.problem() if commands else None


def trial(m: Machine, link, slot, token, a, out: Path):
    """Starts a slot once and returns the link afterwards, with a verdict."""
    commands = kloop.Commands(a.cmd)
    before = m.leave(link, f"boot {slot}")
    note(f"waiting for the trial start of slot {slot}...")
    console, link = m.await_kernel(before, a.limit, expect=not a.no_console)
    log, screen = "", None
    if console:
        with contextlib.closing(console):
            try:
                log = console.ask("log")
                if f"SWIFTOS:ID={token}" in log.splitlines():
                    if commands.lines:
                        commands(console)
                    screen = kloop.png(console.exchange("screen", timeout=20))
                    log = console.ask("log")
                else:
                    log = ""
                console.ask("done")
            except m.errors as e:
                note(f"the kernel console stopped: {e}")
        link, _ = kloop.await_return(m.reopen, before, a.limit, m.errors)
    try:
        status = fields(link.text("status"))
        if status.get("returned") == "yes":
            back = link.text("result log")
            if f"SWIFTOS:ID={token}" in back.splitlines():
                log = back
        log = log or kloop.kept_log(link, token, m.errors)
        info, record = record_of(link)
        out.mkdir(parents=True, exist_ok=True)
        (out / "kernel.log").write_text(log)
        if commands.ran:
            (out / "commands.log").write_text(commands.text)
        if screen:
            (out / "screen.png").write_bytes(screen)
        problem = judge(log, token, slot, info, record, commands)
        if not problem and not console and not a.no_console:
            problem = "the kernel started but its USB console never appeared"
    except BaseException:
        link.close()
        raise
    return link, log, problem


def start(m: Machine, link, a, token=None):
    """Leaves the link for the confirmed kernel."""
    before = m.leave(link, "boot payload")
    if a.no_console:
        note("the machine is starting SwiftOS")
        return
    note("waiting for SwiftOS...")
    console, back = m.await_kernel(before, a.limit)
    if back:
        with contextlib.closing(back):
            raise LoopError(f"the machine returned to the USB link (guard {fields(back.text('status')).get('guard')})")
    with contextlib.closing(console):
        if token and f"SWIFTOS:ID={token}" not in console.ask("log").splitlines():
            raise LoopError("a different kernel is running")
        console.ask(f"date {int(time.time())}")
        sys.stdout.write(console.ask("info"))


def prove(m: Machine, link, slot, token, a):
    """Tries a slot, keeps it when it works, and starts it for good."""
    out = Path(a.out) if a.out else kloop.ROOT / ".build" / "runs" / f"{datetime.now():%Y%m%d-%H%M%S}-{token}"
    link, log, problem = trial(m, link, slot, token, a, out)
    try:
        for line in log.splitlines():
            if problem or re.match(r"SWIFTOS:(INSTALL|HEALTH|DRIVER \S+ down|FS /data|CLOCK[ =])", line):
                print(line)
        sys.stdout.flush()
        note(f"log saved in {out}")
        if problem:
            raise LoopError(f"{problem}. Slot {slot} was not confirmed; the machine is waiting in the USB link.")
        if a.no_confirm:
            note(f"slot {slot} works; `confirm {slot}` keeps it")
            return
        link.call(f"confirm {slot}")
        note(f"slot {slot} confirmed")
        if a.stay_in_link:
            return
        sync_clock(link)
        start(m, link, a, token)
    finally:
        link.close()


# ---------------------------------------------------------------- commands

def common(p):
    p.add_argument("image", nargs="?", help="SWKERN01 kernel (default: build this checkout's kernel)")
    p.add_argument("--args", help=f"kernel options (default: those in use, or '{DEFAULT_ARGS}')")
    p.add_argument("--dtb", metavar="FILE", help="device tree for the kernel")
    p.add_argument("--initrd", metavar="FILE")
    p.add_argument("--cmd", action="append", default=[], metavar="COMMAND",
                   help="console command that must succeed during the trial (repeatable)")
    p.add_argument("--no-build", action="store_true", help="use what is already built")
    p.add_argument("--keep-loader", action="store_true", help="leave the boot loader alone")
    p.add_argument("--no-confirm", action="store_true", help="try the kernel without keeping it")
    p.add_argument("--stay-in-link", action="store_true", help="do not start the kernel after confirming it")
    p.add_argument("--no-console", action="store_true", help="judge from the saved log; expect no USB console")
    p.add_argument("--limit", type=float, default=420, metavar="SECONDS", help="how long to wait for each restart")
    p.add_argument("-o", "--out", metavar="DIR", help="where to save the log")


def expect_console(a, m):
    if not m.reachable:
        a.no_console = True
    if a.cmd and a.no_console:
        raise LoopError("--cmd needs the kernel's USB console")


def build(a):
    if not a.no_build:
        kloop.build(*([] if a.keep_loader else [".build/uefi/probe.efi"]), *([] if a.image else ["kernel-image"]))


def install(argv, m: Machine):
    p = argparse.ArgumentParser(prog="swiftos_link.py install", description=(
        "Show how SwiftOS would be installed on the internal disk. With --erase, erase that disk and install."))
    common(p)
    p.add_argument("--erase", metavar="SERIAL", help="serial number of the disk to erase")
    p.add_argument("--disk", metavar="NAME", help="which disk, when there are several")
    p.add_argument("--data-size", type=make_volume.parse_size, default=32 << 30, metavar="SIZE",
                   help="size of /data (default 32G); the rest is reserved")
    p.add_argument("--from", dest="seed", metavar="DIR", help="files to put in /data")
    p.add_argument("--firmware", metavar="DIR", help="firmware files to put in /data/firmware")
    p.add_argument("--no-carry", action="store_true", help="do not copy the files in the drive's DATA.IMG")
    p.add_argument("--backup", metavar="DIR", help=f"where to save the old partitions (default below {backup_root()})")
    p.add_argument("--no-backup", action="store_true", help="save nothing from the old disk")
    p.add_argument("--reinstall", action="store_true", help="erase an existing SwiftOS installation")
    p.add_argument("--no-start", action="store_true", help="stop after writing the disk")
    a = p.parse_args(argv)
    expect_console(a, m)
    if not 64 << 20 <= a.data_size <= 1 << 40:
        raise LoopError("--data-size must be between 64M and 1024G")
    seed = {"README.txt": b"SwiftOS data partition. Files here survive restarts.\n"}
    if a.seed:
        seed.update(tree_files(Path(a.seed)))
    if a.firmware:
        seed.update(tree_files(Path(a.firmware), "firmware/"))
    token = secrets.token_hex(6)
    if a.erase:
        build(a)
        payload = make_payload(a, a.args or DEFAULT_ARGS, token)
        if not kloop.LOADER.exists():
            raise LoopError("the boot loader is not built; run `make uefi-probe`")
        loader = kloop.LOADER.read_bytes()

    with contextlib.closing(m.connect()) as link:
        if link.stage != "linux":
            raise LoopError("install needs the USB link served by the live system")
        if "installed" in fields(link.text("status")):
            raise LoopError("this machine is running its installed system; boot from the USB drive to install again")
        kloop.prepare(link, None if a.keep_loader or not a.erase else kloop.LOADER)
        disks, extra = listing(link)
        if a.disk:
            disks = {k: v for k, v in disks.items() if k == a.disk}
        if not disks:
            raise LoopError("no internal NVMe disk found")
        if len(disks) > 1:
            raise LoopError("several disks found; choose one with --disk: " + ", ".join(disks))
        d = next(iter(disks.values()))
        if d["block"] != 512:
            raise LoopError("only disks with 512-byte sectors are supported")
        old, digest, raw, boots = inspect(link, d, a.reinstall)
        new = plan_layout(old, a.data_size)
        esp = new.parts[0]
        reformat = esp.guid not in boots or not usable_fat(boots[esp.guid], esp)

        print(f"{d['name']}: {d['model'].replace('_', ' ')}, {human(d['sectors'] * SECTOR)}, serial {d['serial']}")
        print("Now:")
        describe(old, boots)
        print("After installing:")
        describe(new)
        sys.stdout.flush()
        if not a.erase:
            print(f"\nNothing was changed. To erase this disk and install, add --erase {d['serial']}")
            return
        if a.erase != d["serial"]:
            raise LoopError(f"--erase does not match this disk's serial number {d['serial']}")
        if any(q.kind in (DATA, CONTROL) for q in old.parts) and not a.reinstall:
            raise LoopError("this disk already holds SwiftOS; add --reinstall to erase it")
        charge = extra.get("battery")
        if charge and int(charge[0]) < 30 and charge[1] != "plugged":
            raise LoopError(f"the battery is at {charge[0]}%; connect a charger first")

        config, trees = live_config(link.text("get LIVE/BOOT.CFG"), secrets.token_hex(8))
        files = system_files(new, loader, payload, config)
        used = int(link.text("sh du -sk /mnt/drive/SWIFTOS/LIVE").split()[0]) * 1024
        used += sum(map(len, files.values())) + len(payload.files["image"]) + (16 << 20)
        if used > esp.size:
            raise LoopError(f"the system needs {human(used)} but the EFI system partition holds {human(esp.size)}")

        if old.parts and not a.no_backup:
            dest = Path(a.backup) if a.backup else backup_root() / f"{d['serial']}-{datetime.now():%Y%m%d-%H%M%S}"
            backup(link, d, old, raw, boots, dest)
            note(f"backup saved in {dest}")

        rtc = int((listing(link)[1].get("rtc") or ["0"])[0])
        blob = bundle(new, files, seed, rtc, not a.no_carry, trees, reformat)
        note(f"sending the installation ({human(len(blob))})...")
        link.call(f"disk stage {bootcfg.sha(blob)}", blob)
        note("writing the disk; do not turn the machine off...")
        sys.stdout.write(link.call(f"disk apply {d['name']} {d['serial']} {digest} {bootcfg.sha(blob)}",
                                   timeout=1800).decode("utf-8", "replace"))
        sys.stdout.flush()
        check, *_ = inspect(link, d)
        if check.parts != new.parts:
            raise LoopError("the partition table on the disk differs from the plan")
        link.call(f"disk forward {esp.guid}")
        if a.no_start:
            note("installed; `boot disk` starts it")
            return
        before = m.leave(link, "boot disk")

    note("restarting from the internal disk...")
    link, status = kloop.await_return(m.reopen, before, a.limit, m.errors)
    try:
        if status.get("installed") != str(new.parts[2].guid):
            raise LoopError("the machine did not start from the internal disk")
        sync_clock(link)
    except BaseException:
        link.close()
        raise
    prove(m, link, "a", token, a)


def update(argv, m: Machine):
    p = argparse.ArgumentParser(prog="swiftos_link.py update", description=(
        "Put a new kernel in the spare slot of an installed system, try it once, and keep it if it works."))
    common(p)
    a = p.parse_args(argv)
    expect_console(a, m)
    build(a)
    token = secrets.token_hex(6)
    link = m.link(a.limit)
    try:
        status = installed(link)
        kloop.prepare(link, None if a.keep_loader else kloop.LOADER)
        sync_clock(link)
        active = status.get("active", "none")
        args, dtb = a.args, None
        if active in ("a", "b"):
            cfg = bootcfg.parse(link.text(f"get BOOT/{active.upper()}/SLOT.CFG"))
            if args is None:
                args = carried(cfg.get("args", ""))
            if "dtb" in cfg and not a.dtb:
                dtb = link.call(f"get BOOT/{active.upper()}/{cfg['dtb'].split()[0]}")
        payload = make_payload(a, args if args is not None else DEFAULT_ARGS, token, dtb)
        link.stage_payload(payload)
        slot = "b" if active == "a" else "a"
        note(link.text(f"flash {slot}").strip())
    except BaseException:
        link.close()
        raise
    prove(m, link, slot, token, a)


def system(argv, m: Machine):
    p = argparse.ArgumentParser(prog="swiftos_link.py system", description="Inspect or switch an installed system.")
    p.add_argument("action", nargs="?", default="status", choices=("status", "start", "link", "restart", "off", "log"))
    p.add_argument("--no-console", action="store_true")
    p.add_argument("--limit", type=float, default=300, metavar="SECONDS")
    a = p.parse_args(argv)
    a.no_console = a.no_console or not m.reachable
    console = m.kernel() if m.appeared() else None
    if console:
        with contextlib.closing(console):
            if a.action == "status":
                sys.stdout.write(console.ask("info") + console.ask("disk"))
                return
            if a.action == "log":
                sys.stdout.write(console.ask("log"))
                return
            if a.action == "start":
                print("SwiftOS is already running")
                return
            if a.action in ("restart", "off"):
                with contextlib.suppress(*m.errors):
                    console.ask("reset" if a.action == "restart" else "off")
        if a.action == "off":
            return
        if a.action == "restart":
            time.sleep(5)
            c, back = m.await_kernel(None, a.limit)
            if back:
                back.close()
                raise LoopError("the machine came back in the USB link")
            with contextlib.closing(c):
                sys.stdout.write(c.ask("info"))
            return
    with contextlib.closing(m.link(a.limit)) as link:
        if a.action == "off":
            m.send(link, "poweroff")
            return
        status = installed(link)
        if a.action in ("start", "restart"):
            if status.get("active") not in ("a", "b"):
                raise LoopError("no slot is confirmed; run `update`, or `confirm a`")
            sync_clock(link)
            start(m, link, a)
        elif a.action == "log":
            sys.stdout.write(link.text("data get boot.log"))
        elif a.action == "link":
            print("the USB link is ready")
        else:
            info, r = record_of(link)
            print(f"mode     USB link\nactive   {status.get('active')}")
            for s in "ab":
                if s in status:
                    print(f"slot {s}   {status[s]}")
            print(f"guard    boot {info.get('guard_boot')} slot {info.get('guard_slot')}: {info.get('guard_last')}")
            if r:
                print(f"record   boot {r['boot']} {r['state']}, sequence {r['seq']}")
            print(f"root     {info['root']}")


def relative(path: str) -> str:
    path = re.sub(r"^/data(/|$)", "", path).strip("/")
    if path and not re.fullmatch(r"[A-Za-z0-9._+@=,~/-]+", path) or ".." in path.split("/"):
        raise LoopError(f"{path!r}: use letters, digits, and ._+-, without spaces (or send a directory)")
    return path


def data(argv, m: Machine):
    p = argparse.ArgumentParser(prog="swiftos_link.py data", description=(
        "Files in /data of an installed system, through the running kernel or the USB link."))
    p.add_argument("action", choices=("ls", "get", "put", "rm", "mkdir", "mv", "df"))
    p.add_argument("paths", nargs="*")
    a = p.parse_args(argv)
    need = {"ls": (0, 1), "df": (0, 0), "get": (1, 2), "put": (1, 2), "rm": (1, 1), "mkdir": (1, 1), "mv": (2, 2)}
    if not need[a.action][0] <= len(a.paths) <= need[a.action][1]:
        p.error(f"wrong number of paths for {a.action}")
    act, paths = a.action, list(a.paths)
    if act == "put":
        src = Path(paths[0])
        dest = relative(paths[1] if len(paths) > 1 else src.resolve().name)
        files = tree_files(src) if src.is_dir() else {"": src.read_bytes()}
        if not src.is_dir() and not files[""]:
            raise LoopError(f"{src} is empty")
    elif act == "get":
        remote = relative(paths[0])
        local = paths[1] if len(paths) > 1 else PurePosixPath(remote).name
    else:
        paths = [relative(x) for x in paths]

    def save(blob):
        if local == "-":
            sys.stdout.buffer.write(blob)
        else:
            Path(local).write_bytes(blob)
            print(f"saved {len(blob)} bytes to {local}")

    console = m.kernel() if m.appeared() else None
    if console:
        with contextlib.closing(console):
            at = lambda x: f"/data/{x}".rstrip("/")  # noqa: E731
            if act == "put":
                made = set()
                for name, blob in files.items():
                    target = "/".join(filter(None, [dest, name]))
                    parts = target.split("/")[:-1]
                    for i in range(1, len(parts) + 1):
                        d = "/".join(parts[:i])
                        if d not in made:
                            made.add(d)
                            with contextlib.suppress(kloop.FileRefused):
                                console.fs(f"mkdir {kloop.quoted(at(d))}")
                    console.write(at(target), blob)
                    console.verify(at(target), blob)
                console.fs("sync")
                print(f"stored {len(files)} file(s) in {at(dest)}")
            elif act == "get":
                blob = console.read(at(remote))
                console.verify(at(remote), blob)
                save(blob)
            elif act == "ls":
                sys.stdout.buffer.write(console.listing(at(paths[0] if paths else "")))
            else:
                sys.stdout.buffer.write(console.fs(" ".join([act, *map(at, paths)])))
        return
    with contextlib.closing(m.connect()) as link:
        link.call(f"clock {int(time.time())}")
        if act == "put":
            if src.is_dir():
                blob = archive(files)
                reply = link.text(f"data unpack {bootcfg.sha(blob)} {dest}".strip(), blob)
            else:
                reply = link.text(f"data put {bootcfg.sha(files[''])} {dest}", files[""])
        elif act == "get":
            blob = link.call(f"data get {remote}")
            if link.text(f"data sum {remote}").split()[0] != bootcfg.sha(blob):
                raise LoopError("the copy does not match")
            save(blob)
            return
        else:
            reply = link.text(" ".join(["data", act, *paths]).strip())
        sys.stdout.write(reply)


COMMANDS = {"install": install, "update": update, "system": system, "data": data}


def run(argv, m: Machine):
    try:
        COMMANDS[argv[0]](argv[1:], m)
    except make_volume.VolumeError as e:
        raise LoopError(str(e)) from None

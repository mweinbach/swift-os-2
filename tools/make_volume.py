#!/usr/bin/env python3
"""Create a FAT32 container image for the bring-up kernel.

    make_volume.py DATA.IMG --size 256M
    make_volume.py DATA.IMG --size 512M --from ./payload --label DATA

The image is a bare FAT32 volume with 512-byte sectors. Copy it to
SWIFTOS/DATA.IMG on the USB drive. The kernel mounts it read-write and
confines its writes to the clusters of that one file.

Every byte of the image is written out, so the file occupies real clusters
once copied. An existing output file is kept unless --force is given.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import struct
import sys
import time
import zlib

SECTOR = 512
RESERVED = 32
EOC = 0x0FFFFFFF
MIN_CLUSTERS = 65525
MAX_FILE = 0xFFFFFFFF
SHORT_OK = set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'()-@^_`{}~")
FORBIDDEN = set('"*/:<>?\\|')


class VolumeError(Exception):
    pass


def parse_size(text: str) -> int:
    t = text.strip().upper().removesuffix("B").removesuffix("I")
    scale = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}.get(t[-1:], 1)
    try:
        value = int(t[:-1] if scale > 1 else t) * scale
    except ValueError:
        raise argparse.ArgumentTypeError(f"bad size {text!r}") from None
    if value <= 0:
        raise argparse.ArgumentTypeError("size must be positive")
    return value


class Layout:
    def __init__(self, size: int, cluster: int = 0, partition: bool = False):
        if size > MAX_FILE and not partition:
            raise VolumeError("a file on a FAT32 drive must be smaller than 4 GiB")
        self.total = size // SECTOR
        if self.total > 0xFFFFFFFF:
            raise VolumeError("FAT32 holds at most 2 TiB")
        mib = size >> 20
        if cluster:
            if cluster < SECTOR or cluster > 65536 or cluster & (cluster - 1):
                raise VolumeError("cluster size must be a power of two from 512 to 65536")
            choices = [cluster]
        else:
            c = 512 if mib < 64 else 1024 if mib < 128 else 2048 if mib < 256 else 4096
            if partition and mib > 8192:
                c = 8192 if mib <= 16384 else 16384 if mib <= 32768 else 32768
            choices = []
            while c >= SECTOR:
                choices.append(c)
                c //= 2
        for c in choices:
            if self._fit(c):
                return
        if cluster:
            raise VolumeError("image is too small for FAT32 with that cluster size")
        raise VolumeError("image is too small for FAT32; use at least 34M")

    def _fit(self, cluster: int) -> bool:
        spc = cluster // SECTOR
        fat = 1
        while True:
            count = (self.total - RESERVED - 2 * fat) // spc
            if count < MIN_CLUSTERS:
                return False
            need = -(-(count + 2) * 4 // SECTOR)
            if need <= fat:
                break
            fat = need
        reserved = RESERVED + (-(RESERVED + 2 * fat)) % spc
        padded = (self.total - reserved - 2 * fat) // spc
        if padded >= MIN_CLUSTERS:
            count = padded
        else:
            reserved = RESERVED
        self.cluster, self.spc, self.fat_sectors = cluster, spc, fat
        self.reserved, self.clusters = reserved, count
        self.data_start = reserved + 2 * fat
        return True

    def offset(self, c: int) -> int:
        return (self.data_start + (c - 2) * self.spc) * SECTOR


def dos_time(t: float) -> tuple[int, int]:
    g = time.gmtime(min(max(t, 315532800), 4354819198))
    date = (g.tm_year - 1980) << 9 | g.tm_mon << 5 | g.tm_mday
    return date, g.tm_hour << 11 | g.tm_min << 5 | g.tm_sec // 2


def units(name: str) -> list[int]:
    try:
        raw = name.encode("utf-16-le")
    except UnicodeEncodeError:
        raise VolumeError(f"name is not valid Unicode: {name!r}") from None
    return list(struct.unpack(f"<{len(raw) // 2}H", raw))


def check_name(name: str, where: Path):
    if any(ord(ch) < 32 or ord(ch) == 127 or ch in FORBIDDEN for ch in name) or name[-1] in ". ":
        raise VolumeError(f"{where}: FAT cannot store this name")
    if len(units(name)) > 255:
        raise VolumeError(f"{where}: name is longer than 255 UTF-16 units")


def short_basis(name: str) -> tuple[str, str, bool, bool]:
    """Returns base, extension, and whether the name is exact or lossy."""
    stripped = name.lstrip(". ")
    lossy, exact = stripped != name, True
    stem, dot, ext = stripped.rpartition(".")
    if not dot:
        stem, ext = stripped, ""

    def clean(part: str, room: int) -> str:
        nonlocal lossy, exact
        out = ""
        for ch in part:
            if ch in ". ":
                lossy = True
                continue
            if len(out) == room:
                lossy = True
                break
            up = ch.upper() if ch.isascii() else ch
            if up != ch:
                exact = False
            if up not in SHORT_OK:
                up, lossy = "_", True
            out += up
        return out

    base, ext = clean(stem, 8), clean(ext, 3)
    if not base:
        base, lossy = "_", True
    return base, ext, exact and not lossy, lossy


class Names:
    def __init__(self, siblings: list[str]):
        self.used: set[bytes] = set()
        self.tails: dict[tuple[str, str], int] = {}
        self.folded: set[str] = set()
        self.siblings = {s.upper() for s in siblings}

    def assign(self, name: str, where: Path) -> tuple[bytes, bool]:
        key = name.upper()
        if key in self.folded:
            raise VolumeError(f"{where}: another name differs only in case")
        self.folded.add(key)
        base, ext, exact, lossy = short_basis(name)
        pack = lambda b: (b.ljust(8) + ext.ljust(3)).encode("ascii")
        if not lossy and pack(base) not in self.used:
            self.used.add(pack(base))
            return pack(base), not exact
        n = self.tails.get((base, ext), 1)
        while True:
            tail = f"~{n}"
            stem = base[: 8 - len(tail)] + tail
            short = pack(stem)
            n += 1
            # An alias must not shadow another file's own name.
            if short not in self.used and (f"{stem}.{ext}" if ext else stem) not in self.siblings:
                break
        self.tails[(base, ext)] = n
        self.used.add(short)
        return short, True


def entry(short: bytes, attr: int, cluster: int, size: int, mtime: float) -> bytes:
    date, tm = dos_time(mtime)
    return struct.pack("<11sBBBHHHHHHHI", short, attr, 0, 0, tm, date, date,
                       cluster >> 16, tm, date, cluster & 0xFFFF, size)


def long_entries(name: str, short: bytes) -> bytes:
    check = 0
    for b in short:
        check = (((check & 1) << 7) | (check >> 1)) + b & 0xFF
    u = units(name)
    count = -(-len(u) // 13)
    if len(u) % 13:
        u = u + [0] + [0xFFFF] * (count * 13 - len(u) - 1)
    out = b""
    for i in range(count, 0, -1):
        part = u[(i - 1) * 13: i * 13]
        out += struct.pack("<B5HBBB6HH2H", i | (0x40 if i == count else 0), *part[:5],
                           0x0F, 0, check, *part[5:11], 0, *part[11:])
    return out


class Builder:
    def __init__(self, layout: Layout, label: bytes | None, now: float):
        self.l = layout
        self.now = now
        self.fat = [0x0FFFFFF8, EOC]
        self.blobs: list[tuple[int, bytes | Path]] = []
        self.files = self.dirs = self.bytes = 0
        self.label = label

    def alloc(self, nbytes: int) -> int:
        n = -(-nbytes // self.l.cluster)
        if n == 0:
            return 0
        first = len(self.fat)
        if first - 2 + n > self.l.clusters:
            raise VolumeError("contents do not fit in the image")
        self.fat.extend(range(first + 1, first + n))
        self.fat.append(EOC)
        return first

    def directory(self, src: Path | None, parent: int | None, depth: int = 0) -> int:
        if depth > 64:
            raise VolumeError(f"{src}: directories nested too deeply")
        children = []
        found = sorted(src.iterdir(), key=lambda q: q.name) if src else []
        names = Names([p.name for p in found])
        size = 64 if parent is not None else (32 if self.label else 0)
        for p in found:
            if p.is_symlink() or not (p.is_dir() or p.is_file()):
                print(f"make_volume: skipping {p}", file=sys.stderr)
                continue
            check_name(p.name, p)
            short, need_long = names.assign(p.name, p)
            lfn = long_entries(p.name, short) if need_long else b""
            size += len(lfn) + 32
            children.append((p, short, lfn))
        if size // 32 > 65536:
            raise VolumeError(f"{src}: too many entries in one directory")
        me = self.alloc(max(size, 1))
        out = bytearray()
        if parent is None:
            if self.label:
                out += entry(self.label, 0x08, 0, 0, self.now)
        else:
            out += entry(b".          ", 0x10, me, 0, self.now)
            out += entry(b"..         ", 0x10, parent, 0, self.now)
        for p, short, lfn in children:
            st = p.stat()
            out += lfn
            if p.is_dir():
                self.dirs += 1
                out += entry(short, 0x10, self.directory(p, 0 if parent is None else me, depth + 1), 0, st.st_mtime)
            else:
                if st.st_size > MAX_FILE:
                    raise VolumeError(f"{p}: file is too large for FAT32")
                c = self.alloc(st.st_size)
                if c:
                    self.blobs.append((c, p))
                self.files += 1
                self.bytes += st.st_size
                out += entry(short, 0x20, c, st.st_size, st.st_mtime)
        self.blobs.append((me, bytes(out)))
        return me


def boot_sector(l: Layout, serial: int, label: bytes | None, hidden: int = 0) -> bytes:
    b = bytearray(SECTOR)
    b[0:11] = b"\xeb\x58\x90MSWIN4.1"
    struct.pack_into("<HBHBHHBHHHII", b, 11, SECTOR, l.spc, l.reserved, 2, 0, 0, 0xF8, 0, 63, 255, hidden, l.total)
    struct.pack_into("<IHHIHH", b, 36, l.fat_sectors, 0, 0, 2, 1, 6)
    struct.pack_into("<BBBI11s8s", b, 64, 0x80, 0, 0x29, serial, label or b"NO NAME    ", b"FAT32   ")
    b[90:92] = b"\xeb\xfe"
    b[510:512] = b"\x55\xaa"
    return bytes(b)


def info_sector(free: int, hint: int) -> bytes:
    b = bytearray(SECTOR)
    struct.pack_into("<I", b, 0, 0x41615252)
    struct.pack_into("<III", b, 484, 0x61417272, free, hint)
    struct.pack_into("<I", b, 508, 0xAA550000)
    return bytes(b)


def make_label(text: str) -> bytes | None:
    t = text.upper()
    if not t:
        return None
    if len(t) > 11 or t[0] == " " or any(ch != " " and ch not in SHORT_OK for ch in t):
        raise VolumeError("label must be up to 11 letters, digits, or spaces")
    return t.ljust(11).encode("ascii")


def empty_head(size: int, label: str, serial: int, hidden: int = 0, now: float | None = None) -> bytes:
    """Everything an empty FAT32 partition needs written: boot sectors,
    both allocation tables, and the root directory."""
    l = Layout(size, partition=True)
    b = Builder(l, make_label(label), time.time() if now is None else now)
    b.directory(None, None)
    out = bytearray(l.offset(len(b.fat)))
    boot, info = boot_sector(l, serial, b.label, hidden), info_sector(l.clusters - (len(b.fat) - 2), len(b.fat))
    for at in (0, 6):
        out[at * SECTOR:(at + 1) * SECTOR] = boot
        out[(at + 1) * SECTOR:(at + 2) * SECTOR] = info
        out[(at + 3) * SECTOR - 2:(at + 3) * SECTOR] = b"\x55\xaa"
    table = struct.pack(f"<{len(b.fat)}I", *b.fat)
    for k in range(2):
        at = (l.reserved + k * l.fat_sectors) * SECTOR
        out[at:at + len(table)] = table
    for c, data in b.blobs:
        out[l.offset(c):l.offset(c) + len(data)] = data
    return bytes(out)


def write_image(f, b: Builder, serial: int):
    l = b.l
    zeros = bytes(1 << 20)
    left = l.total * SECTOR
    while left:
        n = min(left, len(zeros))
        f.write(zeros[:n])
        left -= n
    used = len(b.fat) - 2
    head = bytearray(l.reserved * SECTOR)
    boot, info = boot_sector(l, serial, b.label), info_sector(l.clusters - used, len(b.fat))
    for at in (0, 6):
        head[at * SECTOR:(at + 1) * SECTOR] = boot
        head[(at + 1) * SECTOR:(at + 2) * SECTOR] = info
        head[(at + 3) * SECTOR - 2:(at + 3) * SECTOR] = b"\x55\xaa"
    f.seek(0)
    f.write(head)
    table = struct.pack(f"<{len(b.fat)}I", *b.fat)
    for k in range(2):
        f.seek((l.reserved + k * l.fat_sectors) * SECTOR)
        f.write(table)
    for c, data in b.blobs:
        f.seek(l.offset(c))
        if isinstance(data, bytes):
            f.write(data)
            continue
        limit = 0
        k = c
        while True:
            limit += l.cluster
            if b.fat[k] == EOC:
                break
            k = b.fat[k]
        with open(data, "rb") as src:
            done = 0
            while chunk := src.read(1 << 20):
                done += len(chunk)
                if done > limit:
                    raise VolumeError(f"{data} grew while it was copied")
                f.write(chunk)
    f.flush()
    os.fsync(f.fileno())


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("output", type=Path)
    ap.add_argument("--size", type=parse_size, default=256 << 20, help="image size, such as 64M or 1G (default 256M)")
    ap.add_argument("--from", dest="source", type=Path, metavar="DIR", help="directory whose contents fill the image")
    ap.add_argument("--label", default="SWIFTDATA")
    ap.add_argument("--cluster", type=parse_size, default=0, help="cluster size in bytes (default: automatic)")
    ap.add_argument("--force", action="store_true", help="replace an existing output file")
    a = ap.parse_args(argv)
    tmp = a.output.with_name(a.output.name + ".part")
    try:
        if a.output.exists() and not a.output.is_file():
            raise VolumeError(f"{a.output} is not a regular file")
        if a.output.exists() and not a.force:
            raise VolumeError(f"{a.output} exists; pass --force to replace it")
        if a.source and not a.source.is_dir():
            raise VolumeError(f"{a.source} is not a directory")
        if a.source and a.output.resolve().is_relative_to(a.source.resolve()):
            raise VolumeError("the output cannot be inside the source directory")
        layout = Layout(a.size, a.cluster)
        now = float(os.environ.get("SOURCE_DATE_EPOCH", time.time()))
        b = Builder(layout, make_label(a.label), now)
        b.directory(a.source, None)
        serial = zlib.crc32(f"{a.label}{a.size}{int(now)}".encode())
        try:
            with open(tmp, "xb") as f:
                write_image(f, b, serial)
            os.replace(tmp, a.output)
        except FileExistsError:
            raise VolumeError(f"{tmp} is in the way") from None
        except BaseException:
            tmp.unlink(missing_ok=True)
            raise
    except (VolumeError, OSError) as e:
        print(f"make_volume: {e}", file=sys.stderr)
        return 1
    free = (layout.clusters - (len(b.fat) - 2)) * layout.cluster
    print(f"{a.output}: FAT32, {layout.total * SECTOR >> 20} MiB, {layout.cluster}-byte clusters, "
          f"{b.files} files, {b.dirs} directories, {free >> 20} MiB free")
    return 0


if __name__ == "__main__":
    sys.exit(main())

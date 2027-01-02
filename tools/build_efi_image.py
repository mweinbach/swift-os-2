#!/usr/bin/env python3
"""Build a GPT disk image holding one FAT32 EFI system partition.

The image is a regular file for removable media. This tool never opens a
block device.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import stat
import struct
import sys
import uuid
import zlib

SECTOR = 512
PART_START = 2048
PART_SECTORS = 131072  # 64 MiB; one sector per cluster keeps FAT32 valid.
RESERVED = 32
FATS = 2
ESP_TYPE = uuid.UUID("C12A7328-F81F-11D2-BA4B-00A0C93EC93B")
NAMESPACE = uuid.UUID("6f1c2d0e-5b7a-4c3e-9d21-53574946544f")
EOC = 0x0FFFFFFF


def short_name(name: str) -> bytes:
    base, _, ext = name.upper().partition(".")
    allowed = set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
    if not (1 <= len(base) <= 8 and len(ext) <= 3 and set(base + ext) <= allowed):
        raise ValueError(f"{name!r} is not an 8.3 file name")
    return base.ljust(8).encode() + ext.ljust(3).encode()


class FAT32:
    def __init__(self, label: str):
        self.fat_sectors = 1
        while True:
            clusters = PART_SECTORS - RESERVED - FATS * self.fat_sectors
            need = -(-(clusters + 2) * 4 // SECTOR)
            if need <= self.fat_sectors:
                break
            self.fat_sectors = need
        self.clusters = clusters
        self.fat = [0] * (clusters + 2)
        self.fat[0], self.fat[1] = 0x0FFFFFF8, EOC
        self.data = bytearray(clusters * SECTOR)
        self.next = 2
        self.label = label.upper().ljust(11).encode()

    def alloc(self, size: int) -> int:
        count = max(1, -(-size // SECTOR))
        first = self.next
        if first + count > self.clusters + 2:
            raise ValueError(f"contents exceed the {PART_SECTORS >> 11} MiB image")
        for c in range(first, first + count):
            self.fat[c] = c + 1
        self.fat[first + count - 1] = EOC
        self.next += count
        return first

    def store(self, cluster: int, data: bytes) -> None:
        off = (cluster - 2) * SECTOR
        self.data[off:off + len(data)] = data

    @staticmethod
    def entry(name: bytes, attr: int, cluster: int, size: int = 0) -> bytes:
        date = (2026 - 1980) << 9 | 1 << 5 | 1
        return struct.pack("<11sBBBHHHHHHHI", name, attr, 0, 0, 0, date, date,
                           cluster >> 16, 0, date, cluster & 0xFFFF, size)

    def directory(self, tree: dict, parent: int | None) -> int:
        count = len(tree) + (1 if parent is None else 2)
        cluster = self.alloc(count * 32)
        if parent is None:
            entries = [self.entry(self.label, 0x08, 0)]
        else:
            entries = [self.entry(b".          ", 0x10, cluster),
                       self.entry(b"..         ", 0x10, parent)]
        for name, node in sorted(tree.items()):
            if isinstance(node, dict):
                child = self.directory(node, 0 if parent is None else cluster)
                entries.append(self.entry(short_name(name), 0x10, child))
            else:
                first = self.alloc(len(node)) if node else 0
                if node:
                    self.store(first, node)
                entries.append(self.entry(short_name(name), 0x20, first, len(node)))
        self.store(cluster, b"".join(entries))
        return cluster

    def image(self, tree: dict) -> bytes:
        root = self.directory(tree, None)
        boot = bytearray(SECTOR)
        boot[0:11] = b"\xeb\x58\x90SWIFTOS "
        struct.pack_into("<HBHBHHBHHHII", boot, 11, SECTOR, 1, RESERVED, FATS, 0, 0,
                         0xF8, 0, 63, 255, PART_START, PART_SECTORS)
        struct.pack_into("<IHHIHH", boot, 36, self.fat_sectors, 0, 0, root, 1, 6)
        struct.pack_into("<BBBI11s8s", boot, 64, 0x80, 0, 0x29, 0x53574F53, self.label, b"FAT32   ")
        boot[510:512] = b"\x55\xaa"
        info = bytearray(SECTOR)
        struct.pack_into("<I", info, 0, 0x41615252)
        struct.pack_into("<III", info, 484, 0x61417272, self.clusters + 2 - self.next, self.next)
        struct.pack_into("<I", info, 508, 0xAA550000)
        head = bytearray(RESERVED * SECTOR)
        for base in (0, 6):
            head[base * SECTOR:(base + 1) * SECTOR] = boot
            head[(base + 1) * SECTOR:(base + 2) * SECTOR] = info
        fat = struct.pack(f"<{len(self.fat)}I", *self.fat).ljust(self.fat_sectors * SECTOR, b"\0")
        return bytes(head) + fat * FATS + bytes(self.data)


def gpt_disk(partition: bytes) -> bytes:
    total = PART_START + PART_SECTORS + 2048
    last = total - 1
    entry = struct.pack("<16s16sQQQ72s", ESP_TYPE.bytes_le,
                        uuid.uuid5(NAMESPACE, "esp").bytes_le, PART_START,
                        PART_START + PART_SECTORS - 1, 0, "SWIFTOS".encode("utf-16-le"))
    entries = entry.ljust(128 * 128, b"\0")

    def header(here: int, other: int, table: int) -> bytes:
        def pack(crc: int) -> bytes:
            return struct.pack("<8sIIIIQQQQ16sQIII", b"EFI PART", 0x10000, 92, crc, 0,
                               here, other, 34, last - 33,
                               uuid.uuid5(NAMESPACE, "disk").bytes_le, table, 128, 128,
                               zlib.crc32(entries))
        return pack(zlib.crc32(pack(0))).ljust(SECTOR, b"\0")

    disk = bytearray(total * SECTOR)
    disk[446:462] = struct.pack("<B3sB3sII", 0, b"\x00\x02\x00", 0xEE, b"\xff\xff\xff", 1, total - 1)
    disk[510:512] = b"\x55\xaa"

    def put(lba: int, data: bytes) -> None:
        disk[lba * SECTOR:lba * SECTOR + len(data)] = data

    put(1, header(1, last, 2))
    put(2, entries)
    put(PART_START, partition)
    put(last - 32, entries)
    put(last, header(last, 1, last - 32))
    return bytes(disk)


def read_tree(path: Path) -> dict:
    return {p.name: read_tree(p) if p.is_dir() else p.read_bytes() for p in path.iterdir()}


def extract(image: Path, folder: str, dest: Path, tree: bool = False) -> None:
    """Copy the files of one directory out of an image. With `tree`, keep
    long names and descend into subdirectories."""
    raw = image.read_bytes()
    vol = raw[PART_START * SECTOR:(PART_START + PART_SECTORS) * SECTOR]
    reserved, = struct.unpack_from("<H", vol, 14)
    fat_sectors, = struct.unpack_from("<I", vol, 36)
    root, = struct.unpack_from("<I", vol, 44)
    fat = reserved * SECTOR
    data = fat + vol[16] * fat_sectors * SECTOR

    def chain(c: int) -> bytes:
        out = bytearray()
        while 2 <= c < 0x0FFFFFF8 and len(out) <= len(vol):
            out += vol[data + (c - 2) * SECTOR:data + (c - 1) * SECTOR]
            c = struct.unpack_from("<I", vol, fat + c * 4)[0] & 0x0FFFFFFF
        return bytes(out)

    def entries(c: int):
        blob, long = chain(c), ""
        for i in range(0, len(blob), 32):
            e = blob[i:i + 32]
            if e[0] == 0:
                break
            if e[0] != 0xE5 and e[11] == 0x0F:
                part = (e[1:11] + e[14:26] + e[28:32]).decode("utf-16-le", "replace")
                long = part.split("\0")[0] + ("" if e[0] & 0x40 else long)
                continue
            if e[0] == 0xE5 or e[11] & 0x08:
                long = ""
                continue
            base, ext = e[:8].decode("ascii", "replace").strip(), e[8:11].decode("ascii", "replace").strip()
            hi, = struct.unpack_from("<H", e, 20)
            lo, size = struct.unpack_from("<HI", e, 26)
            if tree:
                base, ext = base.lower() if e[12] & 8 else base, ext.lower() if e[12] & 16 else ext
            name = long if tree and long else (f"{base}.{ext}" if ext else base)
            long = ""
            yield name, e[11], (hi << 16) | lo, size

    dest.mkdir(parents=True, exist_ok=True)
    current = root
    for part in folder.upper().split("/"):
        match = [c for name, attr, c, _ in entries(current) if name.upper() == part and attr & 0x10]
        if not match:
            raise SystemExit(f"{folder} not found in {image}")
        current = match[0]
    def copy(cluster: int, to: Path, depth: int) -> None:
        to.mkdir(parents=True, exist_ok=True)
        for child, cattr, c, size in entries(cluster):
            if not cattr & 0x10:
                (to / child).write_bytes(chain(c)[:size])
            elif tree and child not in (".", "..") and depth < 16:
                copy(c, to / child, depth + 1)

    copy(current, dest, 0)


def main() -> int:
    global PART_SECTORS
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="directory to place in the partition")
    parser.add_argument("output", type=Path)
    parser.add_argument("--extract", metavar="FOLDER",
                        help="instead, copy FOLDER from image SOURCE into directory OUTPUT")
    parser.add_argument("--tree", action="store_true", help="with --extract, keep subdirectories and long names")
    parser.add_argument("--size", type=int, default=64, metavar="MIB", help="partition size, 64 to 2048 MiB")
    args = parser.parse_args()
    if not 64 <= args.size <= 2048:
        parser.error("--size must be between 64 and 2048")
    PART_SECTORS = args.size * 2048
    if args.extract:
        extract(args.source, args.extract, args.output, args.tree)
        return 0
    if args.output.exists() and not stat.S_ISREG(args.output.stat().st_mode):
        print("refusing to write to anything but a regular file", file=sys.stderr)
        return 2
    args.output.write_bytes(gpt_disk(FAT32("SWIFTOS").image(read_tree(args.source))))
    return 0


if __name__ == "__main__":
    sys.exit(main())

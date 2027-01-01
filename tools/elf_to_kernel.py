#!/usr/bin/env python3
"""Package a kernel ELF linked with `--emit-relocs` as a relocatable
SWKERN01 image that the SwiftOS bootloader can place anywhere.

A 4 KiB header page precedes the kernel and branches to `handoff_start`.
The layout is described in Modules/BootCore/BootImage.swift.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import struct
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from elf_to_efi import (R_ABS64, SHF_ALLOC, SHN_ABS, SHT_NOBITS, SHT_PROGBITS, SHT_RELA,  # noqa: E402
                        SHT_SYMTAB, ConvertError, align, parse)

HEADER = 0x1000
BLOCK = 2 << 20
MAGIC = b"SWKERN01"
ENTRY = "handoff_start"
# PC-relative and page-relative forms survive any page-aligned move.
RELATIVE = {0, 256, 260, 261, 262, *range(273, 301), 311, 312}


def symbols(elf, sections):
    for sec in sections:
        if sec["kind"] != SHT_SYMTAB:
            continue
        names = sections[sec["link"]]["off"]
        for pos in range(sec["off"], sec["off"] + sec["size"], 24):
            name, _, _, _, value, _ = struct.unpack_from("<IBBHQQ", elf, pos)
            yield elf[names + name:elf.index(b"\0", names + name)].decode(), value


def fixups(elf, sections, low, high):
    found, seen = set(), False
    for sec in sections:
        if sec["kind"] != SHT_RELA:
            continue
        seen = True
        target = sections[sec["info"]]
        if not target["flags"] & SHF_ALLOC:
            continue
        table = sections[sec["link"]]["off"]
        for pos in range(sec["off"], sec["off"] + sec["size"], 24):
            offset, info, _ = struct.unpack_from("<QQq", elf, pos)
            kind, sym = info & 0xFFFFFFFF, info >> 32
            if kind in RELATIVE:
                continue
            if kind != R_ABS64:
                raise ConvertError(f"unsupported relocation {kind} at {offset:#x}")
            _, _, _, shndx, value, _ = struct.unpack_from("<IBBHQQ", elf, table + sym * 24)
            if shndx == SHN_ABS:
                if low <= value <= high:
                    raise ConvertError(f"absolute symbol inside the image at {offset:#x}")
                continue
            if target["kind"] != SHT_PROGBITS:
                raise ConvertError(f"fixup in empty section {target['name']}")
            found.add(offset)
    if not seen:
        raise ConvertError("ELF has no relocations; link with --emit-relocs")
    return sorted(found)


def convert(elf: bytes) -> bytes:
    _, sections = parse(elf)
    loaded = [s for s in sections if s["flags"] & SHF_ALLOC and s["size"]]
    if not loaded:
        raise ConvertError("ELF has no loadable sections")
    low = min(s["addr"] for s in loaded)
    high = max(s["addr"] + s["size"] for s in loaded)
    if low % 0x1000:
        raise ConvertError("the kernel must start on a page boundary")
    entry = dict(symbols(elf, sections)).get(ENTRY)
    if entry is None:
        raise ConvertError(f"missing symbol {ENTRY}")

    data = [s for s in loaded if s["kind"] != SHT_NOBITS]
    end = align(HEADER + max(s["addr"] + s["size"] for s in data) - low, 16)
    out = bytearray(end)
    for s in data:
        at = HEADER + s["addr"] - low
        out[at:at + s["size"]] = elf[s["off"]:s["off"] + s["size"]]

    table = [HEADER + f - low for f in fixups(elf, sections, low, high)]
    span = align(HEADER + high - low, BLOCK)
    if span > 256 << 20 or len(table) > 1 << 20:
        raise ConvertError("the kernel is too large")
    branch = 0x14000000 | ((HEADER + entry - low) >> 2)
    struct.pack_into("<I4x8sQQQQ", out, 0, branch, MAGIC, low - HEADER, span, end, len(table))
    return bytes(out) + struct.pack(f"<{len(table)}I", *table)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("elf", type=Path)
    parser.add_argument("image", type=Path)
    args = parser.parse_args()
    try:
        args.image.write_bytes(convert(args.elf.read_bytes()))
    except (ConvertError, struct.error, IndexError) as error:
        print(f"elf_to_kernel: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
